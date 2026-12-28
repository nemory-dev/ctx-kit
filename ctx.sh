#!/bin/bash

# ctx — Context Management CLI for AI-Driven Projects
# https://github.com/nemory-dev/ctx-kit
#
# Usage: bash ctx.sh [command]
# See README.md for details.

set -e

# Windows compatibility for path translation in Python
py_path() {
  if command -v cygpath >/dev/null 2>&1; then
    cygpath -m "$1"
  else
    printf '%s' "$1"
  fi
}
export PYTHONUTF8=1
export PYTHONIOENCODING=utf-8

# Selected lazily so help/version do not require a Python installation.
CTX_PYTHON=()

VERSION="1.1.0"
SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Support both project root and scripts/ subdirectory
if [ "$(basename "$SCRIPT_DIR")" = "scripts" ]; then
  PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
else
  PROJECT_ROOT="$SCRIPT_DIR"
fi

CONFIG="$PROJECT_ROOT/ctx.config.json"
DEFAULT_CONTEXT_DIR="$PROJECT_ROOT/sample-context"
CONTEXT_DIR="$DEFAULT_CONTEXT_DIR"
# locate_context changes these when a linked worktree uses the main checkout's context.
CONTEXT_ROOT="$PROJECT_ROOT"
LOCAL_CONTEXT_DIR="$CONTEXT_DIR"
CONTEXT_STATE="local"
STRANDED_REPORTED=false

# Locate templates directory
TEMPLATES_DIR="$SCRIPT_DIR/templates"
if [ ! -d "$TEMPLATES_DIR" ]; then
  TEMPLATES_DIR="$(dirname "$SCRIPT_DIR")/templates"
fi

# ── Colors ─────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

# ── Utils ──────────────────────────────────────────────
need_value() {
  if [ "$2" -lt 2 ]; then
    echo "Error: $1 requires a value." >&2
    return 1
  fi
}

ctx_git() (
  # Hook Git variables belong to the parent repository, not the local context.
  local ctx_git_env_names ctx_git_env_name
  ctx_git_env_names=$(git rev-parse --local-env-vars) || return $?
  for ctx_git_env_name in $ctx_git_env_names; do
    unset "$ctx_git_env_name"
  done
  git -c safe.directory=* -C "$CONTEXT_DIR" "$@"
)

# Shared storage primitives keep the copied CLI standalone.
context_python() {
  CTX_STORAGE_MODE="${1:-write}" CTX_STORAGE_DIR="$(py_path "$CONTEXT_DIR")" \
    CTX_CONTEXT_ROOT="$(py_path "$CONTEXT_ROOT")" ctx_python -c '
import errno
import hashlib
import json
import os
import stat
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager


def git_output(root, args, allow_no_repository=False, allow_unborn_head=False):
    # Decode bytes directly: text mode would translate CR/LF in file names.
    env = dict(os.environ, LC_ALL="C") if allow_no_repository else None
    try:
        result = subprocess.run(["git", "-C", root, *args], env=env,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    except FileNotFoundError:
        if allow_no_repository:
            return None
        raise
    if result.returncode:
        # --verify --quiet HEAD returns 1 without diagnostics before the first commit.
        if allow_unborn_head and result.returncode == 1 and not result.stderr:
            return None
        no_repository = result.stderr.startswith((
            b"fatal: not a git repository (or any of the parent directories):",
            b"fatal: not a git repository (or any parent up to mount point ",
        ))
        if allow_no_repository and no_repository and not os.environ.get("GIT_DIR"):
            # Broken .git markers must not turn a repository error into standalone mode.
            directory = os.path.abspath(root)
            while not os.path.lexists(os.path.join(directory, ".git")):
                parent = os.path.dirname(directory)
                if parent == directory:
                    return None
                directory = parent
        detail = result.stderr.decode("utf-8", errors="replace").strip()
        raise ValueError(f"Git {args[0]} failed: {detail}")
    return result.stdout.decode("utf-8")


def git_paths(root, args):
    output = git_output(root, args)
    if output and not output.endswith("\0"):
        raise ValueError("Incomplete NUL-delimited Git file list")
    return [path for path in output.split("\0") if path]


def read_jsonl(path):
    try:
        stream = open(path, encoding="utf-8")
    except FileNotFoundError:
        return []
    entries = []
    with stream:
        for number, line in enumerate(stream, 1):
            if not line.strip():
                continue
            try:
                entry = json.loads(line)
            except (ValueError, RecursionError) as error:
                raise ValueError(f"{path}: invalid JSON at line {number}: {error}") from error
            if not isinstance(entry, dict):
                raise ValueError(f"{path}: expected a JSON object at line {number}")
            entries.append(entry)
    return entries


def archive_timeline_paths():
    directory = os.path.join(os.environ["CTX_STORAGE_DIR"], "archive")
    try:
        names = os.listdir(directory)
    except FileNotFoundError:
        return []
    return [os.path.join(directory, name) for name in sorted(names)
            if name.startswith("timeline-") and name.endswith(".jsonl")]


def existing_commit_refs(root, active_entries, candidate=None):
    existing_commits = set()
    legacy_commits = set()
    log_file = os.path.join(os.environ["CTX_STORAGE_DIR"], "work-log", "timeline.jsonl")
    for path in [log_file] + archive_timeline_paths():
        entries = active_entries if path == log_file else read_jsonl(path)
        for entry in entries:
            if isinstance(entry.get("fullCommit"), str) and entry["fullCommit"]:
                existing_commits.add(entry["fullCommit"])
            if isinstance(entry.get("commit"), str) and entry["commit"]:
                commit = entry["commit"]
                existing_commits.add(commit)
                if (not entry.get("fullCommit") and isinstance(commit, str)
                        and 4 <= len(commit) <= 64
                        and all(char in "0123456789abcdefABCDEF" for char in commit)):
                    legacy_commits.add(commit)

    if candidate in existing_commits:
        return existing_commits
    if candidate is not None:
        legacy_commits = {reference for reference in legacy_commits
                          if candidate.startswith(reference.lower())}
    if legacy_commits:
        references = sorted(legacy_commits)
        result = subprocess.run(
            ["git", "-C", root, "cat-file", "--batch-check=%(objectname) %(objecttype)"],
            input="\n".join(references) + "\n", text=True,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
        if result.returncode:
            raise ValueError("Cannot resolve existing commit references: " + result.stderr.strip())
        resolved = result.stdout.splitlines()
        if len(resolved) != len(references):
            raise ValueError("Incomplete Git response while resolving existing commit references")
        for reference, record in zip(references, resolved):
            object_id, kind = record.rsplit(" ", 1)
            if kind == "ambiguous":
                raise ValueError(f"Ambiguous existing commit reference: {reference}; record its full commit ID before backfill")
            if kind == "commit" and object_id.startswith(reference.lower()):
                existing_commits.add(object_id)
    return existing_commits


def git_commit_entries(root, limit=None, commit=None, entry_type="work"):
    from datetime import datetime, timezone

    git_cmd = ["log", "-z", "--date=iso-strict", "--encoding=UTF-8", "--no-show-signature", "--no-notes"]
    if limit is not None:
        git_cmd.extend(["-n", str(limit)])
    if commit is not None:
        git_cmd.append(commit)

    git_cmd.extend(["--format=%x00%H%x00%h%x00%ad%x00%s%x00%b", "--name-only"])

    fields = git_output(root, git_cmd).split("\0")
    new_entries = []
    index = 0

    while index < len(fields) - 1:
        if fields[index] != "" or index + 6 >= len(fields):
            raise ValueError("Invalid NUL-delimited Git commit record")
        full_commit, short_commit, date_str, subject, body = fields[index + 1:index + 6]
        body = body.strip()
        index += 6
        files = []
        if fields[index]:
            # Git inserts one formatting newline before the first path, even with -z.
            if not fields[index].startswith("\n"):
                raise ValueError("Invalid Git commit file-list separator")
            files.append(fields[index][1:])
            index += 1
            while index < len(fields) and fields[index]:
                files.append(fields[index])
                index += 1

        try:
            dt = datetime.fromisoformat(date_str)
            created_at = dt.astimezone(timezone.utc).isoformat()
            ts_id = dt.astimezone(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        except Exception:
            created_at = date_str
            ts_id = "historic"

        context_root = os.environ.get("CTX_CONTEXT_ROOT") or root
        context_path = os.path.relpath(os.environ["CTX_STORAGE_DIR"], context_root).replace(os.sep, "/")
        if context_path != ".." and not context_path.startswith("../"):
            files = [path for path in files
                     if context_path != "." and path != context_path
                     and not path.startswith(context_path + "/")]
        summary = f"{subject}\n\n{body}".strip() if body else subject

        entry = {
            "id": f"{ts_id}-{short_commit}",
            "createdAt": created_at,
            "type": entry_type,
            "title": subject or f"Commit {short_commit}",
            "summary": summary,
            "commit": short_commit,
            "fullCommit": full_commit,
            "branch": "",
            "dirty": False,
            "files": files,
        }
        new_entries.append(entry)
    return new_entries


def stage_text_writes(writes):
    staged = []
    try:
        for path, text in writes:
            path = os.fspath(path)
            mode = None
            try:
                existing = os.stat(path, follow_symlinks=False)
            except FileNotFoundError:
                pass
            else:
                if not stat.S_ISREG(existing.st_mode):
                    raise OSError(f"Refusing to replace non-regular file: {path}")
                mode = stat.S_IMODE(existing.st_mode)
            directory = os.path.dirname(os.path.abspath(path))
            os.makedirs(directory, exist_ok=True)
            fd, temporary = tempfile.mkstemp(prefix=".ctx-write-", dir=directory)
            staged.append((path, temporary))
            with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as stream:
                stream.write(text)
                stream.flush()
                if mode is not None:
                    os.chmod(temporary, mode)
                os.fsync(stream.fileno())
        return staged
    except BaseException:
        for _, temporary in staged:
            if os.path.exists(temporary):
                os.unlink(temporary)
        raise


def sync_directory(path):
    if os.name != "nt":
        directory = os.open(path, os.O_RDONLY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)


def replace_staged_text_writes(staged):
    try:
        for path, temporary in staged:
            os.replace(temporary, path)
            sync_directory(os.path.dirname(os.path.abspath(path)))
    finally:
        for _, temporary in staged:
            if os.path.exists(temporary):
                os.unlink(temporary)


def atomic_write_text(path, text):
    replace_staged_text_writes(stage_text_writes([(path, text)]))


def append_jsonl(path, entry):
    entries = read_jsonl(path)
    entries.append(entry)
    atomic_write_text(path, "".join(json.dumps(item, ensure_ascii=False) + "\n"
                                  for item in entries))


def archive_journal_path():
    return os.path.join(os.environ["CTX_STORAGE_DIR"], "work-log", ".ctx-archive-transaction.json")


def file_digest(path):
    try:
        with open(path, "rb") as stream:
            return hashlib.sha256(stream.read()).hexdigest()
    except FileNotFoundError:
        return None


def clear_archive_journal():
    path = archive_journal_path()
    os.unlink(path)
    sync_directory(os.path.dirname(path))


def transactional_text_writes(writes):
    if not writes:
        return
    staged = stage_text_writes(writes)
    try:
        root = os.path.realpath(os.environ["CTX_STORAGE_DIR"])
        records = []
        for path, text in writes:
            if os.path.commonpath([root, os.path.realpath(path)]) != root:
                raise ValueError(f"Archive destination is outside the context directory: {path}")
            records.append({"path": os.path.relpath(path, root),
                            "before": file_digest(path), "after": text})
        # Persist newly created archive/work-log directory entries before intent.
        sync_directory(root)
        atomic_write_text(archive_journal_path(), json.dumps({"version": 1, "writes": records}))
        replace_staged_text_writes(staged)
        clear_archive_journal()
    finally:
        for _, temporary in staged:
            if os.path.exists(temporary):
                os.unlink(temporary)


def recover_archive():
    journal = archive_journal_path()
    if not os.path.lexists(journal):
        return
    if os.path.islink(journal):
        raise ValueError(f"Refusing a symlinked archive recovery journal: {journal}")
    with open(journal, encoding="utf-8") as stream:
        pending = json.load(stream)
    if not isinstance(pending, dict) or pending.get("version") != 1 or not isinstance(pending.get("writes"), list):
        raise ValueError(f"Invalid archive recovery journal: {journal}")
    root = os.path.realpath(os.environ["CTX_STORAGE_DIR"])
    writes = []
    seen = set()
    for record in pending["writes"]:
        if (not isinstance(record, dict) or not isinstance(record.get("path"), str)
                or not isinstance(record.get("after"), str)
                or not (record.get("before") is None or isinstance(record["before"], str))):
            raise ValueError(f"Invalid archive recovery record: {journal}")
        path = os.path.join(root, record["path"])
        if (os.path.isabs(record["path"]) or os.path.commonpath([root, os.path.realpath(path)]) != root
                or os.path.realpath(path) in seen or os.path.islink(path)):
            raise ValueError("Unsafe archive recovery path: " + record["path"])
        seen.add(os.path.realpath(path))
        current = file_digest(path)
        after = hashlib.sha256(record["after"].encode("utf-8")).hexdigest()
        if current not in (record["before"], after):
            raise ValueError(f"Cannot recover archive: file changed outside the pending transaction: {path}. Preserve the journal and reconcile the changes before retrying.")
        if current != after:
            writes.append((path, record["after"]))
    replace_staged_text_writes(stage_text_writes(writes))
    clear_archive_journal()
    print("Recovered interrupted archive transaction.", file=sys.stderr)


@contextmanager
def context_lock():
    directory = os.path.join(os.environ["CTX_STORAGE_DIR"], "work-log")
    os.makedirs(directory, exist_ok=True)
    sync_directory(os.environ["CTX_STORAGE_DIR"])
    path = os.path.join(directory, ".ctx.lock")
    flags = os.O_RDWR | os.O_CREAT | getattr(os, "O_NOFOLLOW", 0)
    with os.fdopen(os.open(path, flags, 0o600), "r+b") as lock:
        if os.name == "nt":
            import msvcrt
            if os.fstat(lock.fileno()).st_size == 0:
                lock.write(b"\0")
                lock.flush()
            def acquire():
                lock.seek(0)
                msvcrt.locking(lock.fileno(), msvcrt.LK_NBLCK, 1)
            def release():
                lock.seek(0)
                msvcrt.locking(lock.fileno(), msvcrt.LK_UNLCK, 1)
        else:
            import fcntl
            def acquire():
                fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            def release():
                fcntl.flock(lock.fileno(), fcntl.LOCK_UN)
        deadline = time.monotonic() + 30
        while True:
            try:
                acquire()
                break
            except OSError as error:
                if error.errno not in (errno.EACCES, errno.EAGAIN, errno.EDEADLK):
                    raise
                if time.monotonic() >= deadline:
                    raise TimeoutError(f"Timed out waiting for context writer lock: {path}") from error
                time.sleep(0.05)
        try:
            yield
        finally:
            release()


try:
    if os.environ["CTX_STORAGE_MODE"] in ("--read-only", "--manual-lock"):
        exec(compile(sys.stdin.read(), "<ctx storage>", "exec"), globals())
    else:
        with context_lock():
            recover_archive()
            exec(compile(sys.stdin.read(), "<ctx storage>", "exec"), globals())
except (OSError, ValueError) as error:
    print(f"Error: {error}", file=sys.stderr)
    sys.exit(1)
'
}

context_git_commit() {
  CTX_GIT_MESSAGE="$1" CTX_GIT_NOTICE="${2:-}" context_python <<'PYEOF'
import subprocess

command = ["git", "-c", "safe.directory=*", "-C", os.environ["CTX_STORAGE_DIR"]]
git_env = os.environ.copy()
for name in subprocess.check_output(["git", "rev-parse", "--local-env-vars"], text=True).splitlines():
    git_env.pop(name, None)
git_env["CTX_CONTEXT_SNAPSHOT"] = "1"

def git(args):
    result = subprocess.run(command + args, env=git_env)
    if result.returncode:
        raise SystemExit(result.returncode)

git(["add", "-A", "--", ".", ":(exclude,literal)work-log/.ctx.lock",
     ":(exclude,literal)work-log/.ctx-archive-transaction.json",
     ":(exclude,glob)**/.ctx-write-*"])
head = subprocess.run(command + ["rev-parse", "--verify", "HEAD"],
                      env=git_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
changed = head.returncode != 0
if not changed:
    result = subprocess.run(command + ["diff-index", "--quiet", "HEAD", "--"], env=git_env)
    if result.returncode not in (0, 1):
        raise SystemExit(result.returncode)
    changed = result.returncode == 1
if changed:
    git(["commit", "-m", os.environ["CTX_GIT_MESSAGE"], "--quiet"])
    if os.environ["CTX_GIT_NOTICE"]:
        print(os.environ["CTX_GIT_NOTICE"])
PYEOF
}

require_python() {
  if [ "${#CTX_PYTHON[@]}" -gt 0 ]; then
    return 0
  fi

  local candidate executable
  local -a command_args
  for candidate in python3 python py; do
    executable=$(type -P "$candidate") || continue
    command_args=("$executable")
    if [ "$candidate" = "py" ]; then
      command_args+=("-3")
    fi
    # Keep the probe parseable by Python 2 so old commands fail cleanly.
    if "${command_args[@]}" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 7) else 1)' </dev/null >/dev/null 2>&1; then
      CTX_PYTHON=("${command_args[@]}")
      return 0
    fi
  done

  echo -e "${RED}Error: Python 3.7 or newer is required.${NC}" >&2
  echo "  Install Python and add python3, python, or py -3 to PATH." >&2
  return 1
}

ctx_python() {
  require_python || return $?
  "${CTX_PYTHON[@]}" "$@"
}

# Configuration updates must not truncate the current file before publishing.
config_python() {
  CTX_CONFIG="$(py_path "$CONFIG")" ctx_python -c '
import json
import os
import stat
import sys
import tempfile


def write_config(data):
    path = os.environ["CTX_CONFIG"]
    existing = os.lstat(path)
    if not stat.S_ISREG(existing.st_mode):
        raise ValueError(f"Refusing to replace non-regular configuration file: {path}")
    descriptor = None
    temporary = None
    try:
        directory = os.path.dirname(os.path.abspath(path))
        descriptor, temporary = tempfile.mkstemp(prefix=".ctx-write-", dir=directory)
        with os.fdopen(descriptor, "w", encoding="utf-8", newline="\n") as stream:
            descriptor = None
            json.dump(data, stream, ensure_ascii=False, indent=2)
            stream.flush()
            os.chmod(temporary, stat.S_IMODE(existing.st_mode))
            os.fsync(stream.fileno())
        os.replace(temporary, path)
        temporary = None
    finally:
        if descriptor is not None:
            os.close(descriptor)
        if temporary is not None:
            os.unlink(temporary)


try:
    exec(compile(sys.stdin.read(), "<ctx config>", "exec"), globals())
except (OSError, ValueError) as error:
    print(f"Error: {error}", file=sys.stderr)
    sys.exit(1)
'
}

require_config() {
  if [ ! -f "$CONFIG" ]; then
    echo -e "${RED}Error: ctx.config.json not found.${NC}" >&2
    echo "  Run first: bash ctx.sh init" >&2
    exit 1
  fi
}

# A linked worktree starts without ignored files. Unless it has its own context,
# use the main checkout's copy so records outlive the worktree.
# CONTEXT_STATE: local, shared, or missing (linked worktree, no context anywhere).
locate_context() {
  local checkout="$PROJECT_ROOT" located relative
  LOCAL_CONTEXT_DIR="$1"
  use_local_context
  while [ -n "$checkout" ] && [ ! -e "$checkout/.git" ]; do
    checkout="${checkout%/*}"
  done
  # Ordinary checkouts have a .git directory and need no further lookup.
  [ -f "$checkout/.git" ] || return 0
  located=$(ctx_python - "$(py_path "$PROJECT_ROOT")" "$(py_path "$checkout")" \
    "$(py_path "$LOCAL_CONTEXT_DIR")" "$(py_path "$CONFIG")" <<'PYEOF'
import json
import os
import sys

project, checkout, local, config_path = sys.argv[1:]
sys.stdout.reconfigure(newline="\n")


def read_path(path):
    with open(path, "rb") as stream:
        return os.fsdecode(stream.read()).rstrip("\r\n")


def main_checkout():
    """Return the main checkout of a linked worktree, "" without one, None if not linked."""
    marker = read_path(os.path.join(checkout, ".git"))
    if not marker.startswith("gitdir: "):
        return None
    git_dir = os.path.join(checkout, marker[len("gitdir: "):])
    try:
        # Submodules also use a .git file, but only linked worktrees have commondir.
        common = os.path.realpath(os.path.join(git_dir, read_path(os.path.join(git_dir, "commondir"))))
    except FileNotFoundError:
        return None
    # Bare repositories and separate Git directories have no checkout beside them.
    return os.path.dirname(common) if os.path.basename(common) == ".git" and os.path.isdir(common) else ""


try:
    main = main_checkout()
    relative = os.path.relpath(local, project)
    if main is None or relative == ".." or relative.startswith(".." + os.sep) or os.path.isabs(relative):
        sys.exit(0)
    with open(config_path, encoding="utf-8") as stream:
        rules = os.path.basename(json.load(stream).get("source", "sample-context/AGENT_RULES.md"))

    def has_context(directory):
        # A directory holding only generated files or logs is not an initialized context.
        return any(os.path.isfile(os.path.join(directory, name)) for name in (rules, "MASTER_PLAN.md") if name)

    root = shared = None
    if main:
        prefix = os.path.relpath(os.path.realpath(project), os.path.realpath(checkout))
        root = os.path.normpath(os.path.join(main, prefix))
        shared = os.path.join(root, relative)
        if not has_context(shared):
            shared = None
    linked = shared and os.path.islink(local) and os.path.realpath(local) == os.path.realpath(shared)
    if has_context(local) and not linked:
        sys.exit(0)
    if not shared:
        print("missing")
        sys.exit(0)
    if "\n" in shared or "\r" in shared:
        raise ValueError("Shared context paths must not contain line breaks")
    print("shared")
    print(root.replace(os.sep, "/"))
    print(relative.replace(os.sep, "/"))
except (OSError, ValueError) as error:
    print("Error: cannot locate the main checkout context: {}".format(error), file=sys.stderr)
    sys.exit(1)
PYEOF
  ) || return $?
  [ -n "$located" ] || return 0
  { IFS= read -r CONTEXT_STATE; IFS= read -r checkout; IFS= read -r relative; } <<< "$located" || true
  if [ "$CONTEXT_STATE" = shared ]; then
    CONTEXT_ROOT="$checkout"
    CONTEXT_DIR="$checkout/$relative"
    report_stranded_records
  fi
}

use_local_context() {
  CONTEXT_STATE=local
  CONTEXT_ROOT="$PROJECT_ROOT"
  CONTEXT_DIR="$LOCAL_CONTEXT_DIR"
}

# Older versions could leave a log inside the worktree itself. It is never
# merged or deleted automatically, but removing the worktree deletes it.
report_stranded_records() {
  local stranded="$LOCAL_CONTEXT_DIR/work-log/timeline.jsonl"
  # A directory linked by sync already is the shared context.
  if [ -L "$LOCAL_CONTEXT_DIR" ] || [ ! -s "$stranded" ] || [ "$STRANDED_REPORTED" = true ]; then
    return 0
  fi
  STRANDED_REPORTED=true
  echo "[ctx] Warning: older records exist only in this worktree: $stranded" >&2
  echo "  Save what you need and move the file away; removing the worktree deletes it." >&2
}

# Records stored only in a linked worktree disappear when it is removed.
require_durable_context() {
  [ "$CONTEXT_STATE" = missing ] || return 0
  echo "Error: this linked worktree has no context, and the main checkout has none to share." >&2
  echo "  Run bash ${SCRIPT_PATH#$PROJECT_ROOT/} init in the main checkout, or here to keep a separate context." >&2
  return 1
}

resolve_context_dir() {
  require_config
  require_python
  local source_dir
  source_dir=$(config_python <<'PYEOF'
# Paths consumed by Bash must use LF even with native Windows Python.
sys.stdout.reconfigure(newline="\n")
with open(os.environ["CTX_CONFIG"], encoding="utf-8") as stream:
    config = json.load(stream)
if not isinstance(config, dict):
    raise ValueError("ctx.config.json must contain an object")
source = config.get("source", "sample-context/AGENT_RULES.md")
if not isinstance(source, str):
    raise ValueError("Configuration source must be a string")
print(os.path.dirname(source) or "sample-context")
PYEOF
  )
  locate_context "$PROJECT_ROOT/$source_dir"
}

get_source() {
  require_python
  ctx_python -c 'import json, sys
sys.stdout.reconfigure(newline="\n")
with open(sys.argv[1], encoding="utf-8") as f: d=json.load(f)
print(d["source"])' "$(py_path "$CONFIG")"
}

get_agents() {
  require_python
  ctx_python -c 'import json, sys
sys.stdout.reconfigure(newline="\n")
with open(sys.argv[1], encoding="utf-8") as f: d=json.load(f)
for a in d["agent_rules"]: print("{name}|{path}|{enabled}".format(**a))' "$(py_path "$CONFIG")"
}

# ── help ───────────────────────────────────────────────
cmd_help() {
  echo ""
  echo -e "${BOLD}ctx v${VERSION} — AI Agent Context Manager${NC}"
  echo -e "${CYAN}https://github.com/nemory-dev/ctx-kit${NC}"
  echo ""
  echo -e "${BOLD}Commands:${NC}"
  printf "  %-20s %s\n" "init"           "Create context structure + symlinks for a new project"
  printf "  %-20s %s\n" "status"         "Show symlink status + project summary"
  printf "  %-20s %s\n" "sync"           "Rebuild symlinks based on ctx.config.json"
  printf "  %-20s %s\n" "export"         "Print context for web-based LLMs (paste into chat)"
  printf "  %-20s %s\n" "enable <n>"     "Enable an agent  (e.g. ctx enable Cursor)"
  printf "  %-20s %s\n" "disable <n>"    "Disable an agent (e.g. ctx disable Cursor)"
  printf "  %-20s %s\n" "list"           "List agents and their status"
  printf "  %-20s %s\n" "generate <type>" "Collect files for LLM context (e.g. generate policy)"
  printf "  %-20s %s\n" "log"            "Record a commit/work-unit summary into context work-log"
  printf "  %-20s %s\n" "timeline"       "Show recorded work-log entries by commit/work unit"
  printf "  %-20s %s\n" "view"           "Generate an offline HTML context snapshot (--open to browse)"
  printf "  %-20s %s\n" "search"         "Search documents and work logs (--query TEXT)"
  printf "  %-20s %s\n" "plan record"    "Record the current plan fingerprint and Git HEAD"
  printf "  %-20s %s\n" "handoff"        "Quote grounded handoff sections and selected records"
  printf "  %-20s %s\n" "doctor"         "Diagnose handoff section gaps without changing documents (--json)"
  printf "  %-20s %s\n" "backfill"       "Backfill past Git commits into context work-log"
  printf "  %-20s %s\n" "archive"        "Archive completed tasks, deprecated ADRs & split logs"
  printf "  %-20s %s\n" "hook [cmd]"     "Manage Git logging hooks (install|uninstall|status)"
  printf "  %-20s %s\n" "session [cmd]"  "Manage agent session hooks (install|uninstall|status|start)"
  printf "  %-20s %s\n" "version"        "Show version"
  printf "  %-20s %s\n" "help"           "Show this help"
  echo ""
  echo -e "${BOLD}Config:${NC}"
  echo "  ctx.config.json              — Agent rule file paths & git_sync options"
  echo ""
  echo -e "${BOLD}Context files (3-Tier Hierarchical Context):${NC}"
  echo "  <context>/AGENT_RULES.md     — [Hot] Agent behavior rules (single source of truth)"
  echo "  <context>/MASTER_PLAN.md     — [Hot] Current state + next actions"
  echo "  <context>/decisions.md       — [Hot] Architecture decision records (ADR)"
  echo "  <context>/backlog.md         — [Hot] Ideas + future tasks"
  echo "  <context>/work-log/          — [Hot] Recent commit/work-unit timeline entries"
  echo "  <context>/work-log/timeline-digest.md — [Warm] Compressed milestone summary"
  echo "  <context>/archive/           — [Cold] Archived completed tasks and past logs"
  echo ""
  echo -e "${BOLD}Quick start:${NC}"
  echo "  bash ctx.sh init [--no-agent-links] [--hook|--no-hook] [--backfill|--no-backfill]"
  echo "                             # Keep existing agent entry points with --no-agent-links"
  echo "  bash ctx.sh status          # Check current state"
  echo "  bash ctx.sh sync            # After config changes"
  echo "  bash ctx.sh enable Cursor   # Enable Cursor"
  echo "  bash ctx.sh export          # Copy context for web LLM"
  echo "  bash ctx.sh log --summary \"Implemented feedback MVP\""
  echo "  bash ctx.sh timeline --limit 10"
  echo "  bash ctx.sh view --open     # Browse a local context snapshot"
  echo "  bash ctx.sh backfill --limit 30 # Backfill past commits"
  echo "  bash ctx.sh archive         # Compact context & archive completed tasks"
  echo "  bash ctx.sh session install # Give agents the handoff when a session starts"
  echo "  bash ctx.sh hook install    # Install Git post-commit logging and local context snapshots"
  echo ""
}

# ── init ───────────────────────────────────────────────
cmd_init() {
  local AUTO_BACKFILL=""
  local AUTO_HOOK=""
  local SYNC_LINKS=true
  while [ $# -gt 0 ]; do
    case "$1" in
      --backfill)    AUTO_BACKFILL="true"; shift ;;
      --no-backfill) AUTO_BACKFILL="false"; shift ;;
      --hook)        AUTO_HOOK="true"; shift ;;
      --no-hook)     AUTO_HOOK="false"; shift ;;
      --no-agent-links) SYNC_LINKS=false; shift ;;
      *) echo "Unknown option: $1" >&2; return 1 ;;
    esac
  done

  require_python
  if [ "$AUTO_HOOK" = true ]; then
    if [ -f "$CONFIG" ]; then
      resolve_context_dir
    fi
    _resolve_hook_dir preflight >/dev/null || return $?
  fi
  echo -e "${BOLD}[ctx init] Initializing context structure${NC}"
  echo ""

  # 1) Create ctx.config.json
  if [ ! -f "$CONFIG" ]; then
    if [ -f "$TEMPLATES_DIR/../ctx.config.json" ]; then
      cp "$TEMPLATES_DIR/../ctx.config.json" "$CONFIG"
    else
      cat > "$CONFIG" << 'CONFIGEOF'
{
  "_comment": "ctx config. Add paths to agent_rules, then run ctx sync.",
  "_usage": "bash ctx.sh help",
  "source": "sample-context/AGENT_RULES.md",
  "git_sync": {
    "enabled": true,
    "auto_log": true
  },
  "generate": {
    "project": {
      "output": "sample-context/generated/project-raw.md",
      "collect": [
        "README.md",
        "docs/**/*.md",
        "src/**/*"
      ]
    }
  },
  "agent_rules": [
    { "name": "Claude",      "path": "CLAUDE.md",                "enabled": true,  "_note": "Claude Code" },
    { "name": "Codex",       "path": "AGENTS.md",                "enabled": true,  "_note": "OpenAI Codex (AGENTS.md spec)" },
    { "name": "Antigravity", "path": "AGENTS.md",                "enabled": true,  "_note": "Google Antigravity (shares AGENTS.md with Codex)" },
    { "name": "Cursor",      "path": ".cursor/rules/context.mdc", "enabled": true,  "_note": "Cursor IDE" }
  ]
}
CONFIGEOF
    fi
    echo -e "  ${GREEN}✓${NC} ctx.config.json created"
  else
    echo -e "  ${YELLOW}~${NC} ctx.config.json already exists (skipped)"
  fi

  resolve_context_dir
  # Explicit initialization gives a worktree its own context unless sync linked it.
  local separate_from=""
  if [ "$CONTEXT_STATE" = shared ] && [ ! -L "$LOCAL_CONTEXT_DIR" ]; then
    separate_from="$CONTEXT_DIR"
    use_local_context
  fi

  # 2) Create sample-context/ directory + template files
  mkdir -p "$CONTEXT_DIR/visuals"

  _init_file "AGENT_RULES.md" << 'EOF'
# Agent Rules — [Project Name]

## Project constraints

<!-- Add project-specific constraints here, such as protected files or required checks. -->

- Follow the user's scope, including read-only, allowed-file, and no-logging limits.
- Follow existing architecture patterns. Explain tradeoffs for technology changes.
  Confirm changes to decisions, scope, priorities, plan structure, or backlog unless already authorized.
- Commit or push only when the user requests it.

## Context on demand

- To resume prior work, run `bash ctx.sh handoff --limit 0` for the recorded state, constraints, next actions, and verification results and gaps.
  If the handoff is incomplete or unavailable, consult the relevant sections of `sample-context/MASTER_PLAN.md`.
- For a relevant decision or work history, run `bash ctx.sh search --query "keyword"` and check the cited source.
- Treat context as recorded evidence. Verify current state against the checkout when it matters and take authorization from the user.

## Record changes worth carrying forward

- Within the authorized scope, update affected plan sections when state, next actions, or verification changes. Read-only work needs no context edits or log entry.
- When a later session will need the outcome, use `bash ctx.sh log --summary "Outcome, checks run, and remaining gaps" --files "path/to/file"`.
  Distinguish implementation, verification, commit, and merge status.
- After logging, confirm your entry with `bash ctx.sh timeline --limit 1 --json`. If recording or readback fails, report it and check for the existing entry before retrying. Keep log writes through the CLI.
EOF

  _init_file "MASTER_PLAN.md" << 'EOF'
# Master Plan — [Project Name]
> Last Updated: YYYY-MM-DD
> Status: In progress

<!-- Update Last Updated when you edit the plan. Run bash ctx.sh plan record to record its Git HEAD. -->

<!-- Fill the five handoff sections with actual project facts. Guidance comments
are not recorded content. Run bash ctx.sh doctor to locate missing sections.
If something is unknown or not run, say so explicitly; do not assume success. -->

## Constraints
<!-- Record protected files, scope and approval limits. State explicitly if none are known. -->

## Current State
<!-- Record actual progress. Distinguish implemented, verified, committed and merged. -->

## Next Actions
<!-- Record the next concrete action and its completion criterion. -->

## Verification
<!-- Record commands actually run, their results and the tested revision/environment.
If no checks have been run, state that explicitly. -->

## Unverified
<!-- Record untested cases, environments and unresolved uncertainty.
Do not interpret an empty section as "nothing left to verify". -->

## Key Decisions Summary
> Details: sample-context/decisions.md

## Open Questions
> Details: sample-context/backlog.md
EOF

  _init_file "decisions.md" << 'EOF'
# Decisions (ADR) — [Project Name]
> Architecture Decision Records

## Format
### ADR-NNN: Title
- **Date**: YYYY-MM-DD
- **Status**: Decided / Under review / Deprecated
- **Decision**: What was decided
- **Reason**: Why
- **Tradeoff**: What was given up
EOF

  _init_file "backlog.md" << 'EOF'
# Backlog — [Project Name]
> Ideas, future features, open questions

## Future Features
- 

## Open Questions
- 

## Research Needed
- 
EOF

  echo ""

  # 3) Create symlinks
  if [ "$SYNC_LINKS" = true ]; then
    cmd_sync init
  else
    echo "  Skipped agent rule sync (--no-agent-links)."
  fi

  # 4) Post-init guidance
  local context_label="${CONTEXT_DIR#$CONTEXT_ROOT/}"
  if [ -n "$separate_from" ]; then
    echo ""
    echo -e "${YELLOW}Note:${NC} this worktree now has a separate context. Removing the worktree deletes it."
    echo "  Main checkout context: $separate_from"
    echo "  To share that one instead, move $context_label/ away and run bash ${SCRIPT_PATH#$PROJECT_ROOT/} sync."
  fi
  echo ""
  echo -e "${YELLOW}⚠️  Update the placeholders in these files before using:${NC}"
  echo "  1. $context_label/AGENT_RULES.md — [Project Name], project-specific constraints"
  echo "  2. $context_label/MASTER_PLAN.md — constraints, current state, next actions, verification, unverified items"
  echo "  3. $context_label/decisions.md   — [Project Name]"
  echo "  4. $context_label/backlog.md     — [Project Name]"
  echo ""
  echo "  Check missing handoff sections: bash ${SCRIPT_PATH#$PROJECT_ROOT/} doctor"
  echo "  Comment-only sections remain missing; existing plans are not upgraded automatically."
  echo "  When resuming prior work: bash ${SCRIPT_PATH#$PROJECT_ROOT/} handoff --limit 0"
  echo "  Deliver it automatically at session start: bash ${SCRIPT_PATH#$PROJECT_ROOT/} session install"

  # 5) Git Hook & Backfill setup
  if [ -e "$PROJECT_ROOT/.git" ] || [ "$AUTO_HOOK" = true ]; then
    echo ""
    echo -e "${BOLD}[ctx init] Git Integration${NC}"
    local commit_count
    commit_count=$(git -C "$PROJECT_ROOT" rev-list --count HEAD 2>/dev/null || echo "0")
    if [ "$commit_count" -gt 0 ]; then
      local do_backfill="false"
      if [ "$AUTO_BACKFILL" = "true" ]; then
        do_backfill="true"
      elif [ "$AUTO_BACKFILL" = "false" ]; then
        do_backfill="false"
      else
        echo -e "  🔍 Existing Git history detected (${CYAN}${commit_count} commit(s)${NC})."
        local bf_ans="n"
        if [ -t 0 ] && [ -t 1 ]; then
          read -r -p "  Would you like to backfill past commits into timeline.jsonl? [y/N]: " bf_ans || bf_ans="n"
        fi
        if [[ "$bf_ans" =~ ^[Yy]$ ]]; then
          do_backfill="true"
        fi
      fi

      if [ "$do_backfill" = "true" ]; then
        cmd_backfill --limit 30
      fi
    fi

    if [ -z "$AUTO_HOOK" ] && [ -t 0 ] && [ -t 1 ]; then
      local hk_ans
      if read -r -p "  Install Git logging hooks to auto-sync ${context_label}? [y/N]: " hk_ans &&
         [[ "$hk_ans" =~ ^[Yy]$ ]]; then
        AUTO_HOOK=true
      fi
    fi

    if [ "$AUTO_HOOK" = true ]; then
      _hook_install
    fi
  fi
}

# Helper: create file only if it doesn't exist
_init_file() {
  local filename="$1"; shift
  local filepath="$CONTEXT_DIR/$filename"
  local relpath="${CONTEXT_DIR#$CONTEXT_ROOT/}/$filename"
  if [ ! -f "$filepath" ]; then
    # Keep ctx.sh standalone while rendering the configured project-relative paths.
    CTX_TEMPLATE_CONTEXT="${CONTEXT_DIR#$CONTEXT_ROOT/}" \
      CTX_TEMPLATE_COMMAND="bash ${SCRIPT_PATH#$PROJECT_ROOT/}" ctx_python -c '
import os, sys
template = sys.stdin.read()
template = template.replace("sample-context/", os.environ["CTX_TEMPLATE_CONTEXT"] + "/")
template = template.replace("bash ctx.sh", os.environ["CTX_TEMPLATE_COMMAND"])
sys.stdout.write(template)
' > "$filepath"
    echo -e "  ${GREEN}✓${NC} $relpath created"
  else
    echo -e "  ${YELLOW}~${NC} $relpath already exists (skipped)"
    cat > /dev/null  # consume heredoc
  fi
}

# ── status ─────────────────────────────────────────────
cmd_status() {
  require_config
  resolve_context_dir
  local agents
  agents=$(get_agents) || return $?
  echo -e "${BOLD}[ctx status] Current State${NC}"
  echo ""
  if [ "$CONTEXT_STATE" = shared ]; then
    echo -e "  Shared with the main checkout: ${CYAN}$CONTEXT_DIR${NC}"
    echo ""
  fi

  # Project summary from MASTER_PLAN.md
  MASTER_PLAN="$CONTEXT_DIR/MASTER_PLAN.md"
  if [ -f "$MASTER_PLAN" ]; then
    echo -e "${BOLD}📋 Project Summary${NC}"
    UPDATED=$(grep "Last Updated" "$MASTER_PLAN" | head -1 | sed 's/.*Last Updated: //')
    [ -n "$UPDATED" ] && echo -e "  Last Updated: ${CYAN}$UPDATED${NC}"
    echo ""
    echo -e "  ${BOLD}Current State:${NC}"
    awk '/^## Current State/{found=1; next} found && /^## /{exit} found && NF{print "  " $0}' "$MASTER_PLAN" | head -6
    echo ""
    echo -e "  ${BOLD}Next Actions:${NC}"
    awk '/^## Next Actions/{found=1; next} found && /^## /{exit} found && NF{print "  " $0}' "$MASTER_PLAN" | head -4
    echo ""
    echo -e "  ${CYAN}Details: ${CONTEXT_DIR#$CONTEXT_ROOT/}/MASTER_PLAN.md${NC}"
    echo ""
  fi

  # Symlink status
  SOURCE=$(get_source)
  SOURCE_PATH="$CONTEXT_ROOT/$SOURCE"

  echo -e "${BOLD}🔗 Symlink Status${NC}"
  echo -e "  Source: ${CYAN}$SOURCE${NC}"
  if [ -f "$SOURCE_PATH" ]; then
    echo -e "  ${GREEN}✓${NC} Source file exists"
  else
    echo -e "  ${RED}✗${NC} Source file missing — run ctx init"
  fi
  echo ""

  printf '%s\n' "$agents" | while IFS="|" read -r name path enabled; do
    [ -n "$name$path$enabled" ] || continue
    LINK_PATH="$PROJECT_ROOT/$path"
    if [ "$enabled" = "True" ] || [ "$enabled" = "true" ]; then
      if [ -L "$LINK_PATH" ] && [ -f "$LINK_PATH" ]; then
        echo -e "  [${GREEN}✓${NC}] ${BOLD}$name${NC} ($path) — linked → $(readlink "$LINK_PATH")"
      elif [ -L "$LINK_PATH" ]; then
        echo -e "  [${RED}✗${NC}] ${BOLD}$name${NC} ($path) — broken link (run ctx sync)"
      elif [ -f "$LINK_PATH" ]; then
        echo -e "  [${YELLOW}!${NC}] ${BOLD}$name${NC} ($path) — regular file exists (not a symlink)"
      else
        echo -e "  [${RED}✗${NC}] ${BOLD}$name${NC} ($path) — missing (run ctx sync)"
      fi
    else
      echo -e "  [${YELLOW}-${NC}] $name ($path) — disabled"
    fi
  done

  echo ""
  echo -e "  Enable agent:  ${CYAN}bash ctx.sh enable <n>${NC}"
  echo -e "  After changes: ${CYAN}bash ctx.sh sync${NC}"
}

# ── sync ───────────────────────────────────────────────
# Tracked rule links point inside the context directory, so a worktree needs that
# path to resolve. Link it to the shared context and keep the link out of Git.
_link_shared_context() {
  ctx_python - "$(py_path "$PROJECT_ROOT")" "$(py_path "$LOCAL_CONTEXT_DIR")" "$(py_path "$CONTEXT_DIR")" <<'PYEOF'
import os
import subprocess
import sys

project, local, shared = sys.argv[1:]
relative = os.path.relpath(local, project).replace(os.sep, "/")


def git(*args, allowed=()):
    result = subprocess.run(["git", "-C", project, *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode and result.returncode not in allowed:
        raise ValueError("Git {} failed: {}".format(
            args[0], result.stderr.decode("utf-8", errors="replace").strip()))
    return result


try:
    if os.path.lexists(local):
        if os.path.islink(local) and os.path.realpath(local) == os.path.realpath(shared):
            sys.exit(0)
        raise ValueError("{} already exists in this worktree. Preserve any records you need, move it away, "
                         "then run sync again to share {}".format(relative, shared))
    # A directory-only ignore rule does not match a symlink. Exclude the link before
    # creating it: committing it would replace the real directory in other checkouts.
    if git("check-ignore", "-q", "--", relative, allowed=(1,)).returncode:
        if "\n" in relative or "\r" in relative:
            raise ValueError("Context paths with line breaks cannot be excluded from Git")
        prefix = os.fsdecode(git("rev-parse", "--show-prefix").stdout).rstrip("\r\n")
        exclude = os.path.join(project, os.fsdecode(
            git("rev-parse", "--git-path", "info/exclude").stdout).rstrip("\r\n"))
        escaped = "".join("\\" + char if char in "\\*?[]!# " else char for char in prefix + relative)
        os.makedirs(os.path.dirname(exclude), exist_ok=True)
        with open(exclude, "a", encoding="utf-8", newline="\n") as stream:
            stream.write("\n# ctx-kit context shared by linked worktrees\n/" + escaped + "\n")
        if git("check-ignore", "-q", "--", relative, allowed=(1,)).returncode:
            raise ValueError("{} is still not ignored by Git; not creating the link".format(relative))
        print("  Added /{} to the repository's info/exclude (applies to every checkout)".format(escaped))
    parent = os.path.dirname(local)
    os.makedirs(parent, exist_ok=True)
    os.symlink(os.path.relpath(os.path.realpath(shared), os.path.realpath(parent)), local,
               target_is_directory=True)
    print("  Linked {} to the main checkout context: {}".format(relative, shared))
except (OSError, ValueError) as error:
    print("Error: {}".format(error), file=sys.stderr)
    sys.exit(1)
PYEOF
}

cmd_sync() {
  require_config
  resolve_context_dir
  local agents
  agents=$(get_agents) || return $?
  echo -e "${BOLD}[ctx sync] Syncing symlinks${NC}"
  echo ""
  if [ "$CONTEXT_STATE" = shared ]; then
    _link_shared_context || return $?
  fi

  SOURCE=$(get_source)
  SOURCE_PATH="$PROJECT_ROOT/$SOURCE"

  if [ ! -f "$SOURCE_PATH" ]; then
    echo -e "  ${RED}✗ Source file not found: $SOURCE${NC}"
    echo "    Create sample-context/AGENT_RULES.md first (run ctx init)."
    return 1
  fi

  # Detect every enabled target conflict before changing links.
  if ! ctx_python - "$(py_path "$CONFIG")" "$(py_path "$PROJECT_ROOT")" "$(py_path "$SOURCE_PATH")" <<'PY'
import json
import os
import sys

config_path, root, source = sys.argv[1:]
with open(config_path, encoding="utf-8") as stream:
    agents = json.load(stream)["agent_rules"]

def entry_path(path):
    return os.path.join(os.path.realpath(os.path.dirname(path)), os.path.basename(path))

conflicts = []
seen = set()
for agent in agents:
    if str(agent["enabled"]).lower() != "true" or agent["path"] in seen:
        continue
    path = agent["path"]
    seen.add(path)
    target = root + os.sep + path
    if entry_path(target) == entry_path(source):
        conflicts.append((path, "target is the configured source file; choose a different agent path in ctx.config.json."))
    elif os.path.lexists(target) and not (
        os.path.islink(target) and os.path.realpath(target) == os.path.realpath(source)
    ):
        conflicts.append((path, "already exists and is not a ctx-managed symlink. Move or rename it, then run bash ctx.sh sync."))

for path, reason in conflicts:
    print(f"  Conflict: {path}: {reason}", file=sys.stderr)
sys.exit(1 if conflicts else 0)
PY
  then
    if [ "${1:-}" = init ]; then
      echo "To initialize context without changing agent entry points, rerun init with --no-agent-links." >&2
    fi
    return 1
  fi

  # Collect enabled paths first so disabled rows that share a path
  # (e.g. multiple AGENTS.md-spec tools) don't remove an active symlink.
  ENABLED_PATHS=$(printf '%s\n' "$agents" | awk -F'|' '$3=="True" || $3=="true" {print $2}' | sort -u)

  printf '%s\n' "$agents" | while IFS="|" read -r name path enabled; do
    [ -n "$name$path$enabled" ] || continue
    LINK_PATH="$PROJECT_ROOT/$path"
    if [ "$enabled" = "True" ] || [ "$enabled" = "true" ]; then
      if [ ! -L "$LINK_PATH" ]; then
        mkdir -p "$(dirname "$LINK_PATH")"
        RELATIVE=$(ctx_python -c 'import os, sys; sys.stdout.reconfigure(newline="\n"); print(os.path.relpath(sys.argv[1], os.path.dirname(sys.argv[2])))' "$(py_path "$SOURCE_PATH")" "$(py_path "$LINK_PATH")")
        ln -s "$RELATIVE" "$LINK_PATH"
      fi
      echo -e "  ${GREEN}✓${NC} $name: $path → $SOURCE"
    else
      if echo "$ENABLED_PATHS" | grep -qx "$path"; then
        echo -e "  ${YELLOW}-${NC} $name ($path) disabled — kept (shared with an enabled agent)"
      elif [ -L "$LINK_PATH" ] && ctx_python - "$(py_path "$CONFIG")" "$(py_path "$PROJECT_ROOT")" "$(py_path "$SOURCE_PATH")" "$(py_path "$LINK_PATH")" <<'PY'
import json
import os
import sys

def entry_path(path):
    return os.path.join(os.path.realpath(os.path.dirname(path)), os.path.basename(path))

config_path, root, source, target = sys.argv[1:]
with open(config_path, encoding="utf-8") as stream:
    agents = json.load(stream)["agent_rules"]
protected = [source] + [root + os.sep + agent["path"] for agent in agents
                        if str(agent["enabled"]).lower() == "true"]
target_entry = entry_path(target)
for path in protected:
    current = entry_path(path)
    seen = set()
    while current not in seen:
        # Keep dependencies of the source and every enabled rule link.
        if current == target_entry:
            sys.exit(1)
        seen.add(current)
        if not os.path.islink(current):
            break
        current = entry_path(os.path.join(os.path.dirname(current), os.readlink(current)))
sys.exit(0 if os.path.realpath(target) == os.path.realpath(source) else 1)
PY
      then
        rm "$LINK_PATH"
        echo -e "  ${YELLOW}-${NC} $name: $path symlink removed (disabled)"
      else
        echo -e "  ${YELLOW}-${NC} $name ($path) disabled — skipped"
      fi
    fi
  done

  echo ""
  echo -e "  ${GREEN}Sync complete.${NC} Verify: bash ctx.sh status"
}

# ── export ─────────────────────────────────────────────
cmd_export() {
  require_config
  resolve_context_dir

  local ALL_MODE="false"
  while [ $# -gt 0 ]; do
    case "$1" in
      --all) ALL_MODE="true"; shift ;;
      *) echo "Unknown option: $1" >&2; return 1 ;;
    esac
  done

  echo -e "${BOLD}[ctx export] Context for web-based LLMs${NC}"
  echo -e "${CYAN}Copy the output below and paste it into Claude.ai, ChatGPT, etc.${NC}"
  echo ""

  SEPARATOR="=================================================================="

  echo "$SEPARATOR"
  echo "# Project Context (ctx-kit export)"
  echo "$SEPARATOR"
  echo ""

  if [ -f "$CONTEXT_DIR/MASTER_PLAN.md" ]; then
    echo "## [MASTER_PLAN]"
    cat "$CONTEXT_DIR/MASTER_PLAN.md"
    echo ""
  else
    echo -e "${YELLOW}⚠️  MASTER_PLAN.md not found — run ctx init${NC}"
  fi

  echo "$SEPARATOR"
  echo ""

  if [ -f "$CONTEXT_DIR/decisions.md" ]; then
    echo "## [DECISIONS]"
    cat "$CONTEXT_DIR/decisions.md"
    echo ""
  fi

  echo "$SEPARATOR"
  echo ""

  if [ -f "$CONTEXT_DIR/backlog.md" ]; then
    echo "## [BACKLOG]"
    cat "$CONTEXT_DIR/backlog.md"
    echo ""
  fi

  # Warm Digest (Milestones)
  if [ -f "$CONTEXT_DIR/work-log/timeline-digest.md" ]; then
    echo "$SEPARATOR"
    echo ""
    echo "## [PAST MILESTONES (WARM DIGEST)]"
    cat "$CONTEXT_DIR/work-log/timeline-digest.md"
    echo ""
  fi

  # Recent Work-log (Hot Context)
  if [ -f "$CONTEXT_DIR/work-log/timeline.jsonl" ]; then
    echo "$SEPARATOR"
    echo ""
    echo "## [RECENT WORK UNITS (HOT)]"
    cmd_timeline --limit 10 || return $?
  fi

  # Cold Archives (only if --all)
  if [ "$ALL_MODE" = "true" ] && [ -d "$CONTEXT_DIR/archive" ]; then
    echo "$SEPARATOR"
    echo ""
    echo "## [COLD ARCHIVES]"
    if [ -f "$CONTEXT_DIR/archive/completed-tasks.md" ]; then
      echo "### [Archived Tasks]"
      cat "$CONTEXT_DIR/archive/completed-tasks.md"
      echo ""
    fi
    if [ -f "$CONTEXT_DIR/archive/decisions-deprecated.md" ]; then
      echo "### [Archived Deprecated Decisions]"
      cat "$CONTEXT_DIR/archive/decisions-deprecated.md"
      echo ""
    fi
    context_python --read-only <<'PYEOF' || return $?
for path in archive_timeline_paths():
    entries = read_jsonl(path)
    print(f"### [Archived Timeline: {os.path.basename(path)}]\n")
    print("```jsonl")
    for entry in entries:
        print(json.dumps(entry, ensure_ascii=False))
    print("```\n")
PYEOF
  else
    if [ -d "$CONTEXT_DIR/archive" ]; then
      echo "$SEPARATOR"
      echo "> 📦 Cold archives omitted to save tokens. Use 'ctx export --all' to include full archives."
      echo ""
    fi
  fi

  echo "$SEPARATOR"
  echo ""
  echo -e "${GREEN}Export complete.${NC} Paste the above into your web LLM chat."
}

# ── list ───────────────────────────────────────────────
cmd_list() {
  require_config
  require_python
  local agents
  agents=$(get_agents) || return $?
  echo -e "${BOLD}[ctx list] Agents${NC}"
  echo ""
  printf '%s\n' "$agents" | while IFS="|" read -r name path enabled; do
    [ -n "$name$path$enabled" ] || continue
    if [ "$enabled" = "True" ] || [ "$enabled" = "true" ]; then
      echo -e "  ${GREEN}●${NC} $name  →  $path"
    else
      echo -e "  ${YELLOW}○${NC} $name  →  $path  (disabled)"
    fi
  done
  echo ""
  echo "  Enable:  bash ctx.sh enable <n>"
  echo "  Disable: bash ctx.sh disable <n>"
}

# ── enable / disable ───────────────────────────────────
cmd_enable() {
  require_config
  local NAME="$1"
  [ -z "$NAME" ] && { echo "Usage: bash ctx.sh enable <agent name>" >&2; cmd_list >&2; return 1; }
  _toggle_agent "$NAME" true
  cmd_sync
}

cmd_disable() {
  require_config
  local NAME="$1"
  [ -z "$NAME" ] && { echo "Usage: bash ctx.sh disable <agent name>" >&2; cmd_list >&2; return 1; }
  _toggle_agent "$NAME" false
  cmd_sync
}

_toggle_agent() {
  # Pass via env vars to prevent special character injection
  CTX_AGENT_NAME="$1" CTX_AGENT_STATE="$2" config_python << 'PYEOF'
import json, os

name   = os.environ["CTX_AGENT_NAME"]
state  = os.environ["CTX_AGENT_STATE"].lower() == "true"
config = os.environ["CTX_CONFIG"]

with open(config, encoding="utf-8") as f:
    d = json.load(f)

changed = []
for a in d["agent_rules"]:
    if a["name"].lower() == name.lower():
        a["enabled"] = state
        changed.append(a["name"])

if not changed:
    available = [a["name"] for a in d["agent_rules"]]
    raise ValueError(f"Agent {name!r} not found. Available: {available}")

write_config(d)
label = "enabled" if state else "disabled"
for agent_name in changed:
    print(f"  → {agent_name} {label}")
PYEOF
}

# ── generate ──────────────────────────────────────────
cmd_generate() {
  require_config
  resolve_context_dir
  require_python

  local TYPE="$1"
  [ -z "$TYPE" ] && { echo "Usage: bash ctx.sh generate <type>" >&2; echo "Types are defined in ctx.config.json under \"generate\"." >&2; exit 1; }

  echo -e "$BOLD[ctx generate $TYPE]$NC"
  echo ""

  CTX_TYPE="$TYPE" CTX_CONFIG="$(py_path "$CONFIG")" CTX_ROOT="$(py_path "$PROJECT_ROOT")" \
    CTX_CONTEXT_ROOT="$(py_path "$CONTEXT_ROOT")" CTX_CONTEXT="$(py_path "$CONTEXT_DIR")" ctx_python << 'PYEOF'
import glob
import json
import os
import shutil
import stat
import sys
import tempfile
from datetime import datetime

sys.stdout.reconfigure(newline="\n")
root = os.environ["CTX_ROOT"]
type_key = os.environ["CTX_TYPE"]
temporary = None
descriptor = None


def base_for(relative):
    # Paths under a shared context live in the main checkout, not this worktree.
    context_root = os.environ["CTX_CONTEXT_ROOT"]
    context = os.path.relpath(os.environ["CTX_CONTEXT"], context_root).split(os.sep)
    parts = os.path.normpath(relative).split(os.sep)
    return context_root if parts[:len(context)] == context else root


def output_state(path):
    try:
        info = os.lstat(path)
    except FileNotFoundError:
        return None
    if not stat.S_ISREG(info.st_mode):
        raise ValueError(f"Output must be a regular file, not a symlink or other file type: {path}")
    return (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, stat.S_IMODE(info.st_mode))


try:
    with open(os.environ["CTX_CONFIG"], encoding="utf-8") as stream:
        config = json.load(stream)
    generate = config.get("generate", {})
    if not isinstance(generate, dict) or type_key not in generate:
        raise ValueError(f"Generate type not found: {type_key}")
    settings = generate[type_key]
    if not isinstance(settings, dict):
        raise ValueError(f"Invalid generate settings for type: {type_key}")
    output = settings.get("output")
    patterns = settings.get("collect", [])
    if not isinstance(output, str) or not output:
        raise ValueError(f"Output is not defined for type: {type_key}")
    if not isinstance(patterns, list) or any(not isinstance(pattern, str) for pattern in patterns):
        raise ValueError("Generate collect must be an array of glob strings")

    output_path = base_for(output) + os.sep + output
    previous = output_state(output_path)
    output_real = os.path.normcase(os.path.realpath(output_path))

    # Freeze the inputs before creating a temporary file or changing the output.
    inputs = []
    skipped = []
    for pattern in patterns:
        if not pattern:
            continue
        base = base_for(pattern)
        for path in sorted(glob.glob(os.path.join(base, pattern), recursive=True)):
            try:
                info = os.stat(path)
            except FileNotFoundError:
                continue
            if not stat.S_ISREG(info.st_mode):
                continue
            same_path = os.path.normcase(os.path.realpath(path)) == output_real
            same_inode = previous is not None and (info.st_dev, info.st_ino) == previous[:2]
            if same_path or same_inode:
                skipped.append(os.path.relpath(path, base))
                continue
            inputs.append((path, os.path.relpath(path, base)))
    if not inputs:
        raise ValueError("No input files remain after excluding the output. Check collect patterns.")

    directory = os.path.dirname(os.path.abspath(output_path))
    os.makedirs(directory, exist_ok=True)
    descriptor, temporary = tempfile.mkstemp(prefix=".ctx-write-", dir=directory)
    with os.fdopen(descriptor, "wb") as stream:
        descriptor = None
        header = (
            f"# {type_key} Context — generated by ctx\n"
            f"# {datetime.now():%Y-%m-%d}\n"
            "# Paste this into your LLM with a prompt like:\n"
            f"#   \"Generate a {type_key} document based on the following source files:\"\n\n"
        )
        stream.write(header.encode("utf-8"))
        for path, relative in inputs:
            stream.write(f"\n## [{relative}]\n\n".encode("utf-8"))
            with open(path, "rb") as source:
                shutil.copyfileobj(source, stream)
            stream.write(b"\n")
        stream.flush()
        if previous is not None:
            os.chmod(temporary, previous[-1])
        os.fsync(stream.fileno())

    if output_state(output_path) != previous:
        raise ValueError(f"Output changed during generation; preserving it: {output_path}")
    os.replace(temporary, output_path)
    temporary = None

    for relative in skipped:
        print(f"  ~ Skipped output file: {relative}")
    for _, relative in inputs:
        print(f"  + {relative}")
    print(f"\n  ✓ {len(inputs)} file(s) collected → {output}")
    print("  Open and paste into your LLM.")
except (OSError, ValueError) as error:
    print(f"Error: {error}", file=sys.stderr)
    sys.exit(1)
finally:
    if descriptor is not None:
        os.close(descriptor)
    if temporary is not None:
        os.unlink(temporary)
PYEOF
}

# ── work-log ───────────────────────────────────────────
cmd_log() {
  require_config
  resolve_context_dir
  require_python

  local SUMMARY="" TITLE="" COMMIT="" FILES="" TYPE="work"
  while [ $# -gt 0 ]; do
    case "$1" in
      --summary|-s) need_value "$1" "$#" || return 1; SUMMARY="$2"; shift 2 ;;
      --title|-t) need_value "$1" "$#" || return 1; TITLE="$2"; shift 2 ;;
      --commit|-c) need_value "$1" "$#" || return 1; COMMIT="$2"; shift 2 ;;
      --files|-f) need_value "$1" "$#" || return 1; FILES="$2"; shift 2 ;;
      --type) need_value "$1" "$#" || return 1; TYPE="$2"; shift 2 ;;
      --help|-h)
        echo "Usage: bash ctx.sh log --summary \"...\" [--title \"...\"] [--commit <id>] [--files a,b] [--type work|docs|release]"
        return 0
        ;;
      -*) echo "Unknown option: $1" >&2; return 1 ;;
      *)
        if [ -z "$SUMMARY" ]; then SUMMARY="$1"; else SUMMARY="$SUMMARY $1"; fi
        shift
        ;;
    esac
  done

  if [ -z "$SUMMARY" ]; then
    echo "Usage: bash ctx.sh log --summary \"what changed\" [--commit <id>] [--title \"...\"]" >&2
    return 1
  fi

  require_durable_context || return $?
  local LOG_DIR="$CONTEXT_DIR/work-log"
  local LOG_FILE="$LOG_DIR/timeline.jsonl"
  local CTX_COMMAND="bash ${SCRIPT_PATH#$PROJECT_ROOT/}"
  mkdir -p "$LOG_DIR"

  CTX_ROOT="$(py_path "$PROJECT_ROOT")" CTX_LOG_FILE="$(py_path "$LOG_FILE")" CTX_SUMMARY="$SUMMARY" CTX_TITLE="$TITLE" CTX_COMMIT="$COMMIT" CTX_FILES="$FILES" CTX_TYPE="$TYPE" CTX_COMMAND="$CTX_COMMAND" context_python << 'PYEOF'
import json
import os
from uuid import uuid4
from datetime import datetime, timezone

root = os.environ["CTX_ROOT"]
log_file = os.environ["CTX_LOG_FILE"]
summary = os.environ["CTX_SUMMARY"].strip()
if not summary:
    raise ValueError("Work-log summary must not be empty")
title = os.environ["CTX_TITLE"].strip() or summary.splitlines()[0][:80]
commit = os.environ["CTX_COMMIT"].strip()
files = [f.strip() for f in os.environ["CTX_FILES"].split(",") if f.strip()]
entry_type = os.environ["CTX_TYPE"].strip() or "work"
ctx_command = os.environ["CTX_COMMAND"].strip() or "bash ctx.sh"

status_args = ["status", "--porcelain=v1", "-z", "--untracked-files=all", "--", "."]
lock_path = os.path.relpath(os.path.join(os.environ["CTX_STORAGE_DIR"], "work-log", ".ctx.lock"), root)
if not (lock_path == ".." or lock_path.startswith(".." + os.sep)):
    status_args.append(":(exclude,literal)" + lock_path.replace(os.sep, "/"))
probe = git_output(root, ["rev-parse", "--is-inside-work-tree"], allow_no_repository=True)
in_worktree = probe is not None and probe.strip() == "true"
branch = git_output(root, ["branch", "--show-current"]).strip() if in_worktree else ""
status = git_output(root, status_args) if in_worktree else ""
dirty = bool(status)

full_commit = None
if not commit:
    commit = "uncommitted"
    if in_worktree and not dirty:
        full_commit = git_output(root, ["rev-parse", "--verify", "--quiet", "HEAD"],
                                 allow_unborn_head=True)
        if full_commit is not None:
            full_commit = full_commit.strip()
            commit = git_output(root, ["rev-parse", "--short", full_commit]).strip()

if commit == "uncommitted":
    full_commit = "uncommitted"
elif full_commit is None:
    full_commit = git_output(root, ["rev-parse", "--verify", "--end-of-options", commit]).strip()
else:
    full_commit = full_commit.strip()

if not files and commit != "uncommitted":
    files = git_paths(root, ["show", "--name-only", "--format=", "-z", full_commit, "--"])
elif not files:
    records = iter(status.split("\0"))
    for record in records:
        if not record:
            continue
        if len(record) < 4 or record[2] != " ":
            raise ValueError("Invalid Git status record")
        files.append(record[3:])
        # Porcelain -z lists the destination before the source for a rename/copy.
        if "R" in record[:2] or "C" in record[:2]:
            if not next(records, None):
                raise ValueError("Incomplete Git rename/copy status record")

entry = {
    "id": str(uuid4()),
    "createdAt": datetime.now(timezone.utc).isoformat(),
    "type": entry_type,
    "title": title,
    "summary": summary,
    "commit": commit,
    "fullCommit": full_commit,
    "branch": branch,
    "dirty": dirty,
    "files": files,
}

append_jsonl(log_file, entry)

readme = os.path.join(os.path.dirname(log_file), "README.md")
if not os.path.exists(readme):
    with open(readme, "w", encoding="utf-8") as f:
        f.write("# Work Log\n\n")
        f.write(f"Commit/work-unit timeline generated by `{ctx_command} log`.\n\n")
        f.write("- Source of truth: `timeline.jsonl`\n")
        f.write(f"- View: `{ctx_command} timeline --limit 20`\n")

print(f"Recorded work-log entry: {entry['commit']} — {entry['title']}")
print(f"Path: {os.path.relpath(log_file, root)}")
PYEOF
}

cmd_timeline() {
  require_config
  resolve_context_dir
  require_python

  local LIMIT="20" COMMIT="" JSON_MODE="false"
  while [ $# -gt 0 ]; do
    case "$1" in
      --limit|-n) need_value "$1" "$#" || return 1; LIMIT="$2"; shift 2 ;;
      --commit|-c) need_value "$1" "$#" || return 1; COMMIT="$2"; shift 2 ;;
      --json) JSON_MODE="true"; shift ;;
      --help|-h)
        echo "Usage: bash ctx.sh timeline [--limit 20] [--commit <id>] [--json]"
        return 0
        ;;
      *) echo "Unknown option: $1" >&2; return 1 ;;
    esac
  done

  case "$LIMIT" in
    ''|*[!0-9]*) echo "Error: --limit requires a non-negative integer." >&2; return 1 ;;
  esac

  local LOG_FILE="$CONTEXT_DIR/work-log/timeline.jsonl"
  if [ ! -f "$LOG_FILE" ]; then
    echo "No work-log entries yet. Add one with: bash ctx.sh log --summary \"what changed\""
    return 0
  fi

  CTX_ROOT="$(py_path "$PROJECT_ROOT")" CTX_LOG_FILE="$(py_path "$LOG_FILE")" CTX_LIMIT="$LIMIT" CTX_COMMIT="$COMMIT" CTX_JSON="$JSON_MODE" context_python --read-only << 'PYEOF'
import json
import os

root = os.environ["CTX_ROOT"]
log_file = os.environ["CTX_LOG_FILE"]
limit = int(os.environ["CTX_LIMIT"])
commit_filter = os.environ["CTX_COMMIT"].strip()
json_mode = os.environ["CTX_JSON"] == "true"

entries = read_jsonl(log_file)

if commit_filter:
    entries = [
        e for e in entries
        if any(isinstance(e.get(key), str) and e[key].startswith(commit_filter)
               for key in ("commit", "fullCommit"))
    ]

entries = list(reversed(entries))[:limit]

if json_mode:
    print(json.dumps(entries, ensure_ascii=False, indent=2))
    raise SystemExit

if not entries:
    print("No work-log entries matched.")
    raise SystemExit

print("[ctx timeline]")
print(f"Source: {os.path.relpath(log_file, root)}")
print("")

def display_value(value):
    return value if isinstance(value, str) else json.dumps(value, ensure_ascii=False)


for entry in entries:
    dirty = " +dirty" if entry.get("dirty") else ""
    branch_value = entry.get("branch", "")
    branch = " (" + display_value(branch_value) + ")" if branch_value != "" else ""
    created = entry.get("createdAt", "")
    date = created[:10] if isinstance(created, str) else display_value(created)
    commit = display_value(entry.get("commit", "uncommitted"))
    print(f"- {date} {commit}{dirty}{branch}")
    print("  " + display_value(entry.get("title", "")))
    summary = entry.get("summary", "")
    if not isinstance(summary, str):
        print("  " + display_value(summary))
    elif summary and summary != entry.get("title", ""):
        for line in summary.splitlines()[:4]:
            print(f"  {line}")
    files = entry.get("files", [])
    if not isinstance(files, list):
        print("  files: " + json.dumps(files, ensure_ascii=False))
    elif files:
        shown = ", ".join(display_value(value) for value in files[:5])
        suffix = f" +{len(files) - 5} more" if len(files) > 5 else ""
        print(f"  files: {shown}{suffix}")
    print("")
PYEOF
}

# ── backfill ───────────────────────────────────────────
cmd_backfill() {
  require_config
  resolve_context_dir
  require_python

  local LIMIT="30" ALL_MODE="false" TYPE="work"
  while [ $# -gt 0 ]; do
    case "$1" in
      --limit|-n) need_value "$1" "$#" || return 1; LIMIT="$2"; shift 2 ;;
      --all)      ALL_MODE="true"; shift ;;
      --type)     need_value "$1" "$#" || return 1; TYPE="$2"; shift 2 ;;
      --help|-h)
        echo "Usage: bash ctx.sh backfill [--limit 30] [--all] [--type work|docs]"
        return 0
        ;;
      *) echo "Unknown option: $1" >&2; return 1 ;;
    esac
  done

  case "$LIMIT" in
    ''|*[!0-9]*) echo "Error: --limit requires a non-negative integer." >&2; return 1 ;;
  esac

  if ! git -C "$PROJECT_ROOT" rev-parse HEAD >/dev/null 2>&1; then
    echo -e "${YELLOW}No Git commits found to backfill.${NC}"
    return 0
  fi

  require_durable_context || return $?
  local LOG_DIR="$CONTEXT_DIR/work-log"
  local LOG_FILE="$LOG_DIR/timeline.jsonl"
  mkdir -p "$LOG_DIR"

  CTX_ROOT="$(py_path "$PROJECT_ROOT")" CTX_LOG_FILE="$(py_path "$LOG_FILE")" CTX_LIMIT="$LIMIT" CTX_ALL="$ALL_MODE" CTX_TYPE="$TYPE" context_python << 'PYEOF'
import json
import os
import subprocess
from datetime import datetime, timezone

root = os.environ["CTX_ROOT"]
log_file = os.environ["CTX_LOG_FILE"]
limit = int(os.environ["CTX_LIMIT"])
all_mode = os.environ["CTX_ALL"] == "true"
entry_type = os.environ["CTX_TYPE"]

existing_entries = read_jsonl(log_file)
existing_commits = existing_commit_refs(root, existing_entries)
new_entries = [entry for entry in git_commit_entries(
    root, limit=None if all_mode else limit, entry_type=entry_type)
    if entry["fullCommit"] not in existing_commits and entry["commit"] not in existing_commits]

if not new_entries:
    print(f"[ctx backfill] No new Git commits to backfill (already up to date).")
    raise SystemExit(0)

all_combined = existing_entries + new_entries
all_combined.sort(key=lambda x: x.get("createdAt", ""))

writes = []
readme = os.path.join(os.path.dirname(log_file), "README.md")
if not os.path.exists(readme):
    writes.append((readme,
        "# Work Log\n\n"
        "Commit/work-unit timeline generated by `ctx log` & `ctx backfill`.\n\n"
        "- Source of truth: `timeline.jsonl`\n"
        "- View: `ctx timeline --limit 20`\n"
    ))
writes.append((log_file, "".join(
    json.dumps(entry, ensure_ascii=False) + "\n" for entry in all_combined
)))
replace_staged_text_writes(stage_text_writes(writes))

print(f"[ctx backfill] ✓ Backfilled {len(new_entries)} commit(s) into timeline.jsonl")
PYEOF
}

# ── archive ────────────────────────────────────────────
cmd_archive() {
  require_config
  resolve_context_dir
  require_python

  local KEEP="30" DO_TASKS="true" DO_LOGS="true" DO_DECISIONS="true"
  while [ $# -gt 0 ]; do
    case "$1" in
      --keep|-k)
        if [ $# -lt 2 ]; then
          echo "Error: --keep requires a non-negative integer." >&2
          return 1
        fi
        KEEP="$2"; shift 2
        ;;
      --no-tasks)     DO_TASKS="false"; shift ;;
      --no-logs)      DO_LOGS="false"; shift ;;
      --no-decisions) DO_DECISIONS="false"; shift ;;
      --help|-h)
        echo "Usage: bash ctx.sh archive [--keep 30] [--no-tasks] [--no-logs] [--no-decisions]"
        echo ""
        echo "Options:"
        echo "  --keep, -k <N>  Number of recent timeline entries to keep in timeline.jsonl (default: 30)"
        echo "  --no-tasks      Do not archive completed tasks from MASTER_PLAN.md"
        echo "  --no-logs       Do not archive timeline.jsonl logs"
        echo "  --no-decisions  Do not archive deprecated/superseded ADRs from decisions.md"
        return 0
        ;;
      *) echo "Unknown option: $1" >&2; return 1 ;;
    esac
  done

  case "$KEEP" in
    ''|*[!0-9]*)
      echo "Error: --keep requires a non-negative integer." >&2
      return 1
      ;;
  esac

  echo -e "${BOLD}[ctx archive] Archiving completed tasks, old logs, and deprecated decisions${NC}"
  echo ""

  require_durable_context || return $?
  local ARCHIVE_DIR="$CONTEXT_DIR/archive"
  mkdir -p "$ARCHIVE_DIR"

  CTX_ROOT="$(py_path "$PROJECT_ROOT")" CTX_DIR="$(py_path "$CONTEXT_DIR")" CTX_KEEP="$KEEP" CTX_TASKS="$DO_TASKS" CTX_LOGS="$DO_LOGS" CTX_DECISIONS="$DO_DECISIONS" context_python << 'PYEOF'
import json
import os
import re
from datetime import datetime

context_dir = os.environ["CTX_DIR"]
archive_dir = os.path.join(context_dir, "archive")
os.makedirs(archive_dir, exist_ok=True)
keep_count = int(os.environ["CTX_KEEP"])
do_tasks = os.environ["CTX_TASKS"] == "true"
do_logs = os.environ["CTX_LOGS"] == "true"
do_decisions = os.environ.get("CTX_DECISIONS", "true") == "true"

today_str = datetime.now().strftime("%Y-%m-%d")

# Validate every JSONL input before preparing any source changes. Existing
# archive months also feed the digest, including months receiving no new logs.
timeline_path = os.path.join(context_dir, "work-log", "timeline.jsonl")
entries = read_jsonl(timeline_path) if do_logs else []
archive_entries = {
    name: read_jsonl(os.path.join(archive_dir, name))
    for name in sorted(os.listdir(archive_dir))
    if name.startswith("timeline-") and name.endswith(".jsonl")
}
destination_writes = []
source_writes = []
messages = []


def read_text(path):
    if not os.path.exists(path):
        return ""
    with open(path, encoding="utf-8") as stream:
        return stream.read()


def jsonl_text(records):
    return "".join(json.dumps(record, ensure_ascii=False) + "\n" for record in records)


# Prepare task archival without changing MASTER_PLAN.md yet.
if do_tasks:
    master_plan_path = os.path.join(context_dir, "MASTER_PLAN.md")
    if os.path.exists(master_plan_path):
        with open(master_plan_path, "r", encoding="utf-8") as f:
            lines = f.readlines()

        new_lines = []
        completed_tasks = []
        task_regex = re.compile(r"^\s*[-*]\s*\[[xX]\]\s*(.*)$")

        for line in lines:
            m = task_regex.match(line)
            if m:
                completed_tasks.append(line.rstrip())
            else:
                new_lines.append(line)

        if completed_tasks:
            full_text = "".join(new_lines)
            if "archive/completed-tasks.md" not in full_text:
                header_m = re.search(r"(#\s+.*?\n)", full_text)
                notice = f"\n> 📦 Archived completed tasks: `archive/completed-tasks.md`\n"
                if header_m:
                    idx = header_m.end()
                    full_text = full_text[:idx] + notice + full_text[idx:]
                else:
                    full_text = notice + full_text
                new_lines = [full_text]

            archive_task_path = os.path.join(archive_dir, "completed-tasks.md")
            archived = read_text(archive_task_path)
            if not os.path.exists(archive_task_path):
                archived = "# Completed Tasks Archive\n\n> Historical record of completed tasks moved from MASTER_PLAN.md\n\n"
            archived += f"\n### Archived on {today_str}\n\n"
            archived += "".join(task + "\n" for task in completed_tasks)
            destination_writes.append((archive_task_path, archived))
            source_writes.append((master_plan_path, "".join(new_lines)))
            messages.append(f"  ✓ Archived {len(completed_tasks)} completed task(s) → archive/completed-tasks.md")
        else:
            messages.append("  ~ No completed tasks to archive in MASTER_PLAN.md")

# Prepare deprecated/superseded decision archival.
if do_decisions:
    decisions_path = os.path.join(context_dir, "decisions.md")
    if os.path.exists(decisions_path):
        with open(decisions_path, "r", encoding="utf-8") as f:
            content = f.read()

        adr_pattern = re.compile(r"(?=(?:^#{2,4}\s+(?:\[?ADR[-_#\d]|\[ADR|ADR\s*:\s*|ADR\s+\d+)))", re.MULTILINE)
        sections = adr_pattern.split(content)
        header = sections[0]
        adrs = sections[1:]

        active_adrs = []
        deprecated_adrs = []
        dep_regex = re.compile(
            r"(?:\*{0,2}(?:상태|Status)\*{0,2}\s*:\s*\*{0,2}(?:대체됨|폐기됨|Superseded|Deprecated|Obsolete|Cancelled)|\[\s*(?:Status|상태)\s*:\s*(?:대체됨|폐기됨|Superseded|Deprecated|Obsolete|Cancelled)[^\]]*\])",
            re.IGNORECASE
        )

        for adr in adrs:
            if dep_regex.search(adr):
                deprecated_adrs.append(adr.strip())
            else:
                active_adrs.append(adr.strip())

        if deprecated_adrs:
            archive_dec_path = os.path.join(archive_dir, "decisions-deprecated.md")
            archived = read_text(archive_dec_path)
            if not os.path.exists(archive_dec_path):
                archived = "# Deprecated Architecture Decisions Archive\n\n> Historical record of deprecated or superseded ADRs moved from decisions.md\n\n---\n\n"
            archived += f"\n### Archived on {today_str}\n\n"
            archived += "".join(adr + "\n\n---\n\n" for adr in deprecated_adrs)
            destination_writes.append((archive_dec_path, archived))

            if "archive/decisions-deprecated.md" not in header:
                header_m = re.search(r"(#\s+.*?\n)", header)
                notice = f"\n> 📦 Archived Deprecated ADRs: `archive/decisions-deprecated.md`\n"
                if header_m:
                    idx = header_m.end()
                    header = header[:idx] + notice + header[idx:]
                else:
                    header = notice + header

            new_decisions_content = header.rstrip() + "\n\n"
            for a in active_adrs:
                new_decisions_content += a + "\n\n"

            source_writes.append((decisions_path, new_decisions_content))
            messages.append(f"  ✓ Archived {len(deprecated_adrs)} deprecated ADR(s) → archive/decisions-deprecated.md")
        else:
            messages.append("  ~ No deprecated ADRs to archive in decisions.md")

# Every moving row is a distinct occurrence, even with identical legacy data.
# The transaction journal identifies interrupted retries without deduplication.
archived_log_count = 0
if do_logs and os.path.exists(timeline_path):
    if len(entries) > keep_count:
        cutoff = len(entries) - keep_count
        to_archive = entries[:cutoff]
        to_keep = entries[cutoff:]

        monthly_groups = {}
        for item in to_archive:
            created = item.get("createdAt", "")
            month = created[:7] if re.match(r"^\d{4}-\d{2}", created) else "legacy"
            monthly_groups.setdefault(month, []).append(item)

        for month, group in monthly_groups.items():
            name = f"timeline-{month}.jsonl"
            monthly_entries = list(archive_entries.get(name, []))
            monthly_entries.extend(group)
            archived_log_count += len(group)
            archive_entries[name] = monthly_entries
            destination_writes.append((os.path.join(archive_dir, name), jsonl_text(monthly_entries)))

        source_writes.append((timeline_path, jsonl_text(to_keep)))
        messages.append(f"  ✓ Archived {archived_log_count} log entries → archive/timeline-YYYY-MM.jsonl (kept {len(to_keep)} active)")
    else:
        messages.append(f"  ~ Timeline entries ({len(entries)}) <= keep threshold ({keep_count}), no logs to archive")

# Build the digest from the prospective archive before replacing any files.
digest_writes = []
if archive_entries:
    digest_path = os.path.join(context_dir, "work-log", "timeline-digest.md")
    digest = [
        "# Timeline Digest & Milestones\n\n",
        "> Compressed summary of archived past work units and milestones.\n",
        f"> Last Generated: {today_str}\n\n",
    ]
    for name, month_entries in sorted(archive_entries.items()):
        month_label = name[len("timeline-"):-len(".jsonl")]
        if month_entries:
            digest.append(f"## Milestone {month_label} ({len(month_entries)} units)\n\n")
            for entry in month_entries:
                date_prefix = entry.get("createdAt", "")[:10]
                title = entry.get("title", "")
                commit = entry.get("commit", "")
                commit_tag = f" `[{commit}]`" if commit and commit not in ("uncommitted", "pending") else ""
                digest.append(f"- **{date_prefix}**: {title}{commit_tag}\n")
            digest.append("\n")
    digest_writes.append((digest_path, "".join(digest)))
    messages.append("  ✓ Generated warm milestone digest → work-log/timeline-digest.md")

# Stage everything before persisting the recovery journal and replacing files.
# The journal rolls interrupted replacements forward before the next writer,
# preserving each occurrence without mistaking matching new rows for retries.
writes = destination_writes + digest_writes + source_writes
transactional_text_writes(writes)
for message in messages:
    print(message)
PYEOF

  # 4. Auto-commit archives to local context Git if initialized
  if [ -d "$CONTEXT_DIR/.git" ]; then
    local timestamp
    timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    context_git_commit "chore(context): archive completed tasks, past logs, and decisions ($timestamp)" \
      "  ✓ Auto-committed archives to local context Git."
  fi

  echo ""
  echo -e "${GREEN}🎉 Archiving complete!${NC}"
  echo "  Active context is now compact and optimized for AI sessions."
}

# ── hook ───────────────────────────────────────────────
_resolve_hook_dir() {
  require_python
  ctx_python - "$1" "$(py_path "$PROJECT_ROOT")" "$(py_path "$CONTEXT_DIR")" <<'PYEOF'
import os
import stat
import subprocess
import sys

mode, root, context = sys.argv[1:]
root = os.path.realpath(root)

def git(*args, allowed=()):
    result = subprocess.run(["git", "-C", root, *args], stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, timeout=5)
    if result.returncode and result.returncode not in allowed:
        detail = result.stderr.decode("utf-8", errors="replace").strip()
        raise ValueError("Git {} failed: {}".format(args[0], detail or result.returncode))
    return result

def path(result):
    value = os.fsdecode(result.stdout)
    if value.endswith("\n"):
        value = value[:-1]
    if not value or "\n" in value or "\r" in value:
        raise ValueError("Git hook and checkout paths must be nonempty and contain no line breaks.")
    return os.path.join(root, value)

def same_path(left, right):
    if os.path.normcase(left) == os.path.normcase(right):
        return True
    try:
        return os.path.samefile(left, right)
    except (FileNotFoundError, NotADirectoryError):
        return False

def inside(parent, child):
    while not same_path(parent, child):
        ancestor = os.path.dirname(child)
        if ancestor == child:
            return False
        child = ancestor
    return True

def tracked_hook_directory(directory):
    # Check indexed directory prefixes by identity. The index can retain a
    # different spelling after a case-only rename on a case-insensitive volume.
    path = directory
    depth = 0
    while not same_path(path, root):
        depth += 1
        ancestor = os.path.dirname(path)
        if ancestor == path:
            raise ValueError(f"Hook directory changed during validation: {directory}")
        path = ancestor
    seen = set()
    for entry in git("ls-files", "-z").stdout.split(b"\0"):
        parts = os.fsdecode(entry).split("/", depth)
        prefix = tuple(parts[:depth])
        if entry and len(parts) >= depth and prefix not in seen:
            seen.add(prefix)
            if same_path(directory, os.path.join(root, *prefix)):
                return True
    return False

def has_inactive_wrapper(directory):
    for name in ("pre-commit", "post-commit"):
        hook = os.path.join(directory, name)
        if os.path.lexists(hook + ".ctx-kit-original"):
            return True
        if os.path.isfile(hook) and not os.path.islink(hook):
            try:
                flags = os.O_RDONLY | getattr(os, "O_NONBLOCK", 0) | getattr(os, "O_NOFOLLOW", 0)
                with os.fdopen(os.open(hook, flags), "rb") as stream:
                    info = os.fstat(stream.fileno())
                    if not stat.S_ISREG(info.st_mode):
                        continue
                    if b"# --- BEGIN CTX-KIT" in stream.read(16384):
                        return True
                    # The previous inline hook was appended to the user's script.
                    if info.st_size > 16384:
                        stream.seek(max(0, info.st_size - 4096))
                        if b"# --- BEGIN CTX-KIT" in stream.read(4096):
                            return True
            except OSError:
                continue
    return False

def shared_config_points_to(hook_dir):
    for scope in ("--local", "--global", "--system"):
        shared = git("config", scope, "--includes", "--path", "--get", "core.hooksPath", allowed=(1, 128))
        if not shared.returncode:
            try:
                if same_path(os.path.realpath(path(shared)), hook_dir):
                    return True
            except (OSError, ValueError):
                continue
    return False

try:
    checkout = os.path.realpath(path(git("rev-parse", "--show-toplevel")))
    if not same_path(checkout, root):
        raise ValueError("The ctx-kit project root must be the Git checkout root.")
    common = os.path.realpath(path(git("rev-parse", "--git-common-dir")))
    default = os.path.join(common, "hooks")
    configured = git("config", "--path", "--get", "core.hooksPath", allowed=(1,))
    effective = default if configured.returncode else path(configured)
    hook_dir = os.path.realpath(effective)
    default_path = not os.path.islink(default) and same_path(hook_dir, default)

    writes_hooks = mode in ("preflight", "install", "uninstall")
    if writes_hooks:
        if same_path(hook_dir, root) or not inside(root, hook_dir):
            if mode == "uninstall" and default_path:
                git_dir = os.path.realpath(path(git("rev-parse", "--git-dir")))
                if not same_path(git_dir, common):
                    print(f"Warning: Shared hooks at {hook_dir} remain installed. Disabling Git sync for this checkout.", file=sys.stderr)
                    sys.exit(3)
            raise ValueError(f"Cannot manage hooks at {hook_dir}: the path must be inside this checkout. "
                             "Linked worktrees may use a shared hooks directory; use checkout-local hooks or run log/backfill manually.")
        if inside(os.path.realpath(context), hook_dir):
            raise ValueError(f"Cannot manage hooks inside the ctx-kit context: {hook_dir}")
        # Only the actual default hooks directory is supported inside Git metadata.
        if inside(common, hook_dir) and not default_path:
            raise ValueError(f"Cannot manage hooks in this Git metadata directory: {hook_dir}")
        # Git uses the configured path as written. A missing component before '..'
        # can make it unusable even when the normalized destination exists.
        if not configured.returncode and not os.path.isdir(effective):
            raise ValueError(f"Custom hook directory does not exist or is not a directory: {effective}")
        if not default_path:
            if not os.path.isdir(hook_dir):
                raise ValueError(f"Custom hook directory does not exist or is not a directory: {hook_dir}")
            parent = hook_dir
            while not same_path(parent, root):
                if os.path.lexists(os.path.join(parent, ".git")):
                    raise ValueError(f"Cannot manage hooks inside another checkout: {hook_dir}")
                parent = os.path.dirname(parent)
            if tracked_hook_directory(hook_dir):
                raise ValueError(f"Cannot manage hooks in a directory with Git-tracked files: {hook_dir}")
        elif os.path.lexists(hook_dir) and not os.path.isdir(hook_dir):
            raise ValueError(f"Hook path is not a directory: {hook_dir}")

    if mode == "install" and not configured.returncode:
        worktrees = git("worktree", "list", "--porcelain").stdout.splitlines()
        if sum(line.startswith(b"worktree ") for line in worktrees) > 1:
            extension = git("config", "--bool", "--get", "extensions.worktreeConfig", allowed=(1,))
            if extension.stdout.strip() != b"true" or git(
                    "config", "--worktree", "--path", "--get", "core.hooksPath", allowed=(1,)
            ).stdout != configured.stdout:
                print("Warning: core.hooksPath is not checkout-specific. A shared setting can redirect hooks in other worktrees.",
                      file=sys.stderr)
            elif shared_config_points_to(hook_dir):
                print(f"Warning: A shared core.hooksPath also resolves to {hook_dir}. Check hook resolution in other worktrees.",
                      file=sys.stderr)

    if (mode in ("install", "uninstall", "status") and not default_path
            and not os.path.islink(default) and inside(root, default) and has_inactive_wrapper(default)):
        print(f"Warning: Inactive ctx-kit hook files at {default}. See hook troubleshooting before switching paths.",
              file=sys.stderr)

    sys.stdout.reconfigure(newline="\n")
    print((hook_dir if writes_hooks else effective).replace(os.sep, "/"))
except (OSError, ValueError, subprocess.TimeoutExpired) as error:
    print(f"Error: {error}", file=sys.stderr)
    sys.exit(1)
PYEOF
}

_manage_git_hook() {
  local hook_name="${2:-pre-commit}"
  ctx_python - "$1" "$(py_path "$3")" "$hook_name" <<'PYEOF'
import errno
import os
import stat
import sys
import tempfile

action, directory, name = sys.argv[1:]
hook = os.path.join(directory, name)
backup = hook + ".ctx-kit-original"
begin = b"# --- BEGIN CTX-KIT GIT-SYNC HOOK ---"
end = b"# --- END CTX-KIT GIT-SYNC HOOK ---"
ctx_block = b'''if [ -f "ctx.sh" ]; then
  bash ctx.sh _hook_run_pre_commit
elif [ -f "scripts/ctx.sh" ]; then
  bash scripts/ctx.sh _hook_run_pre_commit
fi
'''
legacy = b"\n" + begin + b"\n" + ctx_block + end + b"\n"
previous = b'''ctx_original_hook="$(dirname "$0")/pre-commit.ctx-kit-original"
'''
with_original = previous + b'''if [ ! -e "$ctx_original_hook" ] && [ ! -L "$ctx_original_hook" ]; then
  echo "Error: original pre-commit hook is missing: $ctx_original_hook" >&2
  exit 1
fi
if [ -x "$ctx_original_hook" ]; then
  "$ctx_original_hook" "$@"
  ctx_original_status=$?
  if [ "$ctx_original_status" -ne 0 ]; then
    exit "$ctx_original_status"
  fi
fi
'''
without_original = previous + b'''if [ -e "$ctx_original_hook" ] || [ -L "$ctx_original_hook" ]; then
  echo "Error: unexpected pre-commit hook backup: $ctx_original_hook" >&2
  exit 1
fi
'''

def wrapper(original):
    if name == "post-commit":
        original_post = (with_original if original else without_original).replace(b"pre-commit", b"post-commit")
        original_post = original_post.replace(
            b'  if [ "$ctx_original_status" -ne 0 ]; then\n    exit "$ctx_original_status"\n  fi\n', b"")
        post_block = b'''if [ -f "ctx.sh" ]; then
  if ! bash ctx.sh _hook_run_post_commit "$ctx_head"; then
    echo "[ctx] Warning: post-commit recording or context snapshot failed. Run bash ctx.sh backfill to recover missing records." >&2
  fi
elif [ -f "scripts/ctx.sh" ]; then
  if ! bash scripts/ctx.sh _hook_run_post_commit "$ctx_head"; then
    echo "[ctx] Warning: post-commit recording or context snapshot failed. Run bash scripts/ctx.sh backfill to recover missing records." >&2
  fi
fi
exit "$ctx_original_status"
'''
        return (b"#!/bin/sh\n# --- BEGIN CTX-KIT POST-COMMIT HOOK ---\n"
                + b'ctx_head=$(git rev-parse --verify HEAD) || ctx_head=""\nctx_original_status=0\n'
                + original_post + post_block + b"# --- END CTX-KIT POST-COMMIT HOOK ---\n")
    return (b"#!/bin/sh\n" + begin + b"\n"
            + (with_original if original else without_original) + ctx_block + end + b"\n")

def inspect(path):
    if not os.path.lexists(path):
        return None
    info = os.lstat(path)
    if not (stat.S_ISREG(info.st_mode) or stat.S_ISLNK(info.st_mode)):
        raise ValueError(f"Refusing non-file hook path: {path}")
    return info

def replace_text(path, content, mode):
    fd, temporary = tempfile.mkstemp(prefix=".ctx-hook-", dir=os.path.dirname(path))
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(content)
            os.chmod(temporary, mode)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)

try:
    if (action != "status"
            and os.path.normcase(os.path.realpath(directory)) != os.path.normcase(os.path.abspath(directory))):
        raise ValueError(f"Hook directory changed during setup: {directory}")
    info = inspect(hook)
    saved = inspect(backup)
    if info is not None and stat.S_ISLNK(info.st_mode):
        try:
            os.stat(hook)
        except FileNotFoundError:
            pass
        except OSError as error:
            if error.errno == errno.ELOOP:
                raise ValueError(f"Refusing cyclic original hook symlink: {hook}") from error
            raise
    content = None
    legacy_hook = False
    if info is not None and os.path.isfile(hook):
        with open(hook, "rb") as stream:
            content = stream.read()
    managed = info is not None and not stat.S_ISLNK(info.st_mode) and content in (wrapper(True), wrapper(False))
    if managed:
        original = content == wrapper(True)
        if original != (saved is not None):
            raise ValueError(f"Original {name} hook backup is missing or unexpected: {backup}. Preserve both paths and reconcile before retrying.")
    else:
        if saved is not None:
            raise ValueError(f"Hook backup already exists: {backup}. Preserve both hooks; refusing to overwrite either.")
        original = info is not None
        markers = (begin, end, b"# --- BEGIN CTX-KIT POST-COMMIT HOOK ---", b"# --- END CTX-KIT POST-COMMIT HOOK ---")
        if content is not None and any(marker in content for marker in markers):
            if (name != "pre-commit" or stat.S_ISLNK(info.st_mode) or not content.endswith(legacy)
                    or content.count(begin) != 1 or content.count(end) != 1):
                raise ValueError(f"Modified or unrecognized ctx hook: {hook}. Preserve it and reconcile before retrying.")
            content = content[:-len(legacy)]
            legacy_hook = True

    if action == "status":
        if not (managed or legacy_hook):
            print(f"  {name} hook: Not installed")
        elif not os.access(hook, os.X_OK):
            print(f"  {name} hook: Needs attention (not executable: {hook})")
        elif legacy_hook:
            print(f"  {name} hook: Legacy wrapper ({hook})")
        else:
            print(f"  {name} hook: Installed ({hook})")
    elif action in ("check-install", "check-uninstall"):
        pass
    elif action == "install":
        if managed:
            if os.access(hook, os.X_OK):
                print(f"  {name.capitalize()} hook already installed at {hook}")
            else:
                replace_text(hook, content, stat.S_IMODE(info.st_mode) | stat.S_IXUSR)
                print(f"  Restored executable permission on {hook}")
        else:
            os.makedirs(os.path.dirname(hook), exist_ok=True)
            if original:
                if stat.S_ISLNK(info.st_mode):
                    os.symlink(os.readlink(hook), backup)
                elif content is not None:
                    # Exclusive creation protects an unrelated or concurrent backup.
                    with open(backup, "xb") as stream:
                        stream.write(content)
                        os.chmod(backup, stat.S_IMODE(info.st_mode))
                        stream.flush()
                        os.fsync(stream.fileno())
            replace_text(hook, wrapper(original), 0o755)
            print(f"  Installed {name} wrapper at {hook}")
    elif action == "uninstall":
        if managed:
            if original:
                os.replace(backup, hook)
                print(f"  Restored original {name} hook")
            else:
                os.unlink(hook)
                print(f"  Removed ctx-kit {name} hook")
        elif legacy_hook:
            replace_text(hook, content, stat.S_IMODE(info.st_mode))
            print("  Removed legacy ctx-kit hook block")
        else:
            print(f"  ctx-kit hook is not installed at {hook}")
    else:
        raise ValueError(f"Unknown hook action: {action}")
except (OSError, ValueError) as error:
    if action == "status":
        print(f"  {name} hook: Needs attention ({error})")
        sys.exit(0)
    print(f"Error: {error}", file=sys.stderr)
    sys.exit(1)
PYEOF
}

cmd_hook() {
  case "${1:-status}" in
    install)   _hook_install ;;
    uninstall) _hook_uninstall ;;
    status)    _hook_status ;;
    *)
      echo "Usage: bash ctx.sh hook [install|uninstall|status]" >&2
      return 1
      ;;
  esac
}

_hook_install() {
  require_config
  resolve_context_dir

  local hook_dir
  hook_dir=$(_resolve_hook_dir install) || return $?

  # Refuse ambiguous hook/backup state before changing project configuration.
  _manage_git_hook check-install pre-commit "$hook_dir"
  _manage_git_hook check-install post-commit "$hook_dir"

  local rel_context_dir="${CONTEXT_DIR#$CONTEXT_ROOT/}"
  local ignore_pattern
  ignore_pattern=$(ctx_python - "$(py_path "$CONFIG")" "$rel_context_dir" <<'PY'
import json
import os
import sys

# Bash command substitution strips trailing LF; validate the original JSON path.
with open(sys.argv[1], encoding="utf-8") as stream:
    source = json.load(stream).get("source", "sample-context/AGENT_RULES.md")
raw_context = os.path.dirname(source) or "sample-context"
if "\n" in raw_context or "\r" in raw_context:
    print("Error: context paths with line breaks cannot be added to .gitignore.", file=sys.stderr)
    sys.exit(1)
path = os.path.normpath(sys.argv[2]).replace(os.sep, "/")
sys.stdout.reconfigure(newline="\n")
escaped = "".join("\\" + char if char in "\\*?[]!# " else char for char in path)
print("/" + escaped + "/")
PY
  ) || return $?
  echo -e "${BOLD}[ctx hook install] Configuring Git integration for '${rel_context_dir}'${NC}"

  # 1) Check if already ignored (in .gitignore or .git/info/exclude)
  if git -C "$CONTEXT_ROOT" check-ignore -q -- "$rel_context_dir/"; then
    echo -e "  ${GREEN}✓${NC} ${rel_context_dir}/ is already ignored by Git (.gitignore or .git/info/exclude)"
  else
    local ignore_status=$?
    if [ "$ignore_status" -ne 1 ]; then
      echo "Error: git check-ignore failed; leaving Git integration unchanged." >&2
      return "$ignore_status"
    fi
    if [ "$CONTEXT_STATE" = shared ]; then
      echo "Error: the shared context is not ignored in the main checkout; run hook install there first." >&2
      return 1
    fi
    local gitignore="$PROJECT_ROOT/.gitignore"
    printf '\n%s\n%s\n' '# Local private AI context (ctx-kit, never pushed)' "$ignore_pattern" >> "$gitignore" || return $?
    if ! git -C "$PROJECT_ROOT" check-ignore -q -- "$rel_context_dir/"; then
      echo "Error: context directory is still not ignored; stopping Git integration setup." >&2
      return 1
    fi
    echo -e "  ${GREEN}✓${NC} Added ${rel_context_dir}/ to .gitignore"
  fi

  # 2) Initialize independent Git in context directory
  mkdir -p "$CONTEXT_DIR"
  if [ ! -d "$CONTEXT_DIR/.git" ]; then
    ctx_git init --quiet
    context_git_commit "chore: initialize local context repository" 2>/dev/null || true
    echo -e "  ${GREEN}✓${NC} Initialized independent Git repository in ${rel_context_dir}/"
  else
    echo -e "  ${YELLOW}~${NC} ${rel_context_dir}/ is already an initialized Git repo"
  fi

  # Install both wrappers before enabling integration in the configuration.
  _manage_git_hook install post-commit "$hook_dir"
  _manage_git_hook install pre-commit "$hook_dir"

  # 3) Ensure git_sync is enabled in ctx.config.json
  config_python << 'PYEOF'
import json
import os
cfg_file = os.environ["CTX_CONFIG"]
with open(cfg_file, encoding="utf-8") as f:
    data = json.load(f)
if "git_sync" not in data or not isinstance(data["git_sync"], dict):
    data["git_sync"] = {}
data["git_sync"]["enabled"] = True
if "auto_log" not in data["git_sync"]:
    data["git_sync"]["auto_log"] = True
write_config(data)
PYEOF
  echo -e "  ${GREEN}✓${NC} Enabled git_sync in ctx.config.json"

  echo -e "\n${GREEN}🎉 Git sync hook setup complete!${NC}"
  echo "  - Changes in ${rel_context_dir}/ will be auto-committed locally on 'git commit'"
  echo "  - auto_log records successful commits in timeline.jsonl from post-commit when enabled"
  echo "  - (To disable auto-log, set \"auto_log\": false under \"git_sync\" in ctx.config.json)"
}

_hook_uninstall() {
  require_config
  resolve_context_dir
  local hook_dir result=0
  hook_dir=$(_resolve_hook_dir uninstall) || result=$?
  case "$result" in
    0)
      _manage_git_hook check-uninstall pre-commit "$hook_dir"
      _manage_git_hook check-uninstall post-commit "$hook_dir"
      _manage_git_hook uninstall post-commit "$hook_dir"
      _manage_git_hook uninstall pre-commit "$hook_dir"
      ;;
    3) ;;  # Keep shared wrappers and disable only this checkout's config.
    *) return "$result" ;;
  esac

  config_python << 'PYEOF'
import json
import os
cfg_file = os.environ["CTX_CONFIG"]
with open(cfg_file, encoding="utf-8") as f:
    data = json.load(f)
if "git_sync" in data and isinstance(data["git_sync"], dict):
    data["git_sync"]["enabled"] = False
write_config(data)
PYEOF
  echo -e "  ${GREEN}✓${NC} Disabled git_sync in ctx.config.json"
}

_hook_status() {
  require_config
  resolve_context_dir
  local rel_context_dir="${CONTEXT_DIR#$CONTEXT_ROOT/}"
  local hook_dir
  hook_dir=$(_resolve_hook_dir status) || hook_dir=""

  echo -e "${BOLD}[ctx hook status]${NC}"
  echo "  Project root:    $PROJECT_ROOT"
  if [ "$CONTEXT_STATE" = shared ]; then
    echo "  Context dir:     $CONTEXT_DIR (shared with the main checkout)"
  else
    echo "  Context dir:     $rel_context_dir"
  fi
  echo "  Git hooks dir:   ${hook_dir:-Unavailable}"

  local cfg_status
  cfg_status=$(ctx_python -c '
import json, sys
sys.stdout.reconfigure(newline="\n")
with open(sys.argv[1], encoding="utf-8") as f: d=json.load(f)
gs = d.get("git_sync", {})
print("{}|{}".format(gs.get("enabled", False), gs.get("auto_log", False)))' "$(py_path "$CONFIG")")
  local cfg_enabled="${cfg_status%|*}"
  local cfg_autolog="${cfg_status#*|}"

  if [ "$cfg_enabled" = "True" ]; then
    echo -e "  git_sync:        ${GREEN}Enabled${NC} (auto_log: $cfg_autolog)"
  else
    echo -e "  git_sync:        ${YELLOW}Disabled${NC} (auto_log: $cfg_autolog)"
  fi

  if [ -n "$hook_dir" ]; then
    _manage_git_hook status pre-commit "$hook_dir"
    _manage_git_hook status post-commit "$hook_dir"
  fi

  if git -C "$CONTEXT_ROOT" check-ignore -q -- "$rel_context_dir/" 2>/dev/null; then
    echo -e "  Git exclusion:   ${GREEN}Ignored${NC} (${rel_context_dir}/)"
  else
    echo -e "  Git exclusion:   ${RED}Not ignored!${NC} (Warning: context may be tracked by main repo)"
  fi

  if [ -d "$CONTEXT_DIR/.git" ]; then
    local ctx_commits
    ctx_commits=$(ctx_git rev-list --count HEAD 2>/dev/null || echo "0")
    echo -e "  Local Git repo:  ${GREEN}Active${NC} (${ctx_commits} local commit(s))"
  else
    echo -e "  Local Git repo:  ${RED}Not initialized${NC}"
  fi
}

_hook_run_pre_commit() {
  [ "${CTX_CONTEXT_SNAPSHOT:-}" != "1" ] || return 0
  local hook_dir post_hook
  if ! hook_dir=$(_resolve_hook_dir read); then
    echo "[ctx] Warning: could not resolve the effective hooks directory." >&2
    return 0
  fi
  post_hook="$hook_dir/post-commit"
  if [ ! -f "$post_hook" ] || [ ! -x "$post_hook" ] ||
     ! grep -q '# --- BEGIN CTX-KIT POST-COMMIT HOOK ---' "$post_hook"; then
    echo "[ctx] Warning: post-commit is missing. Run bash ${SCRIPT_PATH#$PROJECT_ROOT/} hook install, then bash ${SCRIPT_PATH#$PROJECT_ROOT/} backfill." >&2
  fi
  return 0
}

_hook_run_post_commit() {
  if [ "${CTX_CONTEXT_SNAPSHOT:-}" = "1" ]; then
    return 0
  fi
  require_config
  resolve_context_dir
  require_python

  local cfg_status
  cfg_status=$(config_python <<'PYEOF'
sys.stdout.reconfigure(newline="\n")
with open(os.environ["CTX_CONFIG"], encoding="utf-8") as stream:
    config = json.load(stream)
git_sync = config.get("git_sync", {})
if not isinstance(git_sync, dict):
    raise ValueError("Configuration git_sync must be an object")
print("{}|{}".format(git_sync.get("enabled", False), git_sync.get("auto_log", False)))
PYEOF
  )
  local cfg_enabled="${cfg_status%|*}"
  local cfg_autolog="${cfg_status#*|}"
  if [ "$cfg_enabled" != "True" ]; then
    return 0
  fi

  require_durable_context || return $?
  if [ "$cfg_autolog" = "True" ]; then
    CTX_ROOT="$(py_path "$PROJECT_ROOT")" CTX_COMMITTED_ID="${1:-}" GIT_OPTIONAL_LOCKS=0 context_python << 'PYEOF'
root = os.environ["CTX_ROOT"]
reference = os.environ["CTX_COMMITTED_ID"]
if len(reference) not in (40, 64) or any(char not in "0123456789abcdefABCDEF" for char in reference):
    raise ValueError("The post-commit hook requires a captured full hexadecimal commit ID")
full_commit = reference.lower()
if git_output(root, ["cat-file", "-t", full_commit]).strip() != "commit":
    raise ValueError("The captured post-commit object is not a commit")
log_file = os.path.join(os.environ["CTX_STORAGE_DIR"], "work-log", "timeline.jsonl")
existing = existing_commit_refs(root, read_jsonl(log_file), candidate=full_commit)
entries = git_commit_entries(root, limit=1, commit=full_commit)
if len(entries) != 1 or entries[0]["fullCommit"] != full_commit:
    raise ValueError("Git did not return the captured post-commit object")
entry = entries[0]
if full_commit not in existing and entry["commit"] not in existing:
    entry["branch"] = git_output(root, ["branch", "--show-current"]).strip()
    status_args = ["status", "--porcelain=v1", "-z", "--untracked-files=all", "--", "."]
    lock_path = os.path.relpath(os.path.join(os.environ["CTX_STORAGE_DIR"], "work-log", ".ctx.lock"), root)
    if lock_path != ".." and not lock_path.startswith(".." + os.sep):
        status_args.append(":(exclude,literal)" + lock_path.replace(os.sep, "/"))
    entry["dirty"] = bool(git_output(root, status_args))
    append_jsonl(log_file, entry)
    print(f"[ctx] Recorded committed work-log: {entry['commit']}")
PYEOF
  fi

  if [ -d "$CONTEXT_DIR/.git" ]; then
    local timestamp
    timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    context_git_commit "Auto-sync local context ($timestamp)" \
      "[ctx] Auto-committed local context to local Git."
  fi
}

# ── view ───────────────────────────────────────────────
resolve_view_context() {
  require_config
  require_python
  local selected
  selected=$(ctx_python - "$(py_path "$CONFIG")" "$(py_path "$PROJECT_ROOT")" <<'PYEOF'
import json
import os
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as stream:
        config = json.load(stream)
    if not isinstance(config, dict):
        raise ValueError("ctx.config.json must contain an object")
    source = config.get("source", "sample-context/AGENT_RULES.md")
    if not isinstance(source, str) or not source or "\0" in source:
        raise ValueError("Configuration source must be a non-empty path")
    sys.stdout.reconfigure(newline="\n")
    print(os.path.abspath(os.path.join(sys.argv[2], os.path.dirname(source) or "sample-context")))
except (OSError, ValueError, RecursionError) as error:
    print("Error: {}".format(error), file=sys.stderr)
    sys.exit(1)
PYEOF
  ) || return $?
  locate_context "$selected"
}

cmd_view() {
  local view_output="" view_open="0"
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --help|-h)
        echo "Usage: bash ${SCRIPT_PATH#$PROJECT_ROOT/} view [--output PATH.html] [--open]"
        echo "Generate one offline HTML snapshot from context documents and work logs."
        echo "  --output PATH  Project-relative or in-project absolute .html path"
        echo "                 Default: <context>/generated/view.html"
        echo "  --open         Open the generated snapshot in the default browser"
        echo "Regenerate to refresh. The HTML contains full logs; review before sharing."
        return 0
        ;;
      --output)
        if [ "$#" -lt 2 ] || [ -z "$2" ] || [[ "$2" == --* ]]; then
          echo "Error: --output requires a non-empty .html path." >&2
          return 1
        fi
        view_output="$2"
        shift 2
        ;;
      --open) view_open="1"; shift ;;
      *) echo "Error: unknown view argument: $1" >&2; return 1 ;;
    esac
  done
  resolve_view_context
  CTX_VIEW_PROJECT="$(py_path "$PROJECT_ROOT")" CTX_VIEW_CONFIG="$(py_path "$CONFIG")" \
    CTX_VIEW_SCRIPT="$(py_path "$SCRIPT_PATH")" CTX_VIEW_OUTPUT="$view_output" \
    CTX_VIEW_OPEN="$view_open" CTX_READER_ACTION=view CTX_READER_QUERY="" CTX_READER_HAS_QUERY=0 \
    CTX_READER_SCOPE=all CTX_READER_LIMIT=20 CTX_READER_MAX_CHARS=12000 \
    CTX_READER_JSON=0 context_reader_python
}

cmd_context_read() {
  local action="$1"
  shift
  if [ "$#" -eq 1 ] && { [ "$1" = --help ] || [ "$1" = -h ]; }; then
    if [ "$action" = search ]; then
      echo "Usage: bash ctx.sh search --query TEXT [--scope all|documents|logs] [--limit 1..50] [--json]"
      echo "Search document bodies/paths and work-log title/summary/files using keyword AND."
    elif [ "$action" = doctor ]; then
      echo "Usage: bash ctx.sh doctor [--json]"
      echo "Read-only handoff section diagnostics: missing, ambiguous or duplicate sections."
      echo "Warns when commits were added after plan record; status covers sections only."
      echo "Not an installation audit, test result or permission to act."
    else
      echo "Usage: bash ctx.sh handoff [--query TEXT] [--limit 0..50] [--max-chars 1000..100000] [--json]"
      echo "Quote explicit MASTER_PLAN sections and selected records with snapshot-local sources."
      echo "Use --limit 0 without --query to read the plan without reading logs."
      echo "Default budget: 12000 Unicode code points, including final LF. No authority is granted."
    fi
    return 0
  fi
  local query="" scope=all limit=20 max_chars=12000 json_output=0 has_query=0
  [ "$action" != handoff ] || limit=5
  local seen=" " name value
  while [ "$#" -gt 0 ]; do
    name="${1%%=*}"
    case "$name" in
      --json)
        [ "$1" = --json ] || { echo "Error: --json takes no value." >&2; return 1; }
        value=1; shift ;;
      --query|--scope|--limit|--max-chars)
        if [ "$action" = doctor ] ||
           { [ "$name" = --scope ] && [ "$action" != search ]; } ||
           { [ "$name" = --max-chars ] && [ "$action" != handoff ]; }; then
          echo "Error: option is not supported by this command." >&2; return 1
        fi
        if [[ "$1" == *=* ]]; then
          value="${1#*=}"; shift
        else
          if [ "$#" -lt 2 ] || [[ "$2" == --* ]]; then
            echo "Error: option requires a value (use --query=--flag for literal flags)." >&2; return 1
          fi
          value="$2"; shift 2
        fi ;;
      *) echo "Error: unknown argument; use the command's --help alone." >&2; return 1 ;;
    esac
    if [[ "$seen" == *" $name "* ]]; then
      echo "Error: duplicate option." >&2; return 1
    fi
    seen="$seen$name "
    case "$name" in
      --query) query="$value"; has_query=1 ;;
      --scope) scope="$value" ;;
      --limit) limit="$value" ;;
      --max-chars) max_chars="$value" ;;
      --json) json_output=1 ;;
    esac
  done
  resolve_view_context >&2
  CTX_VIEW_PROJECT="$(py_path "$PROJECT_ROOT")" CTX_VIEW_CONFIG="$(py_path "$CONFIG")" \
    CTX_VIEW_SCRIPT="$(py_path "$SCRIPT_PATH")" CTX_VIEW_OUTPUT="" CTX_VIEW_OPEN=0 \
    CTX_READER_ACTION="$action" CTX_READER_QUERY="$query" CTX_READER_HAS_QUERY="$has_query" \
    CTX_READER_SCOPE="$scope" CTX_READER_LIMIT="$limit" CTX_READER_MAX_CHARS="$max_chars" \
    CTX_READER_JSON="$json_output" context_reader_python
}

cmd_plan() {
  if [ "$#" -eq 1 ] && { [ "$1" = --help ] || [ "$1" = -h ]; }; then
    echo "Usage: bash ctx.sh plan record"
    echo "Save the current MASTER_PLAN.md fingerprint and Git HEAD to plan-record.json."
    return 0
  fi
  if [ "$#" -ne 1 ] || [ "$1" != record ]; then
    echo "Usage: bash ctx.sh plan record" >&2
    return 1
  fi
  resolve_view_context
  CTX_VIEW_PROJECT="$(py_path "$PROJECT_ROOT")" CTX_VIEW_CONFIG="$(py_path "$CONFIG")" \
    CTX_READER_ACTION=record-plan context_reader_python --manual-lock
}

context_reader_python() {
  context_python "${1:---read-only}" <<'PYEOF'
# CTX_VIEW_IMPLEMENTATION_START
# Viewer sources are read under the existing writer lock without recovery.
from contextlib import nullcontext
import datetime
import math
import re


VIEW_INPUT_BYTES = 20 * 1024 * 1024
VIEW_ENTRY_LIMIT = 20000
PLAN_DOCUMENT = ("plan", "MASTER_PLAN.md")
PLAN_RECORD_PATH = "plan-record.json"
GIT_OBJECT_ID = re.compile(r"(?:[0-9a-f]{40}|[0-9a-f]{64})")
VIEW_DOCUMENTS = (
    PLAN_DOCUMENT, ("decisions", "decisions.md"),
    ("backlog", "backlog.md"), ("digest", "work-log/timeline-digest.md"),
    ("completed", "archive/completed-tasks.md"),
    ("deprecated", "archive/decisions-deprecated.md"),
)


def _view_now():
    return datetime.datetime.now(datetime.timezone.utc).isoformat()


def _view_warning(code, message, source=None):
    return {"code": code, "message": message, "source": source}


def _view_inside(root, path):
    try:
        return os.path.commonpath([root, os.path.realpath(path)]) == root
    except ValueError:
        return False


def _view_context_root(project):
    # The main checkout when a linked worktree shares its context, else the project.
    return os.path.realpath(os.environ.get("CTX_CONTEXT_ROOT") or project)


def _view_check_input_path(context, relative):
    path = context
    parts = relative.split("/")
    for index, part in enumerate(parts):
        path = os.path.join(path, part)
        if not _view_inside(context, path):
            raise ValueError("Viewer input is outside context: " + relative)
        try:
            info = os.lstat(path)
        except FileNotFoundError:
            return
        if stat.S_ISLNK(info.st_mode):
            raise ValueError("Viewer refuses symbolic-link input: " + relative)
        if index < len(parts) - 1 and not stat.S_ISDIR(info.st_mode):
            raise ValueError("Viewer input parent is not a directory: " + relative)
        if index == len(parts) - 1 and not stat.S_ISREG(info.st_mode):
            raise ValueError("Viewer input is not a regular file: " + relative)


def _view_read_regular(path, label, limit):
    try:
        initial = os.lstat(path)
    except FileNotFoundError:
        return None
    if not stat.S_ISREG(initial.st_mode):
        raise ValueError("Viewer input is not a regular file: " + label)
    if initial.st_size > limit:
        raise ValueError("Viewer input exceeds 20 MiB limit: " + label)
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    descriptor = os.open(path, flags)
    with os.fdopen(descriptor, "rb") as stream:
        opened = os.fstat(stream.fileno())
        if (not stat.S_ISREG(opened.st_mode)
                or (initial.st_dev, initial.st_ino) != (opened.st_dev, opened.st_ino)):
            raise ValueError("Viewer input changed while opening: " + label)
        data = stream.read(limit + 1)
        finished = os.fstat(stream.fileno())
    if len(data) > limit:
        raise ValueError("Viewer input exceeds 20 MiB limit: " + label)
    fingerprint = (finished.st_dev, finished.st_ino, finished.st_size,
                   finished.st_mtime_ns, finished.st_ctime_ns,
                   hashlib.sha256(data).digest())
    # A subsequent complete read also checks replacement and same-size edits.
    return data, fingerprint


def _view_source_paths(context):
    for name in ("work-log", "archive"):
        path = os.path.join(context, name)
        if os.path.lexists(path):
            info = os.lstat(path)
            if not stat.S_ISDIR(info.st_mode):
                raise ValueError("Viewer input directory is not a real directory: " + name)
    paths = [relative for _, relative in VIEW_DOCUMENTS]
    paths.append("work-log/timeline.jsonl")
    archive = os.path.join(context, "archive")
    if os.path.isdir(archive):
        paths.extend("archive/" + name for name in sorted(os.listdir(archive))
                     if name.startswith("timeline-") and name.endswith(".jsonl"))
    return paths


def _view_read_sources(context, config_path, plan_only):
    paths = [PLAN_DOCUMENT[1]] if plan_only else _view_source_paths(context)
    result = {}
    total = 0
    config = _view_read_regular(config_path, "ctx.config.json", VIEW_INPUT_BYTES)
    if config is None:
        raise ValueError("ctx.config.json is missing; run bash ctx.sh init")
    total += len(config[0])
    for relative in paths:
        _view_check_input_path(context, relative)
        read = _view_read_regular(os.path.join(context, *relative.split("/")), relative,
                                  max(0, VIEW_INPUT_BYTES - total))
        result[relative] = read
        if read is not None:
            total += len(read[0])
    return paths, config, result


def _view_decode(data, label):
    try:
        return data.decode("utf-8")
    except UnicodeDecodeError as error:
        number = data[:error.start].count(b"\n") + 1
        raise ValueError("{}: invalid UTF-8 at line {}".format(label, number)) from error


def _view_json_constant(value):
    raise ValueError("Non-standard JSON constant: " + value)


def _view_json_float(value):
    number = float(value)
    if not math.isfinite(number):
        raise ValueError("Out-of-range JSON number: " + value)
    return number


def _view_commit_ref(record):
    commit = record.get("commit")
    if isinstance(commit, str) and commit:
        return commit
    if commit is not None and not isinstance(commit, str):
        return None
    full_commit = record.get("fullCommit")
    return full_commit if isinstance(full_commit, str) and full_commit else None


def collect_snapshot(project_root, context_dir, config_path, output_path=None,
                     plan_only=False, include_plan_record=False):
    project = os.path.realpath(os.fspath(project_root))
    context = os.path.realpath(os.fspath(context_dir))
    config_path = os.path.abspath(os.fspath(config_path))
    context_root = _view_context_root(project)
    if not _view_inside(context_root, context):
        raise ValueError("Viewer context must be inside the project")
    if not os.path.isdir(context):
        raise ValueError("Context directory is missing; run bash ctx.sh init")
    started = _view_now()
    # Full snapshots still coordinate with the writer and validate all input paths.
    if not plan_only:
        _view_source_paths(context)
        _view_check_input_path(context, "work-log/.ctx.lock")
    journal = os.path.join(context, "work-log", ".ctx-archive-transaction.json")

    def check_archive_transaction():
        try:
            os.lstat(journal)
        except (FileNotFoundError, NotADirectoryError):
            return
        raise ValueError("Incomplete archive transaction: work-log/.ctx-archive-transaction.json. "
                         "Context reader will not recover it; follow the archive recovery guide before retrying.")

    for attempt in range(2):
        lock = nullcontext() if plan_only else context_lock()
        with lock:
            # Archive can atomically replace MASTER_PLAN.md during a multi-file transaction.
            check_archive_transaction()
            first = _view_read_sources(context, config_path, plan_only)
            second = _view_read_sources(context, config_path, plan_only)
            if plan_only:
                check_archive_transaction()
            if first != second:
                if attempt == 0:
                    continue
                raise ValueError("Viewer sources changed during collection; retry after editing stops")
            paths, config_data, source_data = first
            config_text = _view_decode(config_data[0], "ctx.config.json")
            try:
                config = json.loads(config_text, parse_constant=_view_json_constant, parse_float=_view_json_float)
            except (ValueError, RecursionError) as error:
                raise ValueError("Invalid viewer configuration: " + str(error)) from error
            if not isinstance(config, dict):
                raise ValueError("Viewer configuration must be a JSON object")
            source = config.get("source", "sample-context/AGENT_RULES.md")
            if not isinstance(source, str) or not source:
                raise ValueError("Viewer configuration source must be a nonempty string")
            selected = os.path.dirname(source) or "sample-context"
            configured_context = os.path.realpath(os.path.join(context_root, selected))
            if configured_context != context:
                raise ValueError("Viewer configuration changed context; retry the command")
            break
    documents = []
    for key, relative in ((PLAN_DOCUMENT,) if plan_only else VIEW_DOCUMENTS):
        content = source_data[relative]
        documents.append({"key": key, "path": relative, "sourceKind": "document",
                          "status": "present" if content is not None else "missing",
                          "text": _view_decode(content[0], relative) if content is not None else ""})
    entries = []
    for relative in paths:
        if not relative.endswith(".jsonl") or source_data[relative] is None:
            continue
        text = _view_decode(source_data[relative][0], relative)
        for number, line in enumerate(text.split("\n"), 1):
            if not line.strip():
                continue
            try:
                record = json.loads(line, parse_constant=_view_json_constant, parse_float=_view_json_float)
            except (ValueError, RecursionError) as error:
                raise ValueError("{}: invalid JSON at line {}: {}".format(relative, number, error)) from error
            if not isinstance(record, dict):
                raise ValueError("{}: expected a JSON object at line {}".format(relative, number))
            entries.append({"key": "{}:{}".format(relative, number), "sourceKind": "work_log",
                            "sourcePath": relative, "sourceLine": number, "record": record,
                            "recordText": line})
            if len(entries) > VIEW_ENTRY_LIMIT:
                raise ValueError("Viewer exceeds 20000 work-log entries; no records were omitted")
    refs = sorted({ref for ref in (_view_commit_ref(entry["record"]) for entry in entries)
                   if ref is not None and ref not in ("pending", "uncommitted")})
    protected = [config_path] + [os.path.join(context, *path.split("/")) for path in paths]
    protected.append(os.path.join(context, PLAN_RECORD_PATH))
    script = os.environ.get("CTX_VIEW_SCRIPT", os.path.join(project, "ctx.sh"))
    protected.extend([script, os.path.join(context, "work-log", ".ctx.lock"), journal])
    manifest = build_source_manifest(config_data[0], {
        path: None if content is None else content[0] for path, content in source_data.items()})
    excluded = [os.path.join(context, "work-log", ".ctx.lock")]
    if output_path is not None:
        excluded.extend([os.path.abspath(os.fspath(output_path)), os.path.realpath(os.fspath(output_path))])
    return {"sourceManifest": manifest, "snapshotId": snapshot_id(manifest),
            "sourceScope": "plan" if plan_only else "all",
            "planRecord": read_plan_record(context) if include_plan_record else {"status": "missing"},
            "sourceLookup": {row["path"]: row for row in manifest if row["root"] == "context"},
            "project": {"name": os.path.basename(project),
                        "contextPath": os.path.relpath(context, context_root).replace(os.sep, "/")},
            "documents": documents, "entries": entries, "warnings": [],
            "collectionStartedAt": started, "collectionFinishedAt": _view_now(),
            "protectedInputs": protected,
            "excludedPaths": excluded,
            "commitRefs": refs}


def _view_git_changes(raw):
    if raw and not raw.endswith(b"\0"):
        raise ValueError("Incomplete NUL-delimited Git status")
    fields = raw.split(b"\0")
    changes = []
    index = 0
    while index < len(fields) - 1:
        item = fields[index]
        index += 1
        if len(item) < 4 or item[2:3] != b" ":
            raise ValueError("Malformed Git status record")
        status_text = item[:2].decode("ascii")
        path = item[3:].decode("utf-8")
        previous = None
        if "R" in status_text or "C" in status_text:
            if index >= len(fields) - 1:
                raise ValueError("Incomplete Git rename/copy status")
            previous = fields[index].decode("utf-8")
            index += 1
        changes.append({"path": path, "status": status_text, "previousPath": previous})
    return changes


def _view_git_query(root):
    env = os.environ.copy()
    for name in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR",
                 "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
                 "GIT_PREFIX", "GIT_SHALLOW_FILE", "GIT_GRAFT_FILE",
                 "GIT_QUARANTINE_PATH", "GIT_IMPLICIT_WORK_TREE"):
        env.pop(name, None)
    env.update(LC_ALL="C", GIT_OPTIONAL_LOCKS="0", GIT_TERMINAL_PROMPT="0")
    command = ["git", "-c", "core.fsmonitor=false", "-C", root]

    def query(args, input_data=None, allowed=()):
        completed = subprocess.run(command + args, env=env, input=input_data,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=5)
        if completed.returncode and completed.returncode not in allowed:
            message = completed.stderr.decode("utf-8", errors="replace").strip()
            raise ValueError("Git {} failed: {}".format(args[0], message or completed.returncode))
        return completed

    return query


def _view_git_head(query, revision="HEAD"):
    current = query(["rev-parse", "--verify", "--quiet", revision], allowed=(1,))
    if current.returncode == 1 and not current.stderr:
        return None
    if current.returncode:
        raise ValueError("Git HEAD query failed: " + current.stderr.decode("utf-8", errors="replace"))
    return current.stdout.decode("ascii").strip()


def record_plan(project_root, context_dir, config_path):
    root = os.path.realpath(project_root)
    context = os.path.realpath(context_dir)
    if not _view_inside(_view_context_root(root), context) or not os.path.isdir(context):
        raise ValueError("Plan record requires an initialized context directory inside the project.")
    query = _view_git_query(root)
    git_root = os.path.realpath(os.fsdecode(query(["rev-parse", "--show-toplevel"]).stdout).rstrip("\r\n"))
    if not os.path.samefile(git_root, root):
        raise ValueError("Plan record requires ctx.sh to be installed at the Git checkout root or in its scripts directory.")

    _view_check_input_path(context, "work-log/.ctx.lock")
    with context_lock():
        head = _view_git_head(query, "HEAD^{commit}")
        if not head or not GIT_OBJECT_ID.fullmatch(head):
            raise ValueError("Plan record requires an existing Git HEAD commit.")
        snapshot = collect_snapshot(root, context, config_path, plan_only=True)
        plan_sha = snapshot["sourceLookup"][PLAN_DOCUMENT[1]]["sha256"]
        if plan_sha is None:
            raise ValueError("MASTER_PLAN.md is missing; write a plan before recording its HEAD.")
        if _view_git_head(query, "HEAD^{commit}") != head:
            raise ValueError("Git HEAD changed while recording the plan; retry from a stable checkout.")
        _, latest_config, latest_sources = _view_read_sources(context, config_path, plan_only=True)
        latest = build_source_manifest(latest_config[0], {
            name: data[0] if data is not None else None for name, data in latest_sources.items()})
        if latest != snapshot["sourceManifest"]:
            raise ValueError("Plan or configuration changed while recording; retry after saving your edits.")

        _view_check_input_path(context, PLAN_RECORD_PATH)
        record = {"version": 1, "recordedAt": _view_now(), "head": head, "planSha256": plan_sha}
        atomic_write_text(os.path.join(context, PLAN_RECORD_PATH),
                          json.dumps(record, indent=2) + "\n")
    print("Recorded plan at Git HEAD {} in {}".format(head, PLAN_RECORD_PATH))


def collect_git_snapshot(project_root, excluded_paths, commit_refs):
    root = os.path.realpath(os.fspath(project_root))
    result = {"status": "unavailable", "observedAt": _view_now(), "branch": None,
              "head": None, "changes": [], "commitObjects": {}, "warnings": []}
    query = _view_git_query(root)
    try:
        probe = query(["rev-parse", "--is-inside-work-tree"], allowed=(128,))
        if probe.returncode:
            directory = root
            marker = False
            while True:
                marker = marker or os.path.lexists(os.path.join(directory, ".git"))
                parent = os.path.dirname(directory)
                if parent == directory:
                    break
                directory = parent
            if not marker and probe.stderr.startswith(b"fatal: not a git repository"):
                result["status"] = "not_repository"
                return result
            raise ValueError("Git repository probe failed: " + probe.stderr.decode("utf-8", errors="replace").strip())
        if probe.stdout.strip() != b"true":
            result["status"] = "not_repository"
            return result
        status_args = ["status", "--porcelain=v1", "-z", "--untracked-files=all", "--", "."]
        for path in excluded_paths:
            if _view_inside(root, os.fspath(path)):
                relative = os.path.relpath(os.fspath(path), root).replace(os.sep, "/")
                status_args.append(":(exclude,literal)" + relative)

        for attempt in range(2):
            before_head = _view_git_head(query)
            before_status = query(status_args).stdout
            branch_result = query(["symbolic-ref", "--quiet", "--short", "HEAD"], allowed=(1,))
            if branch_result.returncode and branch_result.stderr:
                raise ValueError("Git branch query failed: " + branch_result.stderr.decode("utf-8", errors="replace"))
            branch = branch_result.stdout.decode("utf-8").rstrip("\n") if not branch_result.returncode else None
            after_head = _view_git_head(query)
            after_status = query(status_args).stdout
            if before_head == after_head and before_status == after_status:
                result.update(status="available", head=before_head, branch=branch,
                              changes=_view_git_changes(before_status))
                break
            if attempt == 1:
                raise ValueError("Git changed during observation; snapshot is unavailable")
        if result["head"] is None:
            result["warnings"].append(_view_warning("git_unborn", "Git HEAD is not recorded yet"))
        if result["branch"] is None:
            result["warnings"].append(_view_warning("git_detached", "Git HEAD is detached"))
        valid_refs = []
        for ref in sorted(set(commit_refs)):
            result["commitObjects"][ref] = {"status": "unavailable", "objectId": None}
            if re.fullmatch(r"[0-9A-Fa-f]{4,64}", ref):
                valid_refs.append(ref)
        if valid_refs:
            try:
                batch = query(["cat-file", "--batch-check=%(objectname) %(objecttype)"],
                              ("\n".join(valid_refs) + "\n").encode("ascii"))
                lines = batch.stdout.decode("ascii").splitlines()
                if len(lines) != len(valid_refs):
                    raise ValueError("Incomplete Git commit object batch")
                for ref, line in zip(valid_refs, lines):
                    fields = line.split()
                    if len(fields) == 2 and fields[1] == "commit" and re.fullmatch(r"[0-9a-f]{40,64}", fields[0]):
                        result["commitObjects"][ref] = {"status": "verified", "objectId": fields[0]}
            except (OSError, ValueError, subprocess.TimeoutExpired) as error:
                result["warnings"].append(_view_warning("git_commit_query_failed", "Git commit query unavailable: " + str(error)))
    except (OSError, ValueError, subprocess.TimeoutExpired) as error:
        result.update(status="unavailable", branch=None, head=None, changes=[])
        message = "Git observation timeout (5 seconds)" if isinstance(error, subprocess.TimeoutExpired) else str(error)
        result["warnings"].append(_view_warning("git_unavailable", message))
    result["observedAt"] = _view_now()
    return result


def _view_timestamp(value):
    if not isinstance(value, str):
        return None
    try:
        parsed = datetime.datetime.fromisoformat(value[:-1] + "+00:00" if value.endswith("Z") else value)
        if parsed.tzinfo is None or parsed.utcoffset() is None:
            return None
        return parsed.timestamp()
    except (ValueError, OverflowError, OSError):
        return None


def read_plan_record(context):
    path = os.path.join(context, PLAN_RECORD_PATH)

    def unique_fields(pairs):
        fields = dict(pairs)
        if len(fields) != len(pairs):
            raise ValueError("Duplicate fields in plan record")
        return fields

    try:
        _view_check_input_path(context, PLAN_RECORD_PATH)
        first = _view_read_regular(path, PLAN_RECORD_PATH, 4096)
        if first != _view_read_regular(path, PLAN_RECORD_PATH, 4096):
            raise ValueError("Plan record changed during observation")
        if first is None:
            return {"status": "missing"}
        data, fingerprint = first
        record = json.loads(_view_decode(data, PLAN_RECORD_PATH), object_pairs_hook=unique_fields)
        if not isinstance(record, dict) or type(record.get("version")) is not int or record["version"] != 1:
            raise ValueError("Unsupported plan record")
        head, plan_sha, recorded_at = (record.get(key) for key in ("head", "planSha256", "recordedAt"))
        if (not isinstance(head, str) or not GIT_OBJECT_ID.fullmatch(head)
                or not isinstance(plan_sha, str) or not re.fullmatch(r"[0-9a-f]{64}", plan_sha)
                or _view_timestamp(recorded_at) is None):
            raise ValueError("Invalid plan record")
        return {"status": "recorded", "recordedHead": head, "recordedAt": recorded_at,
                "planSha256": plan_sha, "recordSha256": fingerprint[-1].hex()}
    except (OSError, ValueError, RecursionError):
        return {"status": "invalid"}


def compare_plan_record(snapshot, current_head):
    record = dict(snapshot.get("planRecord", {"status": "missing"}))
    record["headComparison"] = "unavailable"
    if record["status"] == "recorded":
        plan_sha = snapshot["sourceLookup"][PLAN_DOCUMENT[1]]["sha256"]
        record["planStatus"] = ("missing" if plan_sha is None else
                                "match" if plan_sha == record["planSha256"] else "changed")
        if current_head:
            recorded_head = record["recordedHead"]
            record["headComparison"] = ("format_mismatch" if len(recorded_head) != len(current_head) else
                                        "same" if recorded_head == current_head else "different")
    return record


def measure_plan_age(snapshot, query, current_head):
    """Count commits only on each side so diverged checkouts are not called newer."""
    record = snapshot["planRecord"]
    if compare_plan_record(snapshot, current_head)["headComparison"] != "different":
        return
    record.update(commitsAhead=None, commitsBehind=None)
    try:
        counts = query(["rev-list", "--left-right", "--count",
                        record["recordedHead"] + "..." + current_head]).stdout.decode("ascii").split()
        record.update(commitsBehind=int(counts[0]), commitsAhead=int(counts[1]))
    except (OSError, ValueError, IndexError, subprocess.TimeoutExpired):
        pass  # The recorded commit can be missing after a rebase or in a shallow clone.


def plan_age_warning(record):
    if record.get("headComparison") != "different":
        return None
    ahead, behind = record.get("commitsAhead"), record.get("commitsBehind")
    if ahead == 0:
        return "계획이 현재 체크아웃보다 새로운 커밋에서 기록되었습니다. 지금은 이전 커밋을 보고 있습니다."
    if ahead is None:
        message = "계획을 기록한 커밋을 이 체크아웃에서 찾을 수 없어 최신 여부를 비교하지 못했습니다."
    elif behind:
        message = "계획을 기록한 커밋과 현재 이력이 갈라졌습니다. 현재 쪽에만 커밋 {}개가 있습니다.".format(ahead)
    else:
        message = "계획 기록 이후 커밋 {}개가 추가되어 내용이 오래되었을 수 있습니다.".format(ahead)
    if record.get("planStatus") == "changed":
        message += " 계획 파일은 기록 후 수정되었습니다."
    return message + " 계획을 확인한 뒤 plan record를 실행하세요."


def build_view_model(snapshot, git_snapshot, generated_at):
    warnings = list(snapshot.get("warnings", [])) + list(git_snapshot.get("warnings", []))
    entries = []
    for original in snapshot["entries"]:
        item = dict(original)
        record = item["record"]
        item["timestampUtc"] = _view_timestamp(record.get("createdAt"))
        invalid = [name for name in ("createdAt", "type", "title", "summary", "commit", "branch")
                   if not isinstance(record.get(name), str)]
        if not isinstance(record.get("files"), list) or not all(isinstance(path, str) for path in record.get("files", [])):
            invalid.append("files")
        if not isinstance(record.get("dirty"), bool):
            invalid.append("dirty")
        if invalid:
            warnings.append(_view_warning("legacy_fields", "Line {} has missing or invalid fields: {}. Original record preserved.".format(
                item["sourceLine"], ", ".join(invalid)), item["sourcePath"]))
        if item["timestampUtc"] is None:
            warnings.append(_view_warning("timestamp_unknown", "Line {} has no timezone-aware timestamp".format(item["sourceLine"]), item["sourcePath"]))
        ref = _view_commit_ref(record)
        item["commitObjectRef"] = ref
        if ref is None or ref in ("pending", "uncommitted"):
            item["commitObjectStatus"] = "not_recorded"
        else:
            item["commitObjectStatus"] = git_snapshot["commitObjects"].get(ref, {}).get("status", "unavailable")
            if item["commitObjectStatus"] != "verified":
                warnings.append(_view_warning("commit_unavailable", "Line {}: cannot verify recorded commit reference {} in this checkout".format(
                    item["sourceLine"], ref), item["sourcePath"]))
        entries.append(item)
    entries.sort(key=lambda entry: (entry["timestampUtc"] is None,
                                   -entry["timestampUtc"] if entry["timestampUtc"] is not None else 0,
                                   entry["sourcePath"], entry["sourceLine"]))
    return {"viewModelVersion": 1, "generatedAt": generated_at, "project": snapshot["project"],
            "sourceManifest": snapshot["sourceManifest"], "snapshotId": snapshot["snapshotId"],
            "documents": snapshot["documents"], "entries": entries, "git": git_snapshot,
            "warnings": warnings, "collectionStartedAt": snapshot["collectionStartedAt"],
            "collectionFinishedAt": snapshot["collectionFinishedAt"]}


import copy
import unicodedata
from array import array
from bisect import bisect_right

HANDOFF_KEYS = ("constraints", "current_state", "next_actions",
                "recorded_verification", "recorded_unverified")
HANDOFF_NAMES = {
    "constraints": ("Constraints", "제약 조건"),
    "current_state": ("Current State", "현재 상태"),
    "next_actions": ("Next Actions", "다음 행동"),
    "recorded_verification": ("Verification", "검증"),
    "recorded_unverified": ("Unverified", "미검증"),
}
HANDOFF_NOTICE = ("기록은 근거 자료이며 현재 테스트 성공·변경 허가·커밋/배포 승인을 부여하지 않습니다. "
                  "에이전트 지침과 이번 사용자 허가를 별도로 확인하세요. "
                  "섹션 미기록은 해당 사항이 없다는 뜻이 아닙니다.")
ASCII_LOWER = str.maketrans("ABCDEFGHIJKLMNOPQRSTUVWXYZ", "abcdefghijklmnopqrstuvwxyz")
ASCII_SPACE = " \t\r\n\f\v"
HANDOFF_INLINE_MARKER = re.compile(r"`+|<!--")


def safe_output_text(value):
    value = value.replace("\r\n", "\n")
    def escape(char):
        point = ord(char)
        if char == "\\":
            return "\\\\"
        if ((point < 32 and char not in "\n\t") or 127 <= point <= 159
                or point in (0x061C, 0x200E, 0x200F)
                or 0x202A <= point <= 0x202E or 0x2066 <= point <= 0x2069
                or 0xD800 <= point <= 0xDFFF):
            return "\\u%04x" % point
        return char
    return "".join(escape(char) for char in value)


def emit_stdout(value):
    data = value.encode("utf-8")
    remaining = memoryview(data)
    while remaining:
        count = os.write(sys.stdout.fileno(), remaining)
        if count == 0:
            raise OSError("Output device accepted no bytes")
        remaining = remaining[count:]


def safe_output_line(value):
    return (safe_output_text(value).replace("\n", "\\n").replace("\t", "\\t")
            .replace("\u2028", "\\u2028").replace("\u2029", "\\u2029"))


def build_source_manifest(config_bytes, source_bytes):
    def row(root, path, data):
        return {"root": root, "path": path, "status": "missing" if data is None else "present",
                "sizeBytes": None if data is None else len(data),
                "sha256": None if data is None else hashlib.sha256(data).hexdigest()}
    return [row("project", "ctx.config.json", config_bytes)] + [
        row("context", path, source_bytes[path]) for path in sorted(source_bytes)]


def snapshot_id(manifest):
    ordered = sorted(manifest, key=lambda row: (row["root"], row["path"]))
    packed = json.dumps(ordered, ensure_ascii=True, sort_keys=True,
                        separators=(",", ":")).encode("ascii")
    return "sha256:" + hashlib.sha256(packed).hexdigest()


def source_ref(snapshot, path, start_line, end_line):
    row = snapshot["sourceLookup"][path]
    if row["status"] != "present":
        raise ValueError("Source is missing: " + path)
    return {"root": "context", "path": path, "startLine": start_line,
            "endLine": end_line, "sha256": row["sha256"]}


def ordered_snapshot_entries(snapshot):
    def order(entry):
        timestamp = _view_timestamp(entry["record"].get("createdAt"))
        return (timestamp is None, -timestamp if timestamp is not None else 0,
                entry["sourcePath"], entry["sourceLine"])
    return sorted(snapshot["entries"], key=order)


def search_fold(value):
    return unicodedata.normalize("NFC", value).translate(ASCII_LOWER)


def search_terms(query):
    if not isinstance(query, str) or "\0" in query or len(query) > 256:
        raise ValueError("query must contain 1..256 Unicode code points")
    try:
        query.encode("utf-8", errors="strict")
    except UnicodeEncodeError as error:
        raise ValueError("query must contain valid UTF-8 text") from error
    terms = [part for part in re.split(r"[ \t\r\n\f\v]+", search_fold(query)) if part]
    if not terms or len(terms) > 16:
        raise ValueError("query must contain 1..16 terms")
    return list(dict.fromkeys(terms))


def build_search_units(snapshot):
    units = []
    for doc in snapshot["documents"]:
        if doc["status"] == "present":
            units.append({"ref": "document:" + doc["key"], "kind": "document",
                          "title": doc["path"], "paths": [doc["path"]], "body": doc["text"],
                          "path": doc["path"], "documentKey": doc["key"]})
    for entry in ordered_snapshot_entries(snapshot):
        record = entry["record"]
        units.append({"ref": "entry:" + entry["key"], "kind": "work_log",
                      "title": record.get("title") if isinstance(record.get("title"), str) else "",
                      "paths": [p for p in record.get("files", []) if isinstance(p, str)]
                               if isinstance(record.get("files"), list) else [],
                      "body": record.get("summary") if isinstance(record.get("summary"), str) else "",
                      "path": entry["sourcePath"], "entry": entry})
    for index, unit in enumerate(units):
        unit["order"] = index
    return units


def search_units(units, terms, scope):
    wanted = {"all": None, "documents": "document", "logs": "work_log"}[scope]
    hits = []
    for unit in units:
        if wanted is not None and unit["kind"] != wanted:
            continue
        title = search_fold(unit["title"]) if unit["kind"] == "work_log" else ""
        paths = [search_fold(path) for path in unit["paths"]]
        body = search_fold(unit["body"])
        combined = "\n".join([title, body] + paths)
        if all(term in combined for term in terms):
            score = sum(4 * (term in title) + 2 * any(term in path for path in paths) + (term in body)
                        for term in terms)
            hits.append({"unit": unit, "score": score})
    return sorted(hits, key=lambda hit: (-hit["score"], hit["unit"]["order"]))


def _context_snippet(value, terms):
    display = unicodedata.normalize("NFC", value)
    folded = display.translate(ASCII_LOWER)
    positions = [folded.find(term) for term in terms if term in folded]
    position = min(positions) if positions else 0
    start = max(0, position - 40)
    end = min(len(display), start + 158)
    return (("…" if start else "") + display[start:end] + ("…" if end < len(display) else ""),
            start > 0, end < len(display))


def make_search_result(snapshot, hit, terms):
    unit = hit["unit"]
    fields = []
    folded_title = search_fold(unit["title"])
    folded_paths = [search_fold(path) for path in unit["paths"]]
    folded_body = search_fold(unit["body"])
    if unit["kind"] == "work_log" and any(t in folded_title for t in terms):
        fields.append("title")
    if any(t in path for t in terms for path in folded_paths):
        fields.append("path")
    if any(t in folded_body for t in terms):
        fields.append("body" if unit["kind"] == "document" else "summary")
    line = None
    value, snippet_field = unit["path"], "path"
    if unit["kind"] == "document":
        for number, content in enumerate(unit["body"].split("\n"), 1):
            folded = search_fold(content)
            if any(term in folded for term in terms):
                line = number
                value = content[:-1] if content.endswith("\r") else content
                snippet_field = "body"
                break
    else:
        line = unit["entry"]["sourceLine"]
        candidates = [("summary", unit["body"]), ("title", unit["title"])] + [("files", p) for p in unit["paths"]]
        for name, content in candidates:
            match = None
            for part in content.split("\n"):
                folded = search_fold(part)
                if any(term in folded for term in terms):
                    match = part
                    break
            if match is not None:
                snippet_field = name
                value = match
                break
    snippet, before, after = _context_snippet(value, terms)
    return {"ref": unit["ref"], "kind": unit["kind"],
            "title": unit["title"] if unit["title"] else None, "score": hit["score"],
            "source": source_ref(snapshot, unit["path"], line, line),
            "matchedFields": fields, "snippet": snippet, "snippetField": snippet_field,
            "snippetTruncatedStart": before, "snippetTruncatedEnd": after}


def render_search_output(snapshot, hits, options):
    results = [make_search_result(snapshot, hit, options["terms"]) for hit in hits[:options["limit"]]]
    payload = {"schemaVersion": 1, "query": options["query"], "scope": options["scope"],
               "snapshotId": snapshot["snapshotId"], "collectedAt": snapshot["collectionFinishedAt"],
               "total": len(hits), "returned": len(results), "omittedByLimit": len(hits) - len(results),
               "results": results}
    if options["json"]:
        return json.dumps(payload, ensure_ascii=True, indent=2) + "\n"
    lines = ["통합 검색 · 결과 {}건 / 표시 {}건".format(len(hits), len(results)),
             "snapshotId: " + snapshot["snapshotId"]]
    for result in results:
        source = result["source"]
        lines.extend(["", "출처: " + json.dumps(source, ensure_ascii=True),
                      "제목: " + safe_output_line(result["title"] or "제목 미기록"),
                      "스니펫: " + safe_output_line(result["snippet"])])
    return "\n".join(lines) + "\n"


class _ContextWarnings:
    CODES = ("missing_section", "duplicate_heading", "ambiguous_markdown", "unknown_timestamp",
             "terminal_controls", "bidi_controls", "git_unavailable", "plan_outdated", "omission", "logs_not_read")

    def __init__(self):
        self.groups = {}

    def add(self, code, message, count=1):
        if count <= 0:
            return
        group = self.groups.setdefault(code, {"code": code, "count": 0, "samples": []})
        group["count"] += count
        if len(group["samples"]) < 2:
            group["samples"].append(message[:160])

    def export(self):
        groups = []
        for code in self.CODES:
            if code in self.groups:
                group = self.groups[code]
                groups.append(dict(group, omitted=max(0, group["count"] - len(group["samples"]))))
        return {"total": sum(g["count"] for g in groups), "byCode": groups}


def _handoff_comment_start(line, index, code_runs):
    """Find a real comment opener, skipping balanced inline backtick spans."""
    if not code_runs:
        return line.find("<!--", index), False
    unclosed = False
    while index < len(line):
        marker = HANDOFF_INLINE_MARKER.search(line, index)
        if marker is None:
            return -1, unclosed
        start = marker.start()
        if marker.group(0) == "<!--":
            return start, unclosed
        length = len(marker.group(0))
        escape_start = start
        while escape_start > 0 and line[escape_start - 1] == "\\":
            escape_start -= 1
        if (start - escape_start) % 2:
            start += 1
            length -= 1
            if length == 0:
                index = marker.end()
                continue
        closings = code_runs.get(length, ())
        following = bisect_right(closings, start)
        if following < len(closings):
            index = closings[following] + length
        else:
            unclosed = True
            index = start + length
    return -1, unclosed


def scan_markdown_headings(text):
    events, fence, comment = [], None, None
    previous = ""
    pending_inline_risk = False
    for number, raw in enumerate(text.split("\n"), 1):
        line = raw[:-1] if raw.endswith("\r") else raw
        if number == 1:
            line = line[1:] if line.startswith("\ufeff") else line
        if fence:
            if re.fullmatch(r" {0,3}" + re.escape(fence[0]) + "{" + str(fence[1]) + r",}[ \t]*", line):
                fence = None
            previous = ""
            pending_inline_risk = False
            continue
        if comment is None and (line.startswith(("    ", "\t"))
                                or re.match(r" {0,3}(?:>|[-+*][ \t]+|[0-9]+[.)][ \t]+)", line)):
            if re.search(r"`{3,}|~{3,}", line):
                events.append({"line": number, "level": 0, "title": "", "kind": "ambiguous",
                               "reason": "container_or_indented_fence"})
            previous = ""
            pending_inline_risk = False
            continue
        # Compact offsets keep inline-code lookups bounded without backtracking.
        code_runs = {}
        if "`" in line:
            for run in re.finditer(r"`+", line):
                length = run.end() - run.start()
                if length not in code_runs:
                    code_runs[length] = array("I")
                code_runs[length].append(run.start())
        visible, index, line_inline_risk = [], 0, False
        while index < len(line):
            if comment is not None:
                end = line.find("-->", index)
                if end < 0:
                    visible.append(" " * (len(line) - index)); break
                visible.append(" " * (end + 3 - index)); index = end + 3; comment = None
            else:
                start, unclosed_inline = _handoff_comment_start(line, index, code_runs)
                line_inline_risk = line_inline_risk or unclosed_inline
                if start < 0:
                    visible.append(line[index:]); break
                block_start = start <= 3 and not line[:start].strip(" ")
                same_line_end = line.find("-->", start + 2)
                inline_span = not block_start and same_line_end < 0
                if pending_inline_risk or line_inline_risk or inline_span:
                    events.append({"line": number, "level": 0, "title": "", "kind": "ambiguous",
                                   "reason": "inline_comment_span" if inline_span else "multiline_inline_comment"})
                visible.append(line[index:start])
                if same_line_end >= 0:
                    visible.append(" " * (same_line_end + 3 - start))
                    index = same_line_end + 3
                else:
                    visible.append("    ")
                    index = start + 4; comment = number
        clean = "".join(visible)
        marker = re.match(r" {0,3}(`{3,}|~{3,})", clean)
        if marker:
            if marker.group(1)[0] == "`" and "`" in line[marker.end():]:
                events.append({"line": number, "level": 0, "title": "", "kind": "ambiguous",
                               "reason": "invalid_fence_info"})
            fence = (marker.group(1)[0], len(marker.group(1)), number)
            previous = ""
            pending_inline_risk = False
            continue
        heading = re.fullmatch(r"( {0,3})(#{1,6})(?:[ \t]+(.*))?", clean)
        if heading:
            title = (heading.group(3) or "").rstrip(" \t")
            end = len(title)
            while end > 0 and title[end - 1] == "#":
                end -= 1
            if end < len(title) and (end == 0 or title[end - 1] in " \t"):
                title = title[:end].rstrip(" \t")
            title = title.strip(ASCII_SPACE)
            events.append({"line": number, "level": len(heading.group(2)), "title": title,
                           "kind": "ambiguous" if heading.group(1) else "heading", "reason": "indented_atx"})
            pending_inline_risk = False
        elif previous and re.fullmatch(r" {0,3}(?:=+|-+)[ \t]*", clean):
            events.append({"line": number - 1, "level": 2, "title": previous,
                           "kind": "ambiguous", "reason": "setext"})
            pending_inline_risk = False
        elif clean.strip(ASCII_SPACE):
            pending_inline_risk = pending_inline_risk or line_inline_risk
        else:
            pending_inline_risk = False
        previous = clean if clean.strip(ASCII_SPACE) and not heading else ""
    if comment is not None:
        events.append({"line": comment, "level": 0, "title": "", "kind": "ambiguous", "reason": "unclosed_comment"})
    if fence:
        events.append({"line": fence[2], "level": 0, "title": "", "kind": "ambiguous", "reason": "unclosed_fence"})
    return sorted(events, key=lambda event: event["line"])


def extract_handoff_sections(plan_document, snapshot, warnings=None):
    warnings = warnings if warnings is not None else _ContextWarnings()
    sections = {key: {"key": key, "status": "missing", "blocks": []} for key in HANDOFF_KEYS}
    if plan_document["status"] == "present":
        content = plan_document["text"]
        lines = content.split("\n")
        aliases = {search_fold(name): key for key, names in HANDOFF_NAMES.items() for name in names}
        active, start, ambiguous = None, None, False

        def finish(end):
            if active is None:
                return
            section = sections[active]
            if end == len(lines) and lines[-1] == "":
                end -= 1
            text = "\n".join(lines[start - 1:end]) + ("\n" if end < len(lines) else "")
            meaningful = re.sub(r"<!--(?:-?>|.*?(?:-->|$))", "", text, flags=re.S)
            has_body = any(line.strip(ASCII_SPACE) and not re.fullmatch(r" {0,3}#{1,6}(?:[ \t].*)?", line)
                           for line in meaningful.split("\n"))
            if ambiguous:
                section["status"] = "ambiguous"
                section["blocks"] = []
            elif has_body and section["status"] != "ambiguous":
                section["status"] = "present"
                section["blocks"].append({"text": text, "source": source_ref(snapshot, plan_document["path"], start, end)})

        for event in scan_markdown_headings(content):
            title = search_fold(event["title"])
            if event["kind"] != "heading":
                warnings.add("ambiguous_markdown", "{}:{} {}".format(plan_document["path"], event["line"], event["reason"]))
                if event["kind"] == "ambiguous" and active is not None:
                    ambiguous = True
                continue
            if event["level"] <= 2:
                finish(event["line"] - 1)
                active = aliases.get(title) if event["level"] == 2 else None
                start, ambiguous = event["line"] + 1, False
                if active is None and any(name in title for name in aliases):
                    warnings.add("ambiguous_markdown", "near-miss heading at line {}".format(event["line"]))
        finish(len(lines))
    for section in sections.values():
        if section["status"] == "missing":
            warnings.add("missing_section", "MASTER_PLAN.md: " + HANDOFF_NAMES[section["key"]][0])
        if len(section["blocks"]) > 1:
            warnings.add("duplicate_heading", section["key"] + ": repeated sections", len(section["blocks"]) - 1)
    return [sections[key] for key in HANDOFF_KEYS]


def build_doctor(snapshot, current_head=None):
    warnings = _ContextWarnings()
    plan = next(doc for doc in snapshot["documents"] if doc["key"] == "plan")
    sections = extract_handoff_sections(plan, snapshot, warnings)
    aliases = {search_fold(name): key for key, names in HANDOFF_NAMES.items() for name in names}
    heading_counts = dict.fromkeys(HANDOFF_KEYS, 0)
    for event in scan_markdown_headings(plan["text"]):
        if event["kind"] == "heading" and event["level"] == 2:
            key = aliases.get(search_fold(event["title"]))
            if key is not None:
                heading_counts[key] += 1
    checks = []
    for section in sections:
        heading = "## " + HANDOFF_NAMES[section["key"]][0]
        count = len(section["blocks"])
        heading_count = heading_counts[section["key"]]
        # The shared handoff parser warns only about repeated populated blocks.
        # Doctor also reports empty duplicate headings without changing handoff.
        if heading_count > 1 and count <= 1:
            warnings.add("duplicate_heading", section["key"] + ": repeated headings", heading_count)
        if section["status"] == "missing":
            action = "MASTER_PLAN.md의 {} 아래에 실제 내용을 작성하세요. 미확인/미실시는 명시하세요.".format(heading)
        elif section["status"] == "ambiguous":
            action = "MASTER_PLAN.md의 {} 주변 제목·목록·코드·주석 경계를 확인하세요.".format(heading)
        elif heading_count > 1:
            action = "MASTER_PLAN.md의 {} 반복 구역을 검토하세요. 내용을 자동 병합하지 않습니다.".format(heading)
        else:
            action = "기재됨. 내용의 정확성·최신성·검증 결과는 원문과 별도로 확인하세요."
        checks.append({"key": section["key"], "heading": heading, "status": section["status"],
                       "headingCount": heading_count, "blockCount": count,
                       "source": section["blocks"][0]["source"] if count else None,
                       "nextAction": action})
    warning_data = warnings.export()
    documented = all(s["status"] == "present" for s in sections) and warning_data["total"] == 0
    # Age is separate from section structure, so it does not change status.
    record = compare_plan_record(snapshot, current_head)
    if record["status"] == "recorded" and current_head is None:
        warnings.add("git_unavailable", "계획 기록을 현재 Git HEAD와 비교하지 못했습니다.")
    age = plan_age_warning(record)
    if age:
        warnings.add("plan_outdated", age)
    return {"schemaVersion": 1, "scope": "handoff", "grantsAuthority": False, "notice": HANDOFF_NOTICE,
            "sourceScope": snapshot["sourceScope"],
            "snapshotId": snapshot["snapshotId"], "collectedAt": snapshot["collectionFinishedAt"],
            "status": "documented" if documented else "needs_attention",
            "planRecord": record, "sections": checks, "warnings": warnings.export()}


def render_doctor(report, json_output):
    if json_output:
        return json.dumps(report, ensure_ascii=True, indent=2) + "\n"
    lines = ["인수인계 문서 진단 · " + report["status"],
             "범위: MASTER_PLAN.md 필수 섹션 기재·구조. 로그·설치·훅·실제 검증 성공은 검사하지 않습니다. "
             "계획 기록이 있으면 현재 Git HEAD와 비교합니다.",
             report["notice"], "snapshotId: " + report["snapshotId"]]
    age = plan_age_warning(report["planRecord"])
    if age:
        lines.insert(1, "주의: " + age)
    for section in report["sections"]:
        lines.extend(["", "{}: {} (제목 {}, 본문 블록 {})".format(
                          section["heading"], section["status"], section["headingCount"], section["blockCount"]),
                      section["nextAction"]])
        if section["source"]:
            lines.append("첫 본문 출처: " + json.dumps(section["source"], ensure_ascii=True))
    lines.append("\n경고: " + json.dumps(report["warnings"], ensure_ascii=True))
    return "\n".join(lines) + "\n"


def build_handoff(snapshot, git_snapshot, options):
    warnings = _ContextWarnings()
    sections = extract_handoff_sections(next(doc for doc in snapshot["documents"] if doc["key"] == "plan"), snapshot, warnings)
    entries = ordered_snapshot_entries(snapshot)
    unknown = sum(_view_timestamp(entry["record"].get("createdAt")) is None for entry in entries)
    warnings.add("unknown_timestamp", "수집된 기록의 시간대/시각 미확인", unknown)
    if git_snapshot["status"] == "unavailable":
        warnings.add("git_unavailable", "Git 조회 불가")
    plan_record = compare_plan_record(snapshot, git_snapshot.get("head"))
    age = plan_age_warning(plan_record)
    if age:
        warnings.add("plan_outdated", age)
    if options.get("query") is not None:
        hits = search_units(build_search_units(snapshot), search_terms(options["query"]), "logs")
        entries = [hit["unit"]["entry"] for hit in hits]
    records = []
    for entry in entries[:options["limit"]]:
        record = entry["record"]
        records.append({"ref": "entry:" + entry["key"],
                        "title": record.get("title") if isinstance(record.get("title"), str) else None,
                        "summary": record.get("summary") if isinstance(record.get("summary"), str) else None,
                        "recordText": entry["recordText"],
                        "source": source_ref(snapshot, entry["sourcePath"], entry["sourceLine"], entry["sourceLine"])})
    packet = {"schemaVersion": 1, "grantsAuthority": False, "notice": HANDOFF_NOTICE,
            "snapshotId": snapshot["snapshotId"],
            "collectedAt": snapshot["collectionFinishedAt"],
            "status": "complete" if all(s["status"] == "present" for s in sections) else "incomplete",
            "mandatory": sections,
            "git": {"status": git_snapshot["status"], "observedAt": git_snapshot["observedAt"],
                    "branch": git_snapshot.get("branch"), "head": git_snapshot.get("head"),
                    "planRecord": plan_record,
                    "changeCount": len(git_snapshot.get("changes", [])) if git_snapshot["status"] == "available" else None},
            "records": records,
            "selection": {"available": len(entries), "selected": len(records),
                          "omittedByLimit": len(entries) - len(records), "omittedByBudget": 0},
            "_warnings": warnings, "_fragments": {}}
    if snapshot.get("sourceScope") == "plan":
        packet["sourceScope"] = "plan"
        packet["selection"]["logsRead"] = False
    return packet


def literal_block(text):
    text = safe_output_text(text)
    longest = max((len(match.group(0)) for match in re.finditer(r"~+", text)), default=0)
    fence = "~" * max(3, longest + 1)
    return fence + "text\n" + text + "\n" + fence + "\n"


def _handoff_packet(model):
    packet = {key: value for key, value in model.items() if not key.startswith("_")}
    warnings = copy.deepcopy(model["_warnings"])
    values = [block["text"] for section in model["mandatory"] for block in section["blocks"]]
    values.extend(value for row in model["records"] for key in ("title", "summary", "recordText")
                  for value in (row[key],) if isinstance(value, str))
    stats = {"basis": "selected-source-fields", "crlfPairs": 0, "literalBackslashes": 0, "otherControls": 0}
    bidi = 0
    for value in values:
        stats["crlfPairs"] += value.count("\r\n")
        stats["literalBackslashes"] += value.count("\\")
        for char in value.replace("\r\n", "\n"):
            point = ord(char)
            is_bidi = point in (0x061C, 0x200E, 0x200F) or 0x202A <= point <= 0x202E or 0x2066 <= point <= 0x2069
            bidi += is_bidi
            stats["otherControls"] += ((point < 32 and char not in "\n\t") or 127 <= point <= 159
                                        or is_bidi or 0xD800 <= point <= 0xDFFF)
    warnings.add("terminal_controls", "선택 원문에 표시 이스케이프 대상이 있음", stats["otherControls"])
    warnings.add("bidi_controls", "선택 원문에 bidi 제어문자가 있음", bidi)
    omitted = model["selection"]["omittedByLimit"] + model["selection"]["omittedByBudget"]
    warnings.add("omission", "선정 제한 또는 출력 예산으로 추가 기록 생략", omitted)
    if model.get("sourceScope") == "plan":
        warnings.add("logs_not_read", "필수 인수인계 범위에서는 로그를 조회하거나 집계하지 않음")
    packet.update(warnings=warnings.export(), displayStats=stats)
    return packet


def render_handoff(model, format_name):
    packet = _handoff_packet(model)
    cache = model["_fragments"]
    if format_name == "json":
        header = {k: v for k, v in packet.items() if k != "records"}
        fragments = []
        for row in packet["records"]:
            key = (format_name, row["ref"])
            if key not in cache:
                cache[key] = json.dumps(row, ensure_ascii=True, separators=(",", ":"))
            fragments.append("    " + cache[key])
        return (json.dumps(header, ensure_ascii=True, indent=2)[:-2] + ',\n  "records": ['
                + ("\n" + ",\n".join(fragments) + "\n  " if fragments else "") + "]\n}\n")
    parts = ["# 근거 있는 인수인계\n", HANDOFF_NOTICE + "\n",
             "필수 섹션 기재: " + ("기재됨" if packet["status"] == "complete" else "누락/구조 모호") + "\n",
             "snapshotId: " + packet["snapshotId"] + "\n", "수집 시각: " + packet["collectedAt"] + "\n",
             "원문은 표시 이스케이프를 적용합니다. CRLF는 LF로 표시되며 원래 값은 JSON에서 확인하세요.\n"]
    age = plan_age_warning(packet["git"]["planRecord"])
    if age:
        parts.insert(1, "주의: " + age + "\n")
    for section in packet["mandatory"]:
        parts.append("\n## " + HANDOFF_NAMES[section["key"]][1] + " · 문서 기재\n")
        if section["status"] != "present":
            parts.append("미기록/구조 모호 · 해당 사항이 없다는 뜻이 아닙니다. MASTER_PLAN.md의 "
                         + HANDOFF_NAMES[section["key"]][0] + " 제목을 확인하세요.\n")
        for block in section["blocks"]:
            parts.append(literal_block(block["text"]))
            parts.append("출처: " + json.dumps(block["source"], ensure_ascii=True) + "\n")
    parts.extend(["\n## 생성 시점 Git 조회\n", literal_block(json.dumps(packet["git"], ensure_ascii=True)),
                  "\n## 선택한 기록 · 당시 보고\n"])
    if packet.get("sourceScope") == "plan":
        parts.append("수집 범위: 설정과 MASTER_PLAN.md. 로그를 읽거나 집계하지 않았습니다.\n")
    for row in packet["records"]:
        key = (format_name, row["ref"])
        if key not in cache:
            cache[key] = ("\n### 작업 기록\n제목:\n" + literal_block(row["title"] or "제목 미기록")
                          + "요약:\n" + literal_block(row["summary"] or "요약 미기록")
                          + "원문 JSONL:\n" + literal_block(row["recordText"])
                          + "출처: " + json.dumps(row["source"], ensure_ascii=True) + "\n")
        parts.append(cache[key])
    for label, value in (("선정·생략", packet["selection"]), ("경고 요약", packet["warnings"]), ("표시 대상 통계", packet["displayStats"])):
        parts.append("\n## " + label + "\n" + literal_block(json.dumps(value, ensure_ascii=True)))
    parts.append("\n" + HANDOFF_NOTICE + "\n")
    return "".join(parts)


class HandoffBudgetError(ValueError):
    pass


def fit_handoff(model, format_name, max_chars):
    required = sum(len(block["text"].replace("\r\n", "\n") if format_name == "markdown" else block["text"])
                   for section in model["mandatory"] for block in section["blocks"])
    if required > max_chars:
        raise HandoffBudgetError("Handoff budget exceeded; required source text alone needs at least {} characters".format(required))
    candidates = model["records"]
    current = dict(model, records=[])
    current["selection"] = dict(model["selection"], selected=0, omittedByBudget=len(candidates))
    rendered = render_handoff(current, format_name)
    if len(rendered) > max_chars:
        raise HandoffBudgetError("Handoff budget exceeded; minimum required output needs {} characters".format(len(rendered)))
    for count, row in enumerate(candidates, 1):
        if sum(len(row.get(k) or "") for k in ("title", "summary", "recordText")) > max_chars:
            break
        attempt = dict(model, records=candidates[:count])
        attempt["selection"] = dict(model["selection"], selected=count, omittedByBudget=len(candidates) - count)
        text = render_handoff(attempt, format_name)
        if len(text) > max_chars:
            break
        current, rendered = attempt, text
    return _handoff_packet(current), rendered


def _context_options():
    action = os.environ["CTX_READER_ACTION"]
    options = {"query": os.environ["CTX_READER_QUERY"] if os.environ["CTX_READER_HAS_QUERY"] == "1" else None,
               "scope": os.environ["CTX_READER_SCOPE"], "json": os.environ["CTX_READER_JSON"] == "1"}
    for name, env, low, high in (("limit", "CTX_READER_LIMIT", 0 if action == "handoff" else 1, 50),
                                ("max_chars", "CTX_READER_MAX_CHARS", 1000, 100000)):
        raw = os.environ[env]
        if not re.fullmatch(r"[0-9]+", raw) or len(raw) > 8 or not low <= int(raw) <= high:
            raise ValueError("Invalid {}: use {}..{} ASCII digits".format(name, low, high))
        options[name] = int(raw)
    if options["scope"] not in ("all", "documents", "logs"):
        raise ValueError("scope must be all, documents or logs")
    if action == "search" and options["query"] is None:
        raise ValueError("search requires --query")
    if options["query"] is not None:
        options["terms"] = search_terms(options["query"])
    return options


def run_context_command():
    if os.environ["CTX_VIEW_OUTPUT"] or os.environ["CTX_VIEW_OPEN"] != "0":
        raise ValueError("Read-only command cannot write HTML or open a browser")
    options = _context_options()
    root, config, context = os.environ["CTX_VIEW_PROJECT"], os.environ["CTX_VIEW_CONFIG"], os.environ["CTX_STORAGE_DIR"]
    action = os.environ["CTX_READER_ACTION"]
    plan_only = action == "doctor" or (action == "handoff" and options["limit"] == 0 and options["query"] is None)
    snapshot = collect_snapshot(root, context, config, plan_only=plan_only,
                                include_plan_record=action != "search")
    if action == "search":
        hits = search_units(build_search_units(snapshot), options["terms"], options["scope"])
        output = render_search_output(snapshot, hits, options)
    elif action == "doctor":
        head = None
        # Without a plan record there is nothing to compare, so Git stays unused.
        if snapshot["planRecord"]["status"] == "recorded":
            query = _view_git_query(root)
            try:
                head = _view_git_head(query)
                measure_plan_age(snapshot, query, head)
            except (OSError, ValueError, subprocess.TimeoutExpired):
                head = None
        output = render_doctor(build_doctor(snapshot, head), options["json"])
    else:
        git_snapshot = collect_git_snapshot(root, snapshot["excludedPaths"], [])
        measure_plan_age(snapshot, _view_git_query(root), git_snapshot["head"])
        packet = build_handoff(snapshot, git_snapshot, options)
        _, output = fit_handoff(packet, "json" if options["json"] else "markdown", options["max_chars"])
    emit_stdout(output)


SESSION_PLAN_CHARS = 6000
SESSION_RULES_CHARS = 3000


def session_text(value):
    # Escape terminal controls but keep backslashes readable for the agent.
    return "\\".join(safe_output_text(part) for part in value.split("\\"))


def fit_session_lines(text, limit, location):
    if len(text) <= limit:
        return text
    lines, kept, used = text.split("\n"), [], 0
    for line in lines:
        used += len(line) + 1
        if used > limit:
            break
        kept.append(line)
    omitted = len(lines) - len(kept)
    return "\n".join(kept or [lines[0][:limit]]) + "\n[{} lines omitted or shortened; read {}]".format(omitted, location)


def session_plan_age(snapshot, root):
    query = _view_git_query(root)
    try:
        head = _view_git_head(query)
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return None
    measure_plan_age(snapshot, query, head)
    record = compare_plan_record(snapshot, head)
    if record["headComparison"] != "different":
        return None
    ahead, behind = record["commitsAhead"], record["commitsBehind"]
    if ahead is None:
        return "The commit where the plan was recorded is not available in this checkout; the plan may be out of date."
    if ahead == 0:
        return "The plan was recorded at a later commit than this checkout."
    commits = "{} commit{}".format(ahead, "" if ahead == 1 else "s")
    if behind:
        return ("The plan was recorded on a different line of history; {} here {} not in it."
                .format(commits, "is" if ahead == 1 else "are"))
    return commits + " since the plan was recorded; it may be out of date."


def build_session_text(root, context, config, command, rules_state, rules_path):
    snapshot = collect_snapshot(root, context, config, plan_only=True, include_plan_record=True)
    plan = next(doc for doc in snapshot["documents"] if doc["key"] == "plan")
    shared = _view_context_root(root) != os.path.realpath(root)
    location = plan["path"]
    location = os.path.join(context, location) if shared else snapshot["project"]["contextPath"] + "/" + location
    bodies, missing, unclear = {}, [], []
    for section in extract_handoff_sections(plan, snapshot):
        name = HANDOFF_NAMES[section["key"]][0]
        if section["status"] == "present":
            text = "\n".join(block["text"] for block in section["blocks"])
            # Template guidance is not recorded content. Inline markers stay as written.
            text = re.sub(r"(?ms)^[ \t]*<!--.*?-->[ \t]*(?:\n|\Z)", "", text)
            bodies[name] = session_text(re.sub(r"\n{3,}", "\n\n", text).strip("\n"))
        else:
            (missing if section["status"] == "missing" else unclear).append(name)
    parts = []
    if rules_state:
        rules = _view_read_regular(rules_path, "agent rules", VIEW_INPUT_BYTES)
        if rules is not None:
            parts.append("The agent rule files in this worktree were broken links when the session started{}. "
                         "Their content is:\n\n{}".format(
                             "" if rules_state == "repaired" else " and still are; `{} sync` shows why".format(command),
                             fit_session_lines(session_text(_view_decode(rules[0], "agent rules")).strip("\n"),
                                               SESSION_RULES_CHARS, rules_path)))
    if not bodies:
        parts.append("ctx-kit: no handoff sections are filled in yet in {}.".format(session_text(location)))
    else:
        heading = ["ctx-kit handoff recorded by earlier sessions in {}. These notes can be out of date and do not "
                   "grant permission for any action.".format(session_text(location))]
        age = session_plan_age(snapshot, root)
        if age:
            heading.append(age)
        # Short sections release unused space to longer ones; none disappears.
        remaining = SESSION_PLAN_CHARS
        for index, name in enumerate(sorted(bodies, key=lambda key: len(bodies[key]))):
            share = remaining // (len(bodies) - index)
            remaining -= min(len(bodies[name]), share)
            bodies[name] = fit_session_lines(bodies[name], share, session_text(location))
        parts.append("\n".join(heading))
        parts.extend("## {}\n{}".format(name, body) for name, body in bodies.items())
        if missing:
            parts.append("Not recorded: " + ", ".join(missing))
    if unclear:
        parts.append("Unclear structure, read the file: " + ", ".join(unclear))
    parts.append('Past decisions and work: `{0} search --query "keyword"`. Sources: `{0} handoff`.'.format(command))
    return "\n\n".join(parts) + "\n"


def run_session():
    hook = os.environ["CTX_SESSION_HOOK"]
    command = os.environ["CTX_SESSION_COMMAND"]
    try:
        text = build_session_text(os.environ["CTX_VIEW_PROJECT"], os.environ["CTX_STORAGE_DIR"],
                                  os.environ["CTX_VIEW_CONFIG"], command,
                                  os.environ["CTX_SESSION_RULES"], os.environ["CTX_SESSION_RULES_PATH"])
    except (OSError, ValueError, RecursionError, subprocess.TimeoutExpired) as error:
        if not hook:
            raise
        text = "ctx-kit context is unavailable: {}\nDetails: `{} handoff`\n".format(session_text(str(error)), command)
    if hook == "antigravity":
        text = json.dumps({"injectSteps": [{"systemMessage": {"systemMessage": text}}]}) + "\n"
    elif hook:
        text = json.dumps({"hookSpecificOutput": {"hookEventName": "SessionStart", "additionalContext": text}}) + "\n"
    emit_stdout(text)


# The renderer has no external resources or runtime file reads.
import base64
import hashlib
import json

VIEW_CSS = r""".context-result { width:100%; text-align:left; display:grid; gap:.4rem; overflow-wrap:anywhere; }
#handoff-text { width:100%; font: .9rem/1.5 ui-monospace,monospace; padding:1rem; }
mark { background:#fff0a6; color:inherit; }
.warning-box summary {
  cursor: pointer;
  font-weight: 650;
}
.warning-box .pagination {
  max-width: 32rem;
}
:root {
  color-scheme:light;
  --ink:#182d34;
  --muted:#52666d;
  --line:#ced9dc;
  --paper:#fff;
  --wash:#f3f6f6;
  --accent:#086e68;
  --soft:#e3f3ef;
  font:16px/1.55 system-ui,-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;
}
* {
  box-sizing:border-box;
}
body {
  margin:0;
  color:var(--ink);
  background:var(--paper);
}
button,input,select {
  font:inherit;
  color:inherit;
}
button,a,input,select {
  touch-action:manipulation;
}
button {
  cursor:pointer;
  background:white;
  border:1px solid var(--line);
  border-radius:5px;
  padding:.45rem .75rem;
}
button:hover {
  background:var(--wash);
}
button:disabled {
  cursor:default;
  opacity:.48;
}
a {
  color:var(--accent);
  text-underline-offset:.18em;
}
button:focus-visible,a:focus-visible,input:focus-visible,select:focus-visible {
  outline:3px solid #10857c;
  outline-offset:3px;
}
h1,h2,h3,h4 {
  line-height:1.25;
  margin:0 0 .8rem;
}
h1 {
  font-size:1.6rem;
  letter-spacing:-.035em;
}
h2 {
  font-size:1.35rem;
}
h3 {
  font-size:1.08rem;
}
p {
  margin:.5rem 0 1rem;
}
pre,code {
  font: .88rem/1.6 ui-monospace,SFMono-Regular,Menlo,monospace;
}
pre {
  margin:.8rem 0;
  background:var(--wash);
  padding:1rem;
  border:1px solid var(--line);
  border-radius:5px;
  white-space:pre-wrap;
  overflow-wrap:anywhere;
}
code {
  background:var(--wash);
  padding:.1rem .2rem;
}
pre code {
  padding:0;
}
header {
  padding:1.4rem 2rem 1.1rem;
  border-bottom:1px solid var(--line);
}
header .eyebrow {
  font-size:.75rem;
  font-weight:700;
  letter-spacing:.12em;
  color:var(--accent);
  margin-bottom:.25rem;
}
header p {
  margin:.25rem 0;
  font-size:.88rem;
  color:var(--muted);
}
.layout {
  display:grid;
  grid-template-columns:11rem minmax(0,1fr);
  min-height:calc(100vh - 170px);
}
nav {
  border-right:1px solid var(--line);
  padding:1.5rem 1rem;
}
nav button {
  display:block;
  width:100%;
  text-align:left;
  border:0;
  margin-bottom:.4rem;
  color:var(--muted);
  padding:.65rem .8rem;
}
nav button[aria-current=page] {
  background:var(--soft);
  color:var(--accent);
  font-weight:700;
}
main {
  min-width:0;
  padding:1.7rem 2rem;
  max-width:1400px;
  width:100%;
}
[hidden] {
  display:none!important;
}
.muted,.source-note {
  color:var(--muted);
  font-size:.85rem;
}
.source-note {
  margin-top:.25rem;
}
.overview-grid {
  display:grid;
  grid-template-columns:1fr 1fr;
  gap:2rem;
  margin-bottom:1.8rem;
}
.overview-section {
  border-top:3px solid var(--accent);
  padding-top:1rem;
  min-width:0;
}
.section-heading {
  display:flex;
  gap:1rem;
  justify-content:space-between;
  align-items:baseline;
  margin-bottom:.25rem;
}
.section-heading button {
  font-size:.8rem;
  white-space:nowrap;
}
.git-snapshot {
  border-top:1px solid var(--line);
  padding:1.2rem 0;
  margin-bottom:1.5rem;
}
.git-snapshot summary {
  cursor:pointer;
  color:var(--accent);
}
.git-snapshot ul {
  margin:.5rem 0;
  padding-left:1.2rem;
}
.warning-box {
  background:#fff7e8;
  border-left:3px solid #a56a08;
  padding:.8rem 1rem;
  margin-bottom:1.5rem;
}
.warning-box h2 {
  font-size:1rem;
}
.warning-box ul {
  padding-left:1.2rem;
  margin:.4rem 0;
}
.filters {
  display:grid;
  grid-template-columns:minmax(12rem,2fr) minmax(8rem,1fr) minmax(10rem,1fr) minmax(10rem,1fr);
  gap:.75rem;
  margin-bottom:.8rem;
}
.field {
  display:flex;
  flex-direction:column;
  gap:.25rem;
  min-width:0;
}
.field label {
  font-size:.8rem;
  font-weight:650;
}
.field input,.field select {
  width:100%;
  border:1px solid var(--line);
  border-radius:5px;
  background:white;
  padding:.5rem .6rem;
  min-height:2.5rem;
}
.file-field {
  grid-column:1/4;
}
.reset-field {
  align-self:end;
}
.filter-meta {
  display:flex;
  flex-wrap:wrap;
  justify-content:space-between;
  gap:.5rem;
  color:var(--muted);
  font-size:.85rem;
  margin-bottom:1rem;
}
.timeline-grid {
  display:grid;
  grid-template-columns:minmax(15rem,.95fr) minmax(18rem,1.2fr);
  gap:1.5rem;
  align-items:start;
}
.entry-list {
  display:flex;
  flex-direction:column;
  gap:0;
  border-top:1px solid var(--line);
}
.entry-row {
  display:block;
  width:100%;
  text-align:left;
  border:0;
  border-bottom:1px solid var(--line);
  border-radius:0;
  padding:.85rem .75rem;
  overflow-wrap:anywhere;
}
.entry-row[aria-pressed=true] {
  background:var(--soft);
  box-shadow:inset 3px 0 var(--accent);
}
.entry-title {
  display:block;
  font-weight:650;
}
.entry-summary {
  display:block;
  font-size:.85rem;
  color:var(--muted);
  margin-top:.2rem;
  white-space:pre-wrap;
}
.entry-meta {
  display:block;
  font-size:.75rem;
  color:var(--muted);
  margin-top:.4rem;
}
.entry-detail {
  min-width:0;
  background:var(--wash);
  border:1px solid var(--line);
  border-radius:5px;
  padding:1.15rem;
  overflow-wrap:anywhere;
}
.entry-detail h3 {
  font-size:1.15rem;
}
.entry-detail p {
  white-space:pre-wrap;
}
.entry-detail dl {
  display:grid;
  grid-template-columns:6rem minmax(0,1fr);
  gap:.4rem .7rem;
  font-size:.85rem;
}
.entry-detail dt {
  color:var(--muted);
}
.entry-detail dd {
  margin:0;
  white-space:pre-wrap;
  overflow-wrap:anywhere;
}
.file-list {
  list-style:none;
  padding:0;
}
.file-list li {
  margin:.3rem 0;
}
.file-button {
  font-family:ui-monospace,SFMono-Regular,Menlo,monospace;
  font-size:.8rem;
  text-align:left;
  white-space:pre-wrap;
  overflow-wrap:anywhere;
  max-width:100%;
}
.pagination {
  display:flex;
  align-items:center;
  justify-content:space-between;
  gap:.6rem;
  margin-top:1rem;
  font-size:.85rem;
}
.recent-list {
  border-top:1px solid var(--line);
}
.document-toolbar {
  max-width:32rem;
  margin-bottom:1.2rem;
}
.document-body {
  max-width:80ch;
  overflow-wrap:anywhere;
}
.document-body p {
  white-space:pre-wrap;
}
.document-body h1,.document-body h2,.document-body h3,.document-body h4,.document-body h5,.document-body h6 {
  scroll-margin-top:1rem;
  margin-top:1.5rem;
}
.document-body ul,.document-body ol {
  padding-left:1.6rem;
}
.document-body blockquote {
  border-left:3px solid var(--line);
  margin:1rem 0;
  padding:.1rem 1rem;
  color:var(--muted);
}
.document-body li {
  margin:.25rem 0;
  white-space:pre-wrap;
}
.document-body .raw-block {
  white-space:pre-wrap;
}
.document-body .image-alt {
  color:var(--muted);
  font-style:italic;
}
.empty-state {
  padding:1rem 0;
  color:var(--muted);
}
footer {
  padding:1rem 2rem;
  border-top:1px solid var(--line);
  font-size:.8rem;
  color:var(--muted);
}
.skip-link {
  position:absolute;
  left:1rem;
  top:-5rem;
  background:white;
  padding:.6rem;
  z-index:5;
}
.skip-link:focus {
  top:1rem;
}
@media(min-width:1000px) {
  nav {
    position:sticky;
    top:0;
    align-self:start;
  }
  .entry-detail {
    position:sticky;
    top:1rem;
    max-height:calc(100vh - 2rem);
    overflow:auto;
  }
}
@media(max-width:900px) {
  header {
    padding:1.2rem;
  }
  .layout {
    grid-template-columns:8.5rem minmax(0,1fr);
  }
  nav {
    padding:1rem .5rem;
  }
  main {
    padding:1.25rem;
  }
  .overview-grid {
    grid-template-columns:1fr;
    gap:1.5rem;
  }
  .timeline-grid {
    grid-template-columns:1fr;
  }
  .filters {
    grid-template-columns:1fr 1fr;
  }
  .file-field {
    grid-column:1/-1;
  }
  .reset-field {
    grid-column:1/-1;
  }
  .entry-detail {
    position:static;
  }
}
@media(max-width:540px) {
  :root {
    font-size:15px;
  }
  header {
    padding:1rem;
  }
  .layout {
    display:block;
  }
  nav {
    display:flex;
    gap:.3rem;
    padding:.6rem 1rem;
    border-right:0;
    border-bottom:1px solid var(--line);
  }
  nav button {
    margin:0;
    width:auto;
    text-align:center;
    padding:.5rem .7rem;
  }
  main {
    padding:1.1rem 1rem;
  }
  .filters {
    grid-template-columns:1fr 1fr;
    gap:.6rem;
  }
  .search-field {
    grid-column:1/-1;
  }
  .field label {
    font-size:.75rem;
  }
  .section-heading {
    flex-wrap:wrap;
    gap:.3rem;
  }
  .entry-detail dl {
    grid-template-columns:1fr;
    gap:.1rem;
  }
  .entry-detail dd {
    margin-bottom:.4rem;
  }
  footer {
    padding:1rem;
  }
  .pagination {
    flex-wrap:wrap;
  }
}
@media(prefers-reduced-motion:reduce) {
  * {
    scroll-behavior:auto!important;
  }
}
"""

VIEW_JS = r"""(function () {
  "use strict";
  const model = JSON.parse(document.getElementById("ctx-view-data").textContent);
  const $ = function (id) { return document.getElementById(id); };
  const text = function (value, fallback) { return typeof value === "string" ? value : (fallback === undefined ? "미기록" : fallback); };
  const node = function (tag, content, className) {
    const element = document.createElement(tag);
    if (content !== undefined) element.textContent = content;
    if (className) element.className = className;
    return element;
  };
  const clear = function (element) { while (element.firstChild) element.removeChild(element.firstChild); };
  const normalized = function (value) { return text(value, "").normalize("NFC").toLocaleLowerCase(); };
  const recordOf = function (entry) { return entry.record && typeof entry.record === "object" && !Array.isArray(entry.record) ? entry.record : {}; };
  const filesOf = function (entry) { const files = recordOf(entry).files; return Array.isArray(files) ? files.filter(function (f) { return typeof f === "string"; }) : []; };
  const entries = (Array.isArray(model.entries) ? model.entries : []).slice().sort(function (a, b) {
    const ta = typeof a.timestampUtc === "number" && Number.isFinite(a.timestampUtc) ? a.timestampUtc : null;
    const tb = typeof b.timestampUtc === "number" && Number.isFinite(b.timestampUtc) ? b.timestampUtc : null;
    if (ta !== tb) return ta === null ? 1 : (tb === null ? -1 : tb - ta);
    const pa = text(a.sourcePath, ""), pb = text(b.sourcePath, "");
    return (pa < pb ? -1 : (pa > pb ? 1 : 0)) || (a.sourceLine - b.sourceLine);
  });
  const documents = Array.isArray(model.documents) ? model.documents : [];
  const byKey = new Map(entries.map(function (entry) { return [entry.key, entry]; }));
  const docsByKey = new Map(documents.map(function (doc) { return [doc.key, doc]; }));
  const typeValues = Array.from(new Set(entries.map(function (entry) { return text(recordOf(entry).type, ""); }).filter(Boolean))).sort();
  const fileValues = Array.from(new Set([].concat.apply([], entries.map(filesOf)))).sort();
  const searchValues = new Map(entries.map(function (entry) {
    const record = recordOf(entry);
    return [entry.key, normalized([text(record.title, ""), text(record.summary, "")].concat(filesOf(entry)).join("\n"))];
  }));
  const labels = {plan:"계획 / MASTER_PLAN", decisions:"결정 / decisions", backlog:"백로그 / backlog", digest:"다이제스트 / timeline digest", completed:"보관된 완료 작업", deprecated:"보관된 결정"};
  const emptyState = function () { return {tab:"overview", sq:"", ss:"all", sp:1, q:"", type:"", from:"", to:"", file:"", entry:"", doc:docsByKey.has("plan") ? "plan" : (documents[0] ? documents[0].key : ""), anchor:"", page:1}; };
  const validDate = function (value) {
    if (!/^\d{4}-\d{2}-\d{2}$/.test(value)) return false;
    const date = new Date(value + "T12:00:00");
    return !Number.isNaN(date.getTime()) && date.getFullYear() === Number(value.slice(0,4)) && date.getMonth() + 1 === Number(value.slice(5,7)) && date.getDate() === Number(value.slice(8,10));
  };
  const localDate = function (seconds) {
    if (typeof seconds !== "number" || !Number.isFinite(seconds)) return null;
    const date = new Date(seconds * 1000);
    if (Number.isNaN(date.getTime())) return null;
    return String(date.getFullYear()).padStart(4,"0") + "-" + String(date.getMonth()+1).padStart(2,"0") + "-" + String(date.getDate()).padStart(2,"0");
  };
  const headings = function (source) {
    const result = [], counts = new Map(); let fence = null;
    text(source, "").split(/\r?\n/).forEach(function (line, index) {
      const marker = line.match(/^\s{0,3}(`{3,}|~{3,})/);
      if (marker) {
        if (!fence) fence = {char:marker[1][0], length:marker[1].length};
        else if (marker[1][0] === fence.char && marker[1].length >= fence.length && !line.slice(marker[0].length).trim()) fence = null;
        return;
      }
      if (fence) return;
      const match = line.match(/^\s{0,3}(#{1,6})\s+(.+)$/);
      if (!match) return;
      const body = match[2].trim();
      if (!body) return;
      let end = body.length;
      while (end > 0 && body[end - 1] === "#") end -= 1;
      const closing = end > 0 && end < body.length && /\s/.test(body[end - 1]);
      const title = closing ? body.slice(0, end).trim() : body;
      const base = normalized(title).replace(/[^\p{L}\p{N}_\-\s]/gu, "").trim().replace(/\s+/g,"-") || "section";
      const count = counts.get(base) || 0; counts.set(base, count + 1);
      result.push({line:index, level:match[1].length, title:title, anchor:base + (count ? "-" + count : "")});
    });
    return result;
  };
  const docHeadings = new Map(documents.map(function (doc) { return [doc.key, headings(doc.text)]; }));
  const anchorExists = function (key, anchor) { return !anchor || (docHeadings.get(key) || []).some(function (h) { return h.anchor === anchor; }); };
  const readHash = function () {
    const defaults = emptyState();
    try {
      const raw = location.hash.slice(1);
      decodeURIComponent(raw);
      const params = new URLSearchParams(raw);
      const tabs = ["overview", "timeline", "documents", "context-search", "handoff"];
      if (tabs.indexOf(params.get("tab")) >= 0) defaults.tab = params.get("tab");
      if (params.has("sq")) defaults.sq = params.get("sq");
      if (["all","documents","logs"].includes(params.get("ss"))) defaults.ss=params.get("ss");
      if (/^[1-9]\d{0,6}$/.test(params.get("sp") || "")) defaults.sp=Number(params.get("sp"));
      if (params.has("q")) defaults.q = params.get("q");
      if (typeValues.indexOf(params.get("type")) >= 0) defaults.type = params.get("type");
      if (fileValues.indexOf(params.get("file")) >= 0) defaults.file = params.get("file");
      if (validDate(params.get("from") || "")) defaults.from = params.get("from");
      if (validDate(params.get("to") || "")) defaults.to = params.get("to");
      if (defaults.from && defaults.to && defaults.from > defaults.to) { defaults.from = ""; defaults.to = ""; }
      if (byKey.has(params.get("entry"))) defaults.entry = params.get("entry");
      if (docsByKey.has(params.get("doc"))) defaults.doc = params.get("doc");
      if (params.has("anchor") && anchorExists(defaults.doc, params.get("anchor"))) defaults.anchor = params.get("anchor");
      if (/^[1-9]\d{0,6}$/.test(params.get("page") || "")) defaults.page = Number(params.get("page"));
      return defaults;
    } catch (_) { return defaults; }
  };
  let state = readHash(), composing = false, filtered = [];
  const writeHash = function (push) {
    const params = new URLSearchParams();
    ["tab", "sq", "ss", "q", "type", "from", "to", "file", "entry", "doc", "anchor"].forEach(function (key) { if (state[key]) params.set(key, state[key]); });
    if (state.sp > 1) params.set("sp", String(state.sp));
    if (state.page > 1) params.set("page", String(state.page));
    const hash = "#" + params.toString();
    if (location.hash !== hash) {
      try { if(push) history.pushState(null, "", hash); else history.replaceState(null, "", hash); } catch (_) { location.hash = hash; }
    }
  };
  const setState = function (changes) { Object.assign(state, changes); render(); writeHash(); };
  const goDocument = function (key, anchor) { setState({tab:"documents", doc:key, anchor:anchor || ""}); };
  const resolvedLink = function (href, sourceDoc) {
    if (/[\u0000-\u0020\u007f]/.test(href)) return null;
    if (/^https?:\/\//i.test(href)) {
      try { const url = new URL(href); return /^(https?:)$/.test(url.protocol) ? {url:url.href} : null; } catch (_) { return null; }
    }
    try {
      const parts = href.split("#");
      if (parts.length > 2) return null;
      const fragment = parts.length === 2 ? decodeURIComponent(parts[1]) : "";
      const path = decodeURIComponent(parts[0]);
      if (/[\u0000-\u001f\u007f]/.test(path + fragment) || /[:?\\]/.test(path) || path[0] === "/") return null;
      let target = sourceDoc;
      if (path) {
        const segments = text(sourceDoc.path, "").split("/").slice(0, -1);
        path.split("/").forEach(function (part) { if (part === "..") { if (!segments.length) throw new Error("Outside document scope"); segments.pop(); } else if (part && part !== ".") segments.push(part); });
        target = documents.find(function (doc) { return doc.path === segments.join("/"); });
      }
      if (!target || target.status !== "present" || !anchorExists(target.key, fragment)) return null;
      return {doc:target.key, anchor:fragment};
    } catch (_) { return null; }
  };
  const inline = function (parent, source, sourceDoc) {
    // Cache failed delimiter searches so unfinished Markdown stays linear in input size.
    let offset = 0, cursor = 0, lineEnd = source.indexOf("\n"), labelEnd = -2, hrefEnd = -2;
    let noLinks = false, noLinkBefore = -1;
    const flush = function (until) { parent.appendChild(document.createTextNode(source.slice(offset, until))); };
    while (cursor < source.length) {
      if (lineEnd >= 0 && cursor > lineEnd) lineEnd = source.indexOf("\n", cursor);
      const boundary = lineEnd < 0 ? source.length : lineEnd;
      if (source[cursor] === "`") {
        const close = source.indexOf("`", cursor + 1);
        if (close > cursor + 1 && close < boundary) {
          flush(cursor); parent.appendChild(node("code", source.slice(cursor + 1, close)));
          cursor = close + 1; offset = cursor; continue;
        }
      }
      const image = source[cursor] === "!" && source[cursor + 1] === "[";
      if (!noLinks && cursor > noLinkBefore && (source[cursor] === "[" || image)) {
        const labelStart = cursor + (image ? 2 : 1);
        if (labelEnd < labelStart) labelEnd = source.indexOf("](", labelStart);
        if (labelEnd < 0) noLinks = true;
        else if (labelEnd >= boundary) noLinkBefore = boundary;
        else {
          if (hrefEnd < labelEnd + 2) hrefEnd = source.indexOf(")", labelEnd + 2);
          if (hrefEnd < 0) noLinks = true;
          else if (hrefEnd >= boundary) noLinkBefore = boundary;
          else {
            flush(cursor);
            const label = source.slice(labelStart, labelEnd), href = source.slice(labelEnd + 2, hrefEnd);
            if (image) parent.appendChild(node("span", "[이미지: " + label + "]", "image-alt"));
            else {
              const target = resolvedLink(href, sourceDoc);
              if (!target) parent.appendChild(document.createTextNode(source.slice(cursor, hrefEnd + 1)));
              else {
                const a = node("a", label);
                if (target.url) { a.href = target.url; a.target = "_blank"; a.rel = "noopener noreferrer"; }
                else { a.href = "#"; a.addEventListener("click", function (event) { event.preventDefault(); goDocument(target.doc, target.anchor); }); }
                parent.appendChild(a);
              }
            }
            cursor = hrefEnd + 1; offset = cursor; continue;
          }
        }
      }
      cursor += 1;
    }
    flush(source.length);
  };
  const markdown = function (target, source, doc, idPrefix, depth) {
    const nesting = depth || 0;
    if (nesting >= 32) {
      target.appendChild(node("pre", text(source, ""), "raw-block"));
      return;
    }
    const lines = text(source, "").split(/\r?\n/), indexed = new Map(headings(source).map(function (h) { return [h.line, h]; }));
    let i = 0;
    const startBlock = function (line) { return /^\s*$|^\s{0,3}(?:#{1,6}\s|`{3,}|~{3,}|>\s?|[-+*]\s|\d+[.)]\s)|^\s*\|/.test(line); };
    while (i < lines.length) {
      const line = lines[i];
      if (!line.trim()) { i += 1; continue; }
      const fence = line.match(/^\s{0,3}(`{3,}|~{3,})/);
      if (fence) {
        const body = []; i += 1;
        while (i < lines.length && !(new RegExp("^\\s{0,3}" + fence[1][0] + "{" + fence[1].length + ",}\\s*$")).test(lines[i])) body.push(lines[i++]);
        if (i < lines.length) i += 1;
        const pre = node("pre"); pre.appendChild(node("code", body.join("\n"))); target.appendChild(pre); continue;
      }
      if (indexed.has(i)) {
        const heading = indexed.get(i), h = node("h" + heading.level);
        h.id = idPrefix + heading.anchor; inline(h, heading.title, doc); target.appendChild(h); i += 1; continue;
      }
      if (/^\s*\|/.test(line)) {
        const body = []; while (i < lines.length && lines[i].trim()) body.push(lines[i++]);
        target.appendChild(node("pre", body.join("\n"), "raw-block")); continue;
      }
      if (/^\s{0,3}>/.test(line)) {
        const body = []; while (i < lines.length && /^\s{0,3}>/.test(lines[i])) body.push(lines[i++].replace(/^\s{0,3}>\s?/, ""));
        const quote = node("blockquote"); markdown(quote, body.join("\n"), doc, idPrefix + "quote-", nesting + 1); target.appendChild(quote); continue;
      }
      const list = line.match(/^\s{0,3}([-+*]|\d+[.)])\s+(.*)$/);
      if (list) {
        const ordered = /^\d/.test(list[1]), container = node(ordered ? "ol" : "ul");
        if (ordered) container.start = parseInt(list[1], 10);
        while (i < lines.length) {
          const item = lines[i].match(/^\s{0,3}([-+*]|\d+[.)])\s+(.*)$/);
          if (!item || /^\d/.test(item[1]) !== ordered) break;
          const li = node("li"), check = item[2].match(/^\[([ xX])\]\s*(.*)$/);
          inline(li, check ? (check[1] === " " ? "☐ " : "☑ ") + check[2] : item[2], doc); container.appendChild(li); i += 1;
        }
        target.appendChild(container); continue;
      }
      const body = [line]; i += 1;
      while (i < lines.length && !startBlock(lines[i])) body.push(lines[i++]);
      const paragraph = node("p"); inline(paragraph, body.join("\n"), doc); target.appendChild(paragraph);
    }
  };
  const sectionText = function (doc, names) {
    if (!doc || doc.status !== "present") return null;
    const hs = headings(doc.text), found = hs.find(function (h) { return h.level === 2 && names.indexOf(h.title.toLocaleLowerCase()) >= 0; });
    if (!found) return null;
    const next = hs.find(function (h) { return h.line > found.line && h.level <= found.level; });
    return text(doc.text, "").split(/\r?\n/).slice(found.line + 1, next ? next.line : undefined).join("\n");
  };
  const showSection = function (id, names) {
    const target = $(id), plan = docsByKey.get("plan"), content = sectionText(plan, names); clear(target);
    if (content === null) target.appendChild(node("p", "해당 섹션 없음 · 전체 계획 문서에서 확인하세요.", "empty-state"));
    else if (!content.trim()) target.appendChild(node("p", "해당 섹션에 기재된 내용 없음", "empty-state"));
    else markdown(target, content, plan, id + "-");
  };
  const entryLabel = function (entry) { const r = recordOf(entry); return text(r.title, "제목 미기록"); };
  const row = function (entry, recent) {
    const r = recordOf(entry), button = node("button", undefined, "entry-row"); button.type = "button";
    button.setAttribute("aria-pressed", String(state.entry === entry.key));
    button.appendChild(node("span", entryLabel(entry), "entry-title"));
    const summary = text(r.summary, "요약 미기록");
    button.appendChild(node("span", summary.length > 180 ? summary.slice(0, 180) + "…" : summary, "entry-summary"));
    button.appendChild(node("span", text(r.createdAt) + " · " + text(r.type) + " · 기록 당시 로그", "entry-meta"));
    button.addEventListener("click", function () { setState({tab:"timeline", entry:entry.key, page:recent ? 1 : state.page}); });
    return button;
  };
  const renderOverview = function () {
    showSection("current-state", ["current state", "현재 상태"]);
    showSection("next-actions", ["next actions", "다음 행동"]);
    const recent = $("recent-entries"); clear(recent);
    entries.slice(0, 5).forEach(function (entry) { recent.appendChild(row(entry, true)); });
    if (!entries.length) recent.appendChild(node("p", "아직 작업 기록이 없습니다.", "empty-state"));
  };
  const renderGit = function () {
    const target = $("git-content"), git = model.git || {}; clear(target);
    if (git.status !== "available") {
      target.appendChild(node("p", git.status === "not_repository" ? "Git 관리 밖 · 생성 시점 Git 정보 없음" : "Git 조회 불가 · 아래 경고에서 원인을 확인하세요.")); return;
    }
    target.appendChild(node("p", "브랜치: " + text(git.branch, "확인 불가 / detached HEAD") + " · HEAD: " + text(git.head, "아직 커밋 없음")));
    const changes = Array.isArray(git.changes) ? git.changes : [];
    const details = node("details"), summary = node("summary", "생성 시점 변경 파일 " + changes.length + "개"); details.appendChild(summary);
    const list = node("ul");
    changes.forEach(function (change) { list.appendChild(node("li", text(change.status, "") + " " + text(change.path) + (typeof change.previousPath === "string" ? " ← " + change.previousPath : ""))); });
    details.appendChild(list); target.appendChild(details);
    target.appendChild(node("p", "로그의 dirty 값은 기록 당시 상태입니다. Git 조회는 작업 완료·현재 브랜치 포함·배포를 증명하지 않습니다.", "source-note"));
  };
  const renderWarnings = function () {
    const warnings = Array.isArray(model.warnings) ? model.warnings : [], box = $("warnings"), list = $("warning-list");
    const details = $("warnings-details"), panel = $("warnings-panel");
    let page = 1;
    box.hidden = warnings.length === 0;
    $("warnings-summary").textContent = "확인이 필요한 내용 · 경고 " + warnings.length + "건";
    const showPage = function () {
      clear(list);
      panel.hidden = !details.open;
      if (!details.open) return;
      const pages = Math.max(1, Math.ceil(warnings.length / 50));
      page = Math.max(1, Math.min(page, pages));
      warnings.slice((page - 1) * 50, page * 50).forEach(function (warning) {
        list.appendChild(node("li", text(warning.message, "알 수 없는 경고") + (typeof warning.source === "string" ? " (" + warning.source + ")" : "")));
      });
      $("warning-page-status").textContent = page + " / " + pages + " 페이지 · 최대 50건";
      $("warning-previous-page").disabled = page <= 1;
      $("warning-next-page").disabled = page >= pages;
    };
    details.addEventListener("toggle", showPage);
    $("warning-previous-page").addEventListener("click", function () { page -= 1; showPage(); });
    $("warning-next-page").addEventListener("click", function () { page += 1; showPage(); });
    showPage();
  };
  const renderDetail = function () {
    const target = $("entry-detail"); clear(target);
    const entry = byKey.get(state.entry);
    if (!entry) { target.appendChild(node("h3", "작업 상세")); target.appendChild(node("p", "목록에서 작업을 선택하세요.", "empty-state")); return; }
    const r = recordOf(entry); target.appendChild(node("h3", entryLabel(entry)));
    target.appendChild(node("p", "기록 당시 로그 · 원문 보고이며 현재 검증 결과가 아닙니다.", "source-note"));
    target.appendChild(node("p", text(r.summary, "요약 미기록")));
    const dl = node("dl");
    const add = function (label, value) { dl.appendChild(node("dt", label)); dl.appendChild(node("dd", value)); };
    add("출처", text(entry.sourcePath) + ":" + entry.sourceLine);
    add("기록 시각", text(r.createdAt) + (entry.timestampUtc === null ? " · 시간대/시각 미확인" : ""));
    add("유형", text(r.type)); add("브랜치", text(r.branch));
    add("조회한 커밋 참조", text(entry.commitObjectRef, text(r.commit)));
    if (typeof r.commit === "string") add("기록된 commit", r.commit);
    if (typeof r.fullCommit === "string") add("기록된 fullCommit", r.fullCommit);
    const statusLabel = entry.commitObjectStatus === "verified" ? "기록의 참조 대상을 Git에서 확인" : (entry.commitObjectStatus === "not_recorded" ? "커밋 미확인" : "이 checkout에서 참조 대상을 확인할 수 없음");
    add("참조 조회", statusLabel);
    add("기록 당시 dirty", typeof r.dirty === "boolean" ? String(r.dirty) : "미기록");
    target.appendChild(dl); target.appendChild(node("h4", "기록된 파일"));
    const files = filesOf(entry), list = node("ul", undefined, "file-list");
    files.forEach(function (file) {
      const li = node("li"), button = node("button", file, "file-button"); button.type = "button";
      button.addEventListener("click", function () { setState({file:file, page:1, tab:"timeline"}); }); li.appendChild(button); list.appendChild(li);
    });
    if (!files.length) target.appendChild(node("p", "파일 미기록", "muted")); else target.appendChild(list);
    const raw = node("details"); raw.appendChild(node("summary", "원문 JSON 보기")); raw.appendChild(node("pre", typeof entry.recordText === "string" ? entry.recordText : JSON.stringify(entry.record, null, 2))); target.appendChild(raw);
  };
  const renderTimeline = function () {
    $("search").value = state.q; $("type-filter").value = state.type; $("date-from").value = state.from;
    $("date-to").value = state.to; $("file-filter").value = state.file;
    const query = normalized(state.q), dateActive = !!(state.from || state.to);
    filtered = entries.filter(function (entry) {
      if (query && searchValues.get(entry.key).indexOf(query) < 0) return false;
      if (state.type && recordOf(entry).type !== state.type) return false;
      if (state.file && filesOf(entry).indexOf(state.file) < 0) return false;
      if (dateActive) {
        const day = localDate(entry.timestampUtc);
        if (!day || (state.from && day < state.from) || (state.to && day > state.to)) return false;
      }
      return true;
    });
    const pages = Math.max(1, Math.ceil(filtered.length / 50)); state.page = Math.min(state.page, pages);
    const visible = filtered.slice((state.page - 1) * 50, state.page * 50), list = $("entry-list"); clear(list);
    visible.forEach(function (entry) { list.appendChild(row(entry, false)); });
    if (!visible.length) list.appendChild(node("p", entries.length ? "조건에 맞는 작업 기록이 없습니다." : "아직 작업 기록이 없습니다.", "empty-state"));
    $("result-count").textContent = "결과 " + filtered.length + "건 / 전체 " + entries.length + "건";
    const unknown = entries.filter(function (entry) { return localDate(entry.timestampUtc) === null; }).length;
    $("unknown-dates").textContent = "시각 미확인 " + unknown + "건" + (dateActive ? " · 날짜 필터에서 제외" : " · 날짜 필터 사용 시 제외");
    $("page-status").textContent = state.page + " / " + pages + " 페이지 · 최대 50건";
    $("previous-page").disabled = state.page <= 1; $("next-page").disabled = state.page >= pages;
    renderDetail();
  };
  const renderDocument = function () {
    $("document-select").value = state.doc;
    const target = $("document-content"), doc = docsByKey.get(state.doc); clear(target);
    if (!doc || doc.status !== "present") { target.appendChild(node("p", "기록 없음 · 이 문서가 아직 없습니다.", "empty-state")); return; }
    target.appendChild(node("p", "문서 기재 · " + text(doc.path), "source-note"));
    markdown(target, doc.text, doc, "doc-" + doc.key + "-");
    if (state.anchor) {
      const heading = $("doc-" + doc.key + "-" + state.anchor);
      if (heading) heading.scrollIntoView({block:"start"});
    }
  };
  // Unified search normalizes lazily and reuses the collected model's ordering.
  const contextFold = value => value.normalize("NFC").replace(/[A-Z]/g, c => c.toLowerCase());
  const contextTerms = query => {
    if (query.length>512 || Array.from(query).length>256 || query.includes("\u0000")) throw Error("검색어는 유효한 UTF-8의 1~256자여야 합니다.");
    try { encodeURIComponent(query); } catch (_) { throw Error("검색어는 유효한 UTF-8의 1~256자여야 합니다."); }
    const terms = contextFold(query).split(/[ \t\r\n\f\v]+/).filter(Boolean);
    if (!terms.length || terms.length > 16) throw Error("검색어를 1~16개 입력하세요. 최대 256자입니다.");
    return Array.from(new Set(terms));
  };
  let contextUnits = null, contextCache = null, contextTimer = null, contextComposing = false;
  const getContextUnits = () => {
    if (contextUnits) return contextUnits;
    const units = documents.filter(doc => doc.status === "present").map(doc => ({ref:"document:"+doc.key, kind:"document", title:doc.path, paths:[doc.path], body:doc.text, path:doc.path, doc}));
    (model.entries || []).forEach(entry => {
      const r=recordOf(entry);
      units.push({ref:"entry:"+entry.key, kind:"work_log", title:text(r.title,""), paths:filesOf(entry), body:text(r.summary,""), path:entry.sourcePath, entry});
    });
    units.forEach((u,i) => { u.order=i; u.foldTitle=u.kind === "work_log" ? contextFold(u.title) : ""; u.foldPaths=u.paths.map(contextFold); u.foldBody=contextFold(u.body); });
    contextUnits=units; return units;
  };
  const contextHits = (query,scope) => {
    if (contextCache && contextCache.query === query && contextCache.scope === scope) return contextCache;
    const terms=contextTerms(query), wanted={all:null,documents:"document",logs:"work_log"}[scope];
    const hits=[];
    getContextUnits().forEach(u => {
      if (wanted && u.kind !== wanted) return;
      if (!terms.every(t => u.foldTitle.includes(t) || u.foldBody.includes(t) || u.foldPaths.some(p=>p.includes(t)))) return;
      const score=terms.reduce((n,t)=>n+4*Number(u.foldTitle.includes(t))+2*Number(u.foldPaths.some(p=>p.includes(t)))+Number(u.foldBody.includes(t)),0);
      hits.push({unit:u,score});
    });
    hits.sort((a,b)=>b.score-a.score || a.unit.order-b.unit.order);
    contextCache={query,scope,terms,hits}; return contextCache;
  };
  const contextSnippet = (value,terms) => {
    const display=value.normalize("NFC"), folded=contextFold(display);
    const positions=terms.map(t=>folded.indexOf(t)).filter(i=>i>=0);
    const position=positions.length ? Math.min.apply(null,positions) : 0;
    let start=position, end;
    for(let count=0; count<40 && start>0; count++) { start--; if(start>0 && /[\uDC00-\uDFFF]/.test(display[start]) && /[\uD800-\uDBFF]/.test(display[start-1])) start--; }
    end=start;
    for(let count=0;count<158 && end<display.length;count++) end+=display.codePointAt(end)>0xffff ? 2 : 1;
    return {snippet:(start ? "…" : "")+display.slice(start,end)+(end<display.length ? "…" : ""), snippetTruncatedStart:start>0, snippetTruncatedEnd:end<display.length};
  };
  const contextResult = (hit,terms) => {
    if (hit.result) return hit.result;
    const u=hit.unit, fields=[];
    if(u.kind === "work_log" && terms.some(t=>u.foldTitle.includes(t))) fields.push("title");
    if(terms.some(t=>u.foldPaths.some(p=>p.includes(t)))) fields.push("path");
    if(terms.some(t=>u.foldBody.includes(t))) fields.push(u.kind === "document" ? "body" : "summary");
    let line=null, value=u.path, field="path";
    if(u.kind === "document") {
      const lines=u.body.split("\n");
      for(let i=0;i<lines.length;i++) {
        const folded=contextFold(lines[i]);
        if(terms.some(t=>folded.includes(t))) { line=i+1; value=lines[i].replace(/\r$/,""); field="body"; break; }
      }
    } else {
      line=u.entry.sourceLine;
      const candidates=[["summary",u.body],["title",u.title]].concat(u.paths.map(p=>["files",p]));
      for(const [name,content] of candidates) {
        const found=content.split("\n").find(part=>{const folded=contextFold(part);return terms.some(t=>folded.includes(t));});
        if(found !== undefined) {value=found;field=name;break;}
      }
    }
    const manifest=(model.sourceManifest || []).find(row=>row.root === "context" && row.path === u.path);
    hit.result = Object.assign({ref:u.ref,kind:u.kind,title:u.title || null,score:hit.score,source:{root:"context",path:u.path,startLine:line,endLine:line,sha256:manifest ? manifest.sha256 : null},matchedFields:fields,snippetField:field}, contextSnippet(value,terms));
    return hit.result;
  };
  const highlight = (target,value,terms) => {
    value=value.normalize("NFC");
    const folded=contextFold(value), ranges=[];
    terms.forEach(term=>{let i=0;while((i=folded.indexOf(term,i))>=0){ranges.push([i,i+term.length]);i+=Math.max(1,term.length);}});
    ranges.sort((a,b)=>a[0]-b[0]); const merged=[];
    ranges.forEach(r=>{const last=merged[merged.length-1];if(last && r[0]<=last[1]) last[1]=Math.max(last[1],r[1]);else merged.push(r.slice());});
    let offset=0;
    merged.forEach(r=>{target.appendChild(document.createTextNode(value.slice(offset,r[0])));target.appendChild(node("mark",value.slice(r[0],r[1])));offset=r[1];});
    target.appendChild(document.createTextNode(value.slice(offset)));
  };
  const goContextResult = (hit,result) => {
    if (contextTimer !== null) { clearTimeout(contextTimer); contextTimer=null; }
    writeHash();
    if(hit.unit.kind === "document") {
      const hs=docHeadings.get(hit.unit.doc.key)||[];
      const before=result.source.startLine === null ? [] : hs.filter(h=>h.line<result.source.startLine);
      Object.assign(state,{tab:"documents",doc:hit.unit.doc.key,anchor:before.length ? before[before.length-1].anchor : ""});
    } else Object.assign(state,{tab:"timeline",q:"",type:"",from:"",to:"",file:"",entry:hit.unit.entry.key,page:1});
    render(); writeHash(true);
  };
  const renderContextSearch = () => {
    $("context-search-query").value=state.sq; $("context-search-scope").value=state.ss;
    const target=$("context-search-results");clear(target);
    if (!state.sq) {
      $("context-search-status").textContent="검색어를 입력하세요. 예: timeout cache";
      $("context-search-page").textContent="";
      $("context-search-previous").disabled=true;$("context-search-next").disabled=true;return;
    }
    let found;
    try {found=contextHits(state.sq,state.ss);} catch(error) {
      $("context-search-status").textContent=error.message; $("context-search-page").textContent="";
      $("context-search-previous").disabled=true;$("context-search-next").disabled=true;return;
    }
    const pages=Math.max(1,Math.ceil(found.hits.length/50));state.sp=Math.min(state.sp,pages);
    found.hits.slice((state.sp-1)*50,state.sp*50).forEach(hit=>{
      const result=contextResult(hit,found.terms), button=node("button",undefined,"context-result");button.type="button";
      const rawTitle=result.title || "제목 미기록";
      const titlePreview=rawTitle.length>160 ? contextSnippet(rawTitle,found.terms).snippet : rawTitle;
      const title=node("strong");highlight(title,titlePreview,found.terms);button.appendChild(title);
      const snippet=node("span");highlight(snippet,result.snippet,found.terms);button.appendChild(snippet);
      button.appendChild(node("span",JSON.stringify(result.source),"source-note"));
      button.addEventListener("click",()=>goContextResult(hit,result));target.appendChild(button);
    });
    if(!found.hits.length) target.appendChild(node("p","일치하는 문서나 작업 기록이 없습니다.","empty-state"));
    $("context-search-status").textContent="결과 "+found.hits.length+"건 · 키워드 AND · 스냅샷 한정 출처";
    $("context-search-page").textContent=state.sp+" / "+pages+" 페이지 · 최대 50건";
    $("context-search-previous").disabled=state.sp<=1;$("context-search-next").disabled=state.sp>=pages;
  };
  const renderHandoff = () => {
    const h=model.handoff || {status:"incomplete",text:""};
    $("handoff-text").value=h.text;$("handoff-text").readOnly=true;$("handoff-copy").disabled=!h.text;
    $("handoff-status").textContent=h.status === "budget_exceeded" ? "기본 예산 초과: "+h.error+" · CLI --max-chars를 조절하세요." : (h.status === "complete" ? "필수 섹션 기재됨" : "필수 섹션 누락/구조 모호")+" · 실행·변경 승인이 아닙니다.";
  };
  const bindContextControls = () => {
    const query=$("context-search-query");
    const submit=()=>{if(contextTimer !== null){clearTimeout(contextTimer);contextTimer=null;}setState({sq:query.value,sp:1});};
    query.addEventListener("compositionstart",()=>{contextComposing=true;if(contextTimer !== null) clearTimeout(contextTimer);contextTimer=null;});
    query.addEventListener("compositionend",()=>{contextComposing=false;submit();});
    query.addEventListener("input",event=>{if(contextComposing || event.isComposing)return;if(contextTimer !== null)clearTimeout(contextTimer);contextTimer=setTimeout(submit,150);});
    query.addEventListener("keydown",event=>{if(event.key === "Enter" && !contextComposing && !event.isComposing){event.preventDefault();submit();}});
    $("context-search-scope").addEventListener("change",()=>{if(contextTimer !== null){clearTimeout(contextTimer);contextTimer=null;}setState({sq:query.value,ss:$("context-search-scope").value,sp:1});});
    $("context-search-previous").addEventListener("click",()=>setState({sp:Math.max(1,state.sp-1)}));
    $("context-search-next").addEventListener("click",()=>setState({sp:state.sp+1}));
    $("handoff-copy").addEventListener("click",()=>{
      const target=$("handoff-text"), fallback=()=>{target.focus();target.select();$("handoff-status").textContent="자동 복사를 사용할 수 없습니다. 선택한 텍스트를 수동 복사하세요 (⌘C / Ctrl+C).";};
      try {if(typeof navigator === "undefined" || !navigator.clipboard || !navigator.clipboard.writeText){fallback();return;}
        Promise.resolve(navigator.clipboard.writeText(target.value)).then(()=>{$("handoff-status").textContent="인수인계 내용을 복사했습니다. 원문·누락 사항을 확인하세요.";},fallback);
      }catch(_){fallback();}
    });
  };

  const render = function () {
    ["overview", "timeline", "documents", "context-search", "handoff"].forEach(function (tab) {
      $("view-" + tab).hidden = state.tab !== tab;
      const button = $("nav-" + tab); if (state.tab === tab) button.setAttribute("aria-current", "page"); else button.removeAttribute("aria-current");
    });
    if (state.tab === "overview") renderOverview();
    if (state.tab === "timeline") renderTimeline();
    if (state.tab === "documents") renderDocument();
    if (state.tab === "context-search") renderContextSearch();
    if (state.tab === "handoff") renderHandoff();
  };
  $("project-name").textContent = text((model.project || {}).name, "Context viewer");
  $("context-path").textContent = "조회 범위: " + text((model.project || {}).contextPath, "") + " · 허용 문서와 활성·보관 작업 기록";
  $("generated-at").textContent = "생성 시각: " + text(model.generatedAt);
  const updateAge = function () {
    const generated = Date.parse(model.generatedAt), elapsed = Math.max(0, Date.now() - generated);
    $("snapshot-age").textContent = Number.isFinite(generated) ? "생성 후 약 " + Math.floor(elapsed / 60000) + "분 경과 · 원본 변경 여부는 감지하지 않습니다." : "생성 시각 확인 불가";
  };
  updateAge(); setInterval(updateAge, 60000);
  const addOptions = function (target, values) { values.forEach(function (value) { const option = node("option", value); option.value = value; target.appendChild(option); }); };
  addOptions($("type-filter"), typeValues); addOptions($("file-filter"), fileValues);
  documents.forEach(function (doc) { const option = node("option", (labels[doc.key] || doc.key) + (doc.status === "present" ? "" : " · 기록 없음")); option.value = doc.key; $("document-select").appendChild(option); });
  ["overview", "timeline", "documents", "context-search", "handoff"].forEach(function (tab) { $("nav-" + tab).addEventListener("click", function () { setState({tab:tab}); }); });
  ["open-plan-current", "open-plan-next"].forEach(function (id) { $(id).addEventListener("click", function () { goDocument("plan", ""); }); });
  $("search").addEventListener("compositionstart", function () { composing = true; });
  $("search").addEventListener("compositionend", function () { composing = false; setState({q:$("search").value, page:1}); });
  $("search").addEventListener("input", function (event) { if (!composing && !event.isComposing) setState({q:$("search").value, page:1}); });
  [["type-filter", "type"], ["file-filter", "file"], ["date-from", "from"], ["date-to", "to"]].forEach(function (pair) {
    $(pair[0]).addEventListener("change", function () { const changes = {page:1}; changes[pair[1]] = $(pair[0]).value; setState(changes); });
  });
  $("clear-filters").addEventListener("click", function () { setState({q:"", type:"", from:"", to:"", file:"", entry:"", page:1}); });
  $("previous-page").addEventListener("click", function () { setState({page:Math.max(1, state.page - 1)}); });
  $("next-page").addEventListener("click", function () { setState({page:state.page + 1}); });
  $("document-select").addEventListener("change", function () { setState({doc:$("document-select").value, anchor:""}); });
  const restoreHash = function () {
    if (contextTimer !== null) { clearTimeout(contextTimer); contextTimer=null; }
    state=readHash(); render();
  };
  window.addEventListener("hashchange", restoreHash);
  $("skip-main").addEventListener("click", function (event) { event.preventDefault(); $("main-content").focus(); });
  window.addEventListener("popstate", restoreHash);
  bindContextControls();
  renderGit(); renderWarnings(); render();
}());
"""

VIEW_HTML = r"""<!-- ctx-kit-viewer:1 -->
<!doctype html>
<html lang="ko">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="__CSP__">
<title>ctx · Local Context Viewer</title>
<style>__CSS__</style>
</head>
<body>
<a id="skip-main" class="skip-link" href="#main-content">본문으로 이동</a>
<header>
<div class="eyebrow">CTX / LOCAL CONTEXT</div>
<h1 id="project-name">로컬 컨텍스트</h1>
<p>생성 시점의 스냅샷 · <span id="generated-at"></span></p>
<p id="snapshot-age"></p>
<p id="context-path"></p>
<p>갱신: <code>bash ctx.sh view</code> 또는 <code>bash scripts/ctx.sh view</code>를 다시 실행하세요. 브라우저 새로고침만으로 원본이 갱신되지는 않습니다.</p>
</header>
<div class="layout">
<nav aria-label="컨텍스트 탐색">
<button id="nav-overview" type="button" aria-current="page">개요</button>
<button id="nav-timeline" type="button">작업 기록</button>
<button id="nav-documents" type="button">문서</button>
<button id="nav-context-search" type="button">통합 검색</button>
<button id="nav-handoff" type="button">인수인계</button>
</nav>
<main id="main-content" tabindex="-1">
<aside id="warnings" class="warning-box" aria-label="수집 경고" hidden>
<details id="warnings-details"><summary id="warnings-summary">확인이 필요한 내용</summary>
<div id="warnings-panel" hidden><ul id="warning-list"></ul>
<div class="pagination"><button id="warning-previous-page" type="button">이전 경고</button><span id="warning-page-status"></span><button id="warning-next-page" type="button">다음 경고</button></div></div>
</details>
</aside>
<section id="view-overview" aria-labelledby="overview-heading">
<h2 id="overview-heading">현재 컨텍스트</h2>
<p class="source-note">문서 기재와 기록 당시 로그, 생성 시점 Git 조회를 출처별로 표시합니다.</p>
<div class="overview-grid">
<section class="overview-section"><div class="section-heading"><h3>현재 상태</h3><button id="open-plan-current" type="button">전체 계획 문서</button></div><p class="source-note">문서 기재 · MASTER_PLAN</p><div id="current-state" class="document-body"></div></section>
<section class="overview-section"><div class="section-heading"><h3>다음 행동</h3><button id="open-plan-next" type="button">전체 계획 문서</button></div><p class="source-note">문서 기재 · 체크 표시는 원문을 따릅니다.</p><div id="next-actions" class="document-body"></div></section>
</div>
<section class="git-snapshot" aria-labelledby="git-heading"><h3 id="git-heading">생성 시점 Git 조회</h3><div id="git-content"></div></section>
<section aria-labelledby="recent-heading"><h3 id="recent-heading">최근 작업 5건</h3><div id="recent-entries" class="recent-list"></div></section>
</section>
<section id="view-timeline" aria-labelledby="timeline-heading" hidden>
<h2 id="timeline-heading">작업 기록</h2>
<p class="source-note">활성·보관 기록을 모두 표시합니다. 같은 내용의 기록도 별개로 보존합니다.</p>
<div class="filters">
<div class="field search-field"><label for="search">제목·요약·파일명 검색</label><input id="search" type="search" autocomplete="off" placeholder="검색어 입력"></div>
<div class="field"><label for="type-filter">유형</label><select id="type-filter"><option value="">모든 유형</option></select></div>
<div class="field"><label for="date-from">시작일 · 브라우저 현지 날짜</label><input id="date-from" type="date"></div>
<div class="field"><label for="date-to">종료일 · 브라우저 현지 날짜</label><input id="date-to" type="date"></div>
<div class="field file-field"><label for="file-filter">정확한 파일 경로 · 원문 문자열 기준</label><select id="file-filter"><option value="">모든 파일</option></select></div>
<div class="reset-field"><button id="clear-filters" type="button">필터 해제</button></div>
</div>
<div class="filter-meta"><span id="result-count" role="status" aria-live="polite"></span><span id="unknown-dates"></span></div>
<div class="timeline-grid"><div><div id="entry-list" class="entry-list" aria-label="작업 목록"></div><div class="pagination"><button id="previous-page" type="button">이전</button><span id="page-status"></span><button id="next-page" type="button">다음</button></div></div><section id="entry-detail" class="entry-detail" aria-label="선택한 작업 상세"></section></div>
</section>
<section id="view-documents" aria-labelledby="documents-heading" hidden>
<h2 id="documents-heading">문서</h2>
<p class="source-note">문서 기재 · 내용과 완료 여부를 자동 판정하지 않습니다. 지원하지 않는 문법은 원문으로 표시합니다.</p>
<div class="document-toolbar field"><label for="document-select">열람할 문서</label><select id="document-select"></select></div>
<article id="document-content" class="document-body" aria-label="문서 원문"></article>
</section>
<section id="view-context-search" aria-labelledby="context-search-heading" hidden>
<h2 id="context-search-heading">통합 검색</h2>
<p>문서 본문·경로와 작업 기록의 제목·요약·파일을 검색합니다. 공백으로 나눈 키워드를 모두 포함하는 문서나 기록을 찾습니다.</p>
<div class="filters"><div class="field search-field"><label for="context-search-query">검색어 · 최대 256자 / 16개</label><input id="context-search-query" type="search" autocomplete="off" placeholder="예: timeout cache"></div>
<div class="field"><label for="context-search-scope">범위</label><select id="context-search-scope"><option value="all">문서와 작업 기록</option><option value="documents">문서</option><option value="logs">작업 기록</option></select></div></div>
<p id="context-search-status" role="status" aria-live="polite"></p><div id="context-search-results" class="entry-list"></div>
<div class="pagination"><button id="context-search-previous" type="button">이전</button><span id="context-search-page"></span><button id="context-search-next" type="button">다음</button></div>
</section>
<section id="view-handoff" aria-labelledby="handoff-heading" hidden>
<h2 id="handoff-heading">근거 있는 인수인계</h2>
<p>명시된 계획 섹션과 최대 5개 기록을 생성 시점 기준으로 인용합니다. 기록은 현재 테스트 성공·변경·커밋·배포 승인을 부여하지 않습니다. 미기록은 해당 사항이 없다는 뜻이 아닙니다.</p>
<p id="handoff-status" role="status" aria-live="polite"></p><button id="handoff-copy" type="button">인수인계 복사</button>
<div class="field"><label for="handoff-text">인수인계 원문 · 기본 12,000자 예산</label><textarea id="handoff-text" readonly rows="24" spellcheck="false"></textarea></div>
</section>
<noscript>이 오프라인 뷰어의 열람·검색에는 JavaScript가 필요합니다. 원본 Markdown과 JSONL은 변경되지 않습니다.</noscript>
</main>
</div>
<footer>로컬 오프라인 HTML · 문서와 로그 원문이 포함됩니다. 공유 전 내용을 검토하세요. 외부 링크는 직접 눌렀을 때만 열립니다.</footer>
<script id="ctx-view-data" type="application/json">__DATA__</script>
<script>__JS__</script>
</body>
</html>
"""

def render_view_html(model):
    """Build one inert-data, offline HTML document from a collected model."""
    payload = json.dumps(model, ensure_ascii=True, allow_nan=False, separators=(",", ":"))
    for character, escaped in (("<", "\\u003c"), (">", "\\u003e"), ("&", "\\u0026"),
                               ("\u2028", "\\u2028"), ("\u2029", "\\u2029")):
        payload = payload.replace(character, escaped)
    def digest(content):
        return base64.b64encode(hashlib.sha256(content.encode("utf-8")).digest()).decode("ascii")
    csp = ("default-src 'none'; connect-src 'none'; img-src 'none'; object-src 'none'; "
           "base-uri 'none'; form-action 'none'; script-src 'sha256-" + digest(VIEW_JS) +
           "'; style-src 'sha256-" + digest(VIEW_CSS) + "'")
    # Substitute trusted constants before inserting the untrusted JSON last.
    return (VIEW_HTML.replace("__CSP__", csp).replace("__CSS__", VIEW_CSS)
            .replace("__JS__", VIEW_JS).replace("__DATA__", payload))


"""Embedded viewer output and browser helpers; Python 3.7 standard library."""

import hashlib
import os
import stat
from pathlib import Path
import webbrowser
import tempfile


VIEW_MARKER = b"<!-- ctx-kit-viewer:1 -->"


def _view_stat_signature(info):
    return (info.st_dev, info.st_ino, info.st_mode, info.st_nlink, info.st_size,
            info.st_mtime_ns, info.st_ctime_ns)


def _view_existing_output(path):
    try:
        before = os.lstat(path)
    except FileNotFoundError:
        return None
    if not stat.S_ISREG(before.st_mode):
        raise ValueError("Viewer output must be a regular file, not a symlink or other file type: " + path)
    if before.st_nlink != 1:
        raise ValueError("Refusing to replace hardlinked viewer output: " + path)
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    descriptor = os.open(path, flags)
    with os.fdopen(descriptor, "rb") as stream:
        opened = os.fstat(stream.fileno())
        if _view_stat_signature(opened) != _view_stat_signature(before):
            raise ValueError("Viewer output changed during inspection; preserving it: " + path)
        if stream.readline(len(VIEW_MARKER) + 3).rstrip(b"\r\n") != VIEW_MARKER:
            raise ValueError("Refusing to overwrite HTML without the ctx-kit viewer marker; choose another --output path: " + path)
        stream.seek(0)
        digest = hashlib.sha256()
        while True:
            chunk = stream.read(65536)
            if not chunk:
                break
            digest.update(chunk)
        if (_view_stat_signature(os.fstat(stream.fileno())) != _view_stat_signature(before)
                or _view_stat_signature(os.lstat(path)) != _view_stat_signature(before)):
            raise ValueError("Viewer output changed during inspection; preserving it: " + path)
    return (_view_stat_signature(before), digest.digest())


def validate_view_output(output_path, project_root, protected_inputs=()):
    """Validate without writing; return an absolute path, retaining safe aliases."""
    root = os.path.realpath(os.path.abspath(os.fspath(project_root)))
    supplied = os.fspath(output_path)
    if not supplied or not supplied.endswith(".html"):
        raise ValueError("Viewer --output must have the .html extension")
    path = os.path.abspath(supplied if os.path.isabs(supplied) else os.path.join(root, supplied))
    actual = os.path.realpath(path)
    try:
        inside = os.path.commonpath([root, actual]) == root
    except ValueError:
        inside = False
    if not inside or actual == root:
        raise ValueError("Viewer --output must remain inside the project: " + path)
    existing = _view_existing_output(path)
    identity = existing[0][:2] if existing is not None else None
    for protected in protected_inputs:
        protected = os.fspath(protected)
        if os.path.realpath(protected) == actual:
            raise ValueError("Viewer output conflicts with a protected input: " + path)
        if identity is not None:
            try:
                item = os.stat(protected)
            except FileNotFoundError:
                continue
            if (item.st_dev, item.st_ino) == identity:
                raise ValueError("Viewer output shares an inode with a protected input: " + path)
    return path


def _view_parent_signature(path, project_root):
    root = os.path.abspath(os.fspath(project_root))
    directory = os.path.dirname(path)
    result = []
    while True:
        try:
            info = os.lstat(directory)
        except FileNotFoundError:
            pass
        else:
            # Creation of the temporary file changes parent times, not its identity.
            followed = os.stat(directory)
            result.append((directory, info.st_dev, info.st_ino, info.st_mode,
                           followed.st_dev, followed.st_ino, followed.st_mode,
                           os.readlink(directory) if stat.S_ISLNK(info.st_mode) else None))
        if directory == root:
            break
        parent = os.path.dirname(directory)
        if parent == directory:
            break
        directory = parent
    return tuple(result)


def write_view_html(output_path, html_text, project_root, protected_inputs):
    """Publish one complete snapshot while preserving an existing safe output."""
    if not isinstance(html_text, str) or not html_text.startswith(VIEW_MARKER.decode("ascii") + "\n"):
        raise ValueError("Viewer HTML is missing its generated-file marker")
    path = validate_view_output(output_path, project_root, protected_inputs)
    actual = os.path.realpath(path)
    original = _view_existing_output(path)
    parents_before = _view_parent_signature(path, project_root)
    directory = os.path.dirname(path)
    descriptor = None
    temporary = None
    try:
        os.makedirs(directory, exist_ok=True)
        parents = _view_parent_signature(path, project_root)
        if any(item not in parents for item in parents_before):
            raise ValueError("Viewer output parent changed during generation; preserving output: " + path)
        validate_view_output(path, project_root, protected_inputs)
        if os.path.realpath(path) != actual or _view_existing_output(path) != original:
            raise ValueError("Viewer output changed during generation; preserving it: " + path)
        descriptor, temporary = tempfile.mkstemp(prefix=".ctx-view-", suffix=".tmp", dir=directory)
        with os.fdopen(descriptor, "w", encoding="utf-8", newline="\n") as stream:
            descriptor = None
            stream.write(html_text)
            stream.flush()
            mode = stat.S_IMODE(original[0][2]) if original is not None else 0o600
            os.chmod(temporary, mode)
            os.fsync(stream.fileno())
        validate_view_output(path, project_root, protected_inputs)
        if (os.path.realpath(path) != actual
                or _view_parent_signature(path, project_root) != parents
                or _view_existing_output(path) != original):
            raise ValueError("Viewer output changed during generation; preserving it: " + path)
        os.replace(temporary, path)
        temporary = None
        try:
            if os.name != "nt":
                directory_fd = os.open(directory, os.O_RDONLY)
                try:
                    os.fsync(directory_fd)
                finally:
                    os.close(directory_fd)
        except OSError as error:
            raise OSError("Viewer saved at " + path + ", but directory sync failed: " + str(error)) from error
    finally:
        if descriptor is not None:
            os.close(descriptor)
        if temporary is not None:
            try:
                os.unlink(temporary)
            except FileNotFoundError:
                pass


def open_view(output_path):
    """Open the generated file URI using Python's system browser selection."""
    path = os.path.abspath(os.fspath(output_path))
    try:
        opened = webbrowser.open(Path(path).as_uri(), new=2)
    except (OSError, webbrowser.Error) as error:
        raise OSError("Viewer HTML was saved at " + path + "; browser launch failed: " + str(error)) from error
    if not opened:
        raise OSError("Viewer HTML was saved at " + path + "; browser launch failed; open the file manually")
    return True

# CTX_VIEW_IMPLEMENTATION_END

def run_view():
    project_root = os.environ["CTX_VIEW_PROJECT"]
    context_dir = os.environ["CTX_STORAGE_DIR"]
    config_path = os.environ["CTX_VIEW_CONFIG"]
    # The default output stays beside the context; --output stays inside this checkout.
    output_root = project_root if os.environ["CTX_VIEW_OUTPUT"] else _view_context_root(project_root)
    output_path = os.environ["CTX_VIEW_OUTPUT"] or os.path.join(context_dir, "generated", "view.html")
    if not os.path.isabs(output_path):
        output_path = os.path.join(project_root, output_path)
    output_path = os.path.abspath(output_path)
    validate_view_output(output_path, output_root, [config_path, os.environ["CTX_VIEW_SCRIPT"]])
    initial_output = _view_existing_output(output_path)
    initial_realpath = os.path.realpath(output_path)
    initial_parents = _view_parent_signature(output_path, output_root)
    snapshot = collect_snapshot(project_root, context_dir, config_path, output_path, include_plan_record=True)
    git_snapshot = collect_git_snapshot(project_root, snapshot["excludedPaths"], snapshot["commitRefs"])
    measure_plan_age(snapshot, _view_git_query(project_root), git_snapshot["head"])
    generated_at = _view_now()
    model = build_view_model(snapshot, git_snapshot, generated_at)
    handoff = build_handoff(snapshot, git_snapshot, {"query": None, "limit": 5})
    try:
        packet, text = fit_handoff(handoff, "markdown", 12000)
        model["handoff"] = {"status": packet["status"], "text": text, "maxChars": 12000}
    except HandoffBudgetError as error:
        model["handoff"] = {"status": "budget_exceeded", "text": "", "error": str(error), "maxChars": 12000}
    html_text = render_view_html(model)
    validate_view_output(output_path, output_root, snapshot["protectedInputs"])
    current_parents = _view_parent_signature(output_path, output_root)
    if (os.path.realpath(output_path) != initial_realpath
            or _view_existing_output(output_path) != initial_output
            or any(parent not in current_parents for parent in initial_parents)):
        raise ValueError("Viewer output changed during generation; preserving it: " + output_path)
    write_view_html(output_path, html_text, output_root, snapshot["protectedInputs"])
    print("Generated context snapshot: {}".format(output_path))
    print("Snapshot only: regenerate to refresh. Full logs are included; review before sharing.")
    if os.environ["CTX_VIEW_OPEN"] == "1":
        try:
            opened = open_view(output_path)
            if not opened:
                raise OSError("the browser launcher reported failure")
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            print("Error: HTML was generated at {}, but opening the browser failed: {}".format(
                output_path, error), file=sys.stderr)
            sys.exit(1)

if os.environ["CTX_READER_ACTION"] == "view":
    run_view()
else:
    try:
        if os.environ["CTX_READER_ACTION"] == "session":
            run_session()
        elif os.environ["CTX_READER_ACTION"] == "record-plan":
            record_plan(os.environ["CTX_VIEW_PROJECT"], os.environ["CTX_STORAGE_DIR"], os.environ["CTX_VIEW_CONFIG"])
        else:
            run_context_command()
    except (OSError, ValueError, RecursionError, subprocess.TimeoutExpired) as error:
        print("Error: " + safe_output_text(str(error)), file=sys.stderr)
        sys.exit(1)
PYEOF
}

# ── session ────────────────────────────────────────────
cmd_session() {
  case "${1:-status}" in
    start) cmd_session_start "${@:2}" ;;
    install|uninstall|status) _manage_session_hooks "${1:-status}" "${@:2}" ;;
    --help|-h) _session_usage ;;
    *) _session_usage >&2; return 1 ;;
  esac
}

_session_usage() {
  echo "Usage: bash ctx.sh session [install|uninstall|status] [claude] [codex] [antigravity]"
  echo "       bash ctx.sh session start [--hook [antigravity]]"
  echo "Give agents a compact handoff when a session starts."
  echo "Claude and Codex also receive it after resume, clear and compaction."
  echo "  install    Add a SessionStart hook to .claude/settings.json, .codex/hooks.json"
  echo "             and .agents/hooks.json (Antigravity)"
  echo "             Default: those agents enabled in ctx.config.json"
  echo "  start      Print the handoff; --hook reads and writes agent hook JSON"
}

cmd_session_start() {
  local output="" hook=default
  local message="ctx-kit context is unavailable. Run its status command in the project root for details."
  case "$#:$*" in
    0:) _session_context ""; return ;;
    1:--hook) ;;
    "2:--hook antigravity") hook=antigravity ;;
    1:--help|1:-h) _session_usage; return 0 ;;
    *) _session_usage >&2; return 1 ;;
  esac
  # A problem here must never stop an agent session, so report it as context.
  _use_session_checkout || true
  if [ -f "$CONFIG" ] && ! output=$(_session_context "$hook"); then
    if [ "$hook" = antigravity ]; then
      output='{"injectSteps": [{"systemMessage": {"systemMessage": "'"$message"'"}}]}'
    else
      output='{"hookSpecificOutput": {"hookEventName": "SessionStart", "additionalContext": "'"$message"'"}}'
    fi
  fi
  # Antigravity treats empty output as invalid JSON.
  if [ -z "$output" ] && [ "$hook" = antigravity ]; then
    output='{}'
  fi
  [ -z "$output" ] || printf '%s\n' "$output"
}

# Some apps run worktree session hooks in the main checkout and pass the session
# directory on stdin. Follow it only to another checkout of the same repository.
_use_session_checkout() {
  local script="${SCRIPT_PATH#$PROJECT_ROOT/}" checkout
  checkout=$(ctx_python -c '
import json, os, subprocess, sys

project, script = sys.argv[1:]
sys.stdout.reconfigure(newline="\n")

def git(directory, option):
    result = subprocess.run(["git", "-C", directory, "rev-parse", option],
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=5)
    if result.returncode:
        raise ValueError("not a Git checkout")
    return os.path.realpath(os.path.join(directory, os.fsdecode(result.stdout).rstrip("\r\n")))

try:
    event = json.loads(sys.stdin.buffer.read(1 << 20))
    cwd = event.get("cwd") if isinstance(event, dict) else None
    if isinstance(cwd, str) and os.path.isdir(cwd):
        own, current = git(project, "--show-toplevel"), git(cwd, "--show-toplevel")
        if own != current and git(project, "--git-common-dir") == git(cwd, "--git-common-dir"):
            target = os.path.normpath(os.path.join(current, os.path.relpath(os.path.realpath(project), own)))
            if all(os.path.isfile(os.path.join(target, name)) for name in ("ctx.config.json", script)):
                print(target.replace(os.sep, "/"))
except (OSError, ValueError, RecursionError, subprocess.TimeoutExpired):
    pass
' "$(py_path "$PROJECT_ROOT")" "$script") || return $?
  [ -n "$checkout" ] || return 0
  PROJECT_ROOT="$checkout"
  CONFIG="$checkout/ctx.config.json"
  SCRIPT_PATH="$checkout/$script"
}

_session_context() {
  local hook="$1" rules="" agents source name path enabled
  resolve_view_context >&2 || return $?
  # Teammates and fresh clones may have the hook without any local context.
  if [ -n "$hook" ] && [ ! -d "$CONTEXT_DIR" ]; then
    return 0
  fi
  source=$(get_source) || return $?
  if [ "$CONTEXT_STATE" = shared ]; then
    agents=$(get_agents) || return $?
    while IFS="|" read -r name path enabled; do
      if [ "$enabled" = True ] && [ -L "$PROJECT_ROOT/$path" ] && [ ! -e "$PROJECT_ROOT/$path" ]; then
        rules=blocked
      fi
    done <<< "$agents"
    if [ -n "$rules" ] && _link_shared_context >&2; then
      rules=repaired
    fi
  fi
  CTX_VIEW_PROJECT="$(py_path "$PROJECT_ROOT")" CTX_VIEW_CONFIG="$(py_path "$CONFIG")" \
    CTX_VIEW_SCRIPT="$(py_path "$SCRIPT_PATH")" CTX_READER_ACTION=session CTX_SESSION_HOOK="$hook" \
    CTX_SESSION_COMMAND="bash ${SCRIPT_PATH#$PROJECT_ROOT/}" CTX_SESSION_RULES="$rules" \
    CTX_SESSION_RULES_PATH="$(py_path "$CONTEXT_ROOT/$source")" context_reader_python
}

_manage_session_hooks() {
  require_config
  ctx_python - "$(py_path "$PROJECT_ROOT")" "$(py_path "$CONFIG")" "${SCRIPT_PATH#$PROJECT_ROOT/}" "$@" <<'PYEOF'
import json
import os
import re
import shlex
import stat
import subprocess
import sys
import tempfile

project, config_path, script, mode = sys.argv[1:5]
requested = [name.lower() for name in sys.argv[5:]]
FILES = {"claude": ".claude/settings.json", "codex": ".codex/hooks.json", "antigravity": ".agents/hooks.json"}
NAMED_HOOK = "ctx-kit"
OWN_COMMAND = re.compile(r"ctx\.sh\S* session start --hook")
sys.stdout.reconfigure(newline="\n")


def hook_command(agent):
    result = subprocess.run(["git", "-C", project, "rev-parse", "--show-prefix"],
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    prefix = os.fsdecode(result.stdout).rstrip("\r\n") if not result.returncode else ""
    path = '"$r"/' + shlex.quote(prefix + script)
    # Sessions can start in a subdirectory. Checkouts without ctx-kit stay silent.
    root = "r=$(git rev-parse --show-toplevel 2>/dev/null) || r="
    if agent == "antigravity":
        return (root + ".; if [ -f " + path + " ]; then bash " + path
                + " session start --hook antigravity; else echo '{}'; fi")
    return root + "${CLAUDE_PROJECT_DIR:-.}; [ ! -f " + path + " ] || bash " + path + " session start --hook"


def handler(agent):
    value = {"type": "command", "command": hook_command(agent), "timeout": 20}
    if agent == "codex":
        # Non-English plans exceed the 2500-token default sooner.
        value["additionalContextLimit"] = 5000
    return value


def entry(agent):
    if agent == "antigravity":
        return {"SessionStart": [handler(agent)]}
    return {"matcher": "startup|resume|clear|compact", "hooks": [handler(agent)]}


def load(agent):
    path = os.path.join(project, *FILES[agent].split("/"))
    try:
        info = os.lstat(path)
    except FileNotFoundError:
        return path, None, {}
    if not stat.S_ISREG(info.st_mode):
        raise ValueError(FILES[agent] + " is not a regular file; edit its target yourself")
    try:
        with open(path, encoding="utf-8") as stream:
            data = json.load(stream)
    except (ValueError, RecursionError) as error:
        raise ValueError("{} is not valid JSON: {}".format(FILES[agent], error)) from error
    if agent == "antigravity":
        if not isinstance(data, dict):
            raise ValueError(FILES[agent] + " has an unexpected hooks structure; leaving it unchanged")
        if NAMED_HOOK in data and not own_entries(agent, data):
            raise ValueError('{} already has an unrelated "{}" hook; rename it first'.format(FILES[agent], NAMED_HOOK))
        return path, stat.S_IMODE(info.st_mode), data
    hooks = data.get("hooks", {}) if isinstance(data, dict) else None
    groups = hooks.get("SessionStart", []) if isinstance(hooks, dict) else None
    if not isinstance(groups, list) or any(
            not isinstance(item, dict) or not isinstance(item.get("hooks", []), list) for item in groups):
        raise ValueError(FILES[agent] + " has an unexpected hooks structure; leaving it unchanged")
    return path, stat.S_IMODE(info.st_mode), data


def is_own(item):
    return isinstance(item, dict) and isinstance(item.get("command"), str) and bool(OWN_COMMAND.search(item["command"]))


def own_entries(agent, data):
    if agent == "antigravity":
        named = data.get(NAMED_HOOK)
        handlers = named.get("SessionStart") if isinstance(named, dict) else None
        return [named] if isinstance(handlers, list) and any(map(is_own, handlers)) else []
    return [item for item in data.get("hooks", {}).get("SessionStart", []) if any(map(is_own, item.get("hooks", [])))]


def without_own(agent, data):
    data = json.loads(json.dumps(data))
    if not own_entries(agent, data):
        return data
    if agent == "antigravity":
        del data[NAMED_HOOK]
        return data
    groups = []
    for item in data["hooks"]["SessionStart"]:
        kept = [entry for entry in item.get("hooks", []) if not is_own(entry)]
        if kept or not item.get("hooks"):
            groups.append(dict(item, hooks=kept) if "hooks" in item else item)
    data["hooks"]["SessionStart"] = groups
    if not groups:
        del data["hooks"]["SessionStart"]
    if not data["hooks"]:
        del data["hooks"]
    return data


def with_own(agent, data):
    data = without_own(agent, data)
    if agent == "antigravity":
        data[NAMED_HOOK] = entry(agent)
    else:
        data.setdefault("hooks", {}).setdefault("SessionStart", []).append(entry(agent))
    return data


def hook_state(agent, current):
    if not current:
        return "Not installed"
    if current == [entry(agent)]:
        return "Installed"
    if agent == "antigravity" and current[0].get("enabled") is False:
        return "Installed, disabled (run session install to enable)"
    return "Installed, outdated (run session install)"


def write(path, file_mode, data):
    directory = os.path.dirname(path)
    os.makedirs(directory, exist_ok=True)
    descriptor, temporary = tempfile.mkstemp(prefix=".ctx-write-", dir=directory)
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8", newline="\n") as stream:
            json.dump(data, stream, ensure_ascii=False, indent=2)
            stream.write("\n")
            stream.flush()
            os.chmod(temporary, 0o644 if file_mode is None else file_mode)
            os.fsync(stream.fileno())
        os.replace(temporary, path)
    except BaseException:
        os.unlink(temporary)
        raise


try:
    unknown = [name for name in requested if name not in FILES]
    if "cursor" in unknown:
        raise ValueError("Cursor loads the Claude hook from .claude/settings.json; use: session install claude")
    if unknown:
        raise ValueError("Unsupported agent: {}. Choose claude, codex or antigravity.".format(", ".join(unknown)))
    agents = [name for name in FILES if name in requested]
    if not agents:
        agents = list(FILES)
        if mode == "install":
            with open(config_path, encoding="utf-8") as stream:
                enabled = {str(row["name"]).lower() for row in json.load(stream)["agent_rules"]
                           if str(row["enabled"]).lower() == "true"}
            agents = [name for name in FILES if name in enabled]
            if not agents:
                raise ValueError("No supported agent is enabled; name one, for example: session install claude")
    # Read and validate every file before changing any of them.
    loaded = [(agent,) + load(agent) for agent in agents]
    for agent, path, file_mode, data in loaded:
        current = own_entries(agent, data)
        if mode == "status":
            print("  {}: {} ({})".format(agent, hook_state(agent, current), FILES[agent]))
        elif mode == "install":
            if current == [entry(agent)]:
                print("  {}: already installed ({})".format(agent, FILES[agent]))
                continue
            write(path, file_mode, with_own(agent, data))
            print("  {}: installed ({})".format(agent, FILES[agent]))
        elif current:
            data = without_own(agent, data)
            if data:
                write(path, file_mode, data)
            else:
                os.unlink(path)
            print("  {}: removed ({})".format(agent, FILES[agent]))
        else:
            print("  {}: not installed".format(agent))
    if mode == "install":
        print("Start a new session to use it. Commit these files to cover new worktrees.")
        if "codex" in agents:
            print("Codex skips new or changed hooks until you trust them with /hooks.")
        if "antigravity" in agents:
            print("The Antigravity app runs project hooks only after you trust the folder.")
except (OSError, ValueError, KeyError, TypeError) as error:
    print("Error: {}".format(error), file=sys.stderr)
    sys.exit(1)
PYEOF
}

# ── version ────────────────────────────────────────────
cmd_version() {
  echo "ctx v${VERSION}"
}

# ── main ───────────────────────────────────────────────
case "${1:-help}" in
  init)    cmd_init "${@:2}" ;;
  status)  cmd_status ;;
  sync)    cmd_sync ;;
  export)  cmd_export "${@:2}" ;;
  list)    cmd_list ;;
  enable)  cmd_enable "$2" ;;
  disable) cmd_disable "$2" ;;
  generate) cmd_generate "$2" ;;
  log|record) cmd_log "${@:2}" ;;
  timeline) cmd_timeline "${@:2}" ;;
  view)     cmd_view "${@:2}" ;;
  plan)     cmd_plan "${@:2}" ;;
  search|handoff|doctor) cmd_context_read "${@:1}" ;;
  backfill) cmd_backfill "${@:2}" ;;
  archive)  cmd_archive "${@:2}" ;;
  hook)     cmd_hook "${@:2}" ;;
  session)  cmd_session "${@:2}" ;;
  _hook_run_pre_commit) _hook_run_pre_commit ;;
  _hook_run_post_commit) _hook_run_post_commit "${2:-}" ;;
  version) cmd_version ;;
  help|--help|-h) cmd_help ;;
  *) echo "Unknown command: $1" >&2; cmd_help; exit 1 ;;
esac
