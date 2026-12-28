# Workflows

[한국어](../ko/workflows.md) · [README](../../README.md) · [Getting started](getting-started.md) · [Configuration](configuration.md) · [Troubleshooting](troubleshooting.md)

Use these workflows after initialization. Examples assume `ctx.sh` is in the project root and `source` is `sample-context/AGENT_RULES.md`. For a `scripts/` installation, use `bash scripts/ctx.sh`; for a custom `source`, replace the context paths below with its parent directory.

## Diagnose handoff documents

Run these commands in an initialized project before handing work over:

```bash
bash ctx.sh doctor
bash ctx.sh doctor --json
bash ctx.sh doctor --help
```

The diagnosis has `scope: handoff` and `sourceScope: plan`. It uses the existing handoff parser for the Constraints, Current State, Next Actions, Verification, and Unverified H2 sections in `MASTER_PLAN.md`, including their supported Korean aliases. JSON provides `schemaVersion: 1`, `snapshotId`, `collectedAt`, `sections`, `warnings`, and `grantsAuthority: false`.

| Result | Action |
| --- | --- |
| `missing` | Check the indicated H2 and write actual content. Empty bodies and guidance comments remain missing. Explicitly state when checks have not been run. |
| `ambiguous` | Check heading, list, code, and comment boundaries. Use supported, unindented H2 headings. |
| `headingCount > 1` | Review repeated headings, including those with empty or comment-only bodies. The diagnostic does not merge or remove them. `blockCount` counts populated blocks. |
| Top-level `documented` | All five sections have bodies and there are no structure warnings. This does not establish accuracy, freshness, test success, or authority to act. |
| Top-level `needs_attention` | A section is missing or a structure warning exists. Read each `nextAction` and the warnings. |

For a section with content, the source identifies its first block by file hash and line range. Missing or ambiguous sections have no invented source. Read the original or `handoff --json` for full content and repeated blocks. General placeholders and the truth of natural-language claims are not automatically assessed.

For an existing plan, manually add or organize the required H2 headings while preserving content, decisions, and constraints. Obtain any approval your project rules require for restructuring. `init`/`sync` do not upgrade existing plans to the new template.

A completed diagnosis exits 0 even when sections are missing. Automation must inspect JSON `status`. The command reads the config and `MASTER_PLAN.md` within a combined 20 MiB budget. Invalid arguments, corrupt plan/config inputs, unsafe paths, and unfinished archive transactions exit 1 with stderr and empty stdout. Archive can change the plan as part of a multi-file transaction.

The diagnosis skips log reads and the writer lock. It makes no file changes or browser or model calls. It runs read-only Git queries only when a [plan record](#record-plan-head) exists, to report commits added since then. `doctor --help` works without configuration or Python.

<a id="record-plan-head"></a>
## Record the plan's Git HEAD

After editing `MASTER_PLAN.md`, set its `Last Updated` date and record the checkout you used. If the plan belongs in the project Git history, run the record command after the intended plan commit.

```bash
bash ctx.sh plan record
bash ctx.sh handoff --limit 0 --json
```

`plan record` requires a regular plan file and a Git checkout with an existing commit. It saves the full HEAD, UTC recording time, and plan SHA-256 to `plan-record.json` in the context directory. Keep this metadata file local along with private context. Committing it in the project moves HEAD, so the next comparison will show a difference.

Markdown, JSON, and the HTML handoff show the current `git.head` next to the recorded `git.planRecord.recordedHead`. `headComparison` reports `same`, `different`, `unavailable`, or `format_mismatch`. The separate `planStatus` reports `match`, `changed`, or `missing` for the plan contents. These checks compare commit IDs and file bytes. Use the plan's verification section and current checkout to decide what needs checking. The recording is unsigned local metadata.

When the two commits differ, `handoff`, `doctor`, and the HTML handoff show a notice at the top and a `plan_outdated` warning. `planRecord.commitsAhead` counts commits only in the current checkout, and `commitsBehind` counts commits only on the recorded side. Both are `null` when the recorded commit is unavailable, for example after a rebase. The notice separates new commits, an older checkout, and diverged history. It does not change `status`: `complete` and `documented` describe whether the sections are filled in. After reviewing the plan, run `plan record` again to clear it. Without a plan record there is no age warning.

A missing or invalid `plan-record.json` appears as `missing` or `invalid`, and the plan sections remain available. The plan record has its own file hash and the document snapshot ID covers the source documents. If a pending archive transaction blocks recording, resolve it using the [archive recovery guide](troubleshooting.md) before retrying.

## Start a work session

Tell the agent the task and any limits, such as “review only” or “edit these files only.” Choose the context lookup that fits the task.

- **Resume previous work.** Run `bash ctx.sh handoff --limit 0` to see the recorded constraints, state, next actions, and verification details. If the handoff is incomplete or unavailable, read the relevant sections of `sample-context/MASTER_PLAN.md`. Check the current checkout when the recorded state affects the next step.
- **Find a past decision or change.** Run `bash ctx.sh search --query "timeout cache"` and read the cited source.
- **Start a self-contained task.** Use the request and the project files needed for the work.

Use `bash ctx.sh status` when checking setup or investigating a rule link.

## Make authorized changes and close the work unit

Within an authorized task, update affected sections in `MASTER_PLAN.md` when state, next actions, or verification changes. Confirm changes to decisions, scope, priorities, plan structure, or backlog unless already authorized. Resolve any ADR conflict with the user before changing the decision.

When a later session will need the outcome:

1. Review the actual diff and run the relevant available checks. State separately what was implemented, verified, committed, or merged.
2. Apply any authorized context updates.
3. Record an accurate summary, validation result, remaining issues, and relevant files:

   ```bash
   bash ctx.sh log \
     --summary "Updated setup guide; link check passed; no open issues" \
     --files "README.md,docs/en/getting-started.md" \
     --type docs
   bash ctx.sh timeline --limit 1 --json
   ```

4. Check that `log` exited successfully and that readback contains **your** summary, files, and type. Another writer may have added a newer row; increase the limit to locate your entry:

   ```bash
   bash ctx.sh timeline --limit 20 --json
   ```

An existing `timeline.jsonl` or an unrelated row does not verify this work unit. If recording or readback fails, report it as failed or unverified. Inspect for an existing entry before retrying: a later step can fail after the entry was written. Do not edit the JSONL directly to bypass the CLI. See [storage and logging failures](troubleshooting.md).

Read-only reviews need no context edits or work-log entry. Follow the user's no-logging and allowed-file limits.

### Log options

`record` is an alias for `log`.

| Option | Meaning |
| --- | --- |
| `--summary`, `-s` | Required nonempty description of the work. Quote text with spaces. |
| `--title`, `-t` | Optional title; defaults to the first summary line, up to 80 characters. |
| `--files`, `-f` | Comma-separated paths, such as `src/app.kt,README.md`. Supply the files that actually relate to the work. |
| `--commit`, `-c` | Explicit commit reference. Use it only when that reference accurately describes the recorded work. |
| `--type` | Label; defaults to `work`. Examples include `docs` and `release`. |

Without `--commit`, `log` records `uncommitted` when Git reports changes; otherwise it uses the current short commit when available. Without `--files`, it derives paths from that commit or the working tree. These are metadata defaults, so explicit relevant paths help keep the record accurate. Logging does not create a project commit.

Automatic paths preserve Unicode, whitespace, line breaks, quotes, and backslashes rather than Git display escaping. Working-tree renames and copies use the destination path. Untracked directories are expanded into file paths even when `status.showUntrackedFiles` hides them by default; the runtime lock remains excluded. A failed Git status or commit-file query stops logging before adding a row. Logging outside a Git repository remains supported.

Commit references are resolved before writing, including when `--files` is explicit. An invalid reference fails without adding a row. For a clean project, or an explicit commit, file names are read from the resolved full hash so a concurrent HEAD update cannot change which commit supplies them. A repository without its first commit still records `uncommitted`.

## Find recent work or import Git history

```bash
bash ctx.sh timeline
bash ctx.sh timeline --limit 5 --json
bash ctx.sh timeline --commit abc123 --limit 20
```

`timeline` reads the active `work-log/timeline.jsonl`, with the last stored rows first. It does not search monthly archives.

| Option | Meaning |
| --- | --- |
| `--limit`, `-n` | Number of rows to display; default `20`. Use a positive integer. |
| `--commit`, `-c` | Prefix filter against `commit` or `fullCommit`. |
| `--json` | Print the selected rows as a JSON array. If the log file does not exist, the command prints an explanatory message instead. |

To bring an existing project's Git history into the active log:

```bash
bash ctx.sh backfill --limit 30
bash ctx.sh timeline --limit 5 --json
```

`timeline` reports malformed or non-object JSONL with a source line and an error on stderr. Its JSON output preserves field values. Text output displays non-string field values as JSON, and commit filtering compares string fields only.

`backfill` imports Git commit messages, dates, and file names. It cannot reconstruct uncommitted work or validation results that were not recorded in Git.

File paths and commit fields are read with NUL separators, so unusual file names and message text such as `__CTX_FILES__` or `__CTX_COMMIT_START__` do not split or truncate imported records. Empty commits keep an empty file list. The configured context directory is excluded from imported file lists; context-only commits are retained with an empty file list.

| Option | Meaning |
| --- | --- |
| `--limit`, `-n` | Number of recent Git commits to inspect; default `30`. |
| `--all` | Inspect the entire Git history instead of applying the limit. Review the possible volume before using it. |
| `--type` | Label applied to imported entries; default `work`. |

With no Git commits, `backfill` reports that there is nothing to import. It skips commits represented by `commit` or `fullCommit` in the active log or any `archive/timeline-*.jsonl` file, including the legacy archive. Legacy hash-only references are resolved in one Git batch, so a change to `core.abbrev` does not reimport them. An ambiguous reference stops backfill; preserve the record and identify its full commit ID before retrying. Repeating a backfill after archiving leaves those commits archived. Invalid archive JSONL stops backfill before rewriting the active log. Existing work-unit records and archived occurrences are preserved. Choose a limited range appropriate to your adoption workflow and inspect the result.

## Browse an offline context snapshot

After initialization, generate one self-contained HTML file without a server, package install, or network connection:

```bash
bash ctx.sh view
bash ctx.sh view --open
bash ctx.sh view --output reports/context-view.html
bash ctx.sh view --help
```

The default is `<context>/generated/view.html`. `--open` explicitly uses Python's system-browser launcher after saving; without it, generation only prints the path. `--output` resolves from the project root, permits an absolute path inside the project, and requires `.html`. Its real destination must stay inside the project. For `scripts/`, use `bash scripts/ctx.sh view --open`.

The first screen shows the plan's `Current State` / `현재 상태` and `Next Actions` / `다음 행동` sections, recent work, and generation-time Git observations. Missing sections are identified without inventing a summary. Source labels separate document statements, historical logs, and Git observations. Finding a recorded commit object in this checkout does not prove completion, current branch membership, deployment, or current test success. `pending`, `uncommitted`, and missing references stay unverified.

Warnings are collapsed by default; expanding them displays 50 at a time.

Search titles, summaries, and recorded file names, then filter by type, local calendar date, or an exact file path. Clicking a file applies its original string as the exact filter. Search normalizes Unicode, while exact file paths stay distinct. Date filters use the browser's local date and exclude records without a usable timezone, with an explanation. Results are paged 50 at a time; details include original content and source file/line. Filters and selection are stored in the URL hash for bookmarking.

The document view includes the plan, decisions, backlog, digest, completed tasks, and retired decisions when available. A small safe Markdown subset is supported; raw HTML, images, and unsupported syntax remain text. Recognized document links navigate internally. Safe HTTP(S) links open only when clicked.

Inputs are limited to the allowed context Markdown and active plus `archive/timeline-*.jsonl` records, including legacy archives. Repeated occurrences and raw objects remain intact. Project source files and `generate` collection patterns are not read. The limit is **20 MiB across all inputs including `ctx.config.json`, and 20,000 work records**. Exceeding a limit, invalid UTF-8/JSONL, a non-object row, unsafe input path, or pending archive stops generation and preserves the old HTML. Missing documents/logs are valid empty states. Git absence or query failure is shown while document browsing stays available.

Regenerate after editing sources: browser refresh does not reread Markdown, JSONL, or Git. The timestamp and elapsed-time display describe a saved snapshot and do not detect source changes. Collection uses the shared writer lock with a 30-second wait and may create `work-log/.ctx.lock` and its parent. It does not edit sources, recover archives, add log rows, or change hooks, configuration, or `.gitignore`.

Only a regular single-link file with first-line `<!-- ctx-kit-viewer:1 -->` can be replaced. Final symlinks, other file types, hardlinks, and source/configuration/script collisions are rejected. A parent symlink is allowed only when its real destination stays inside the project. New HTML has owner-only read/write permissions; replacement preserves old permissions. Choose another output name for a user-authored report; there is no `--force`. Detected concurrent changes stop replacement, but output writers are not fully serialized.

Open the reported file and check its generation time, document sections, and record count. Full records may contain private details; no automatic masking is promised. Review sharing and Git tracking explicitly. See [viewer troubleshooting](troubleshooting.md#view-fails-or-the-snapshot-looks-outdated) for recovery.

## Unified search and grounded handoff

Run these commands in an initialized project; use `bash scripts/ctx.sh` for a scripts installation:

```bash
bash ctx.sh search --query "timeout cache" --scope all --limit 20
bash ctx.sh search --query "한글.kt" --scope logs --json
bash ctx.sh handoff
bash ctx.sh handoff --query "timeout cache" --limit 5 --max-chars 20000 --json
bash ctx.sh search --help
bash ctx.sh handoff --help
```

Search covers the six allowed Markdown bodies/paths and title/summary/files of every active and archived JSONL occurrence. Scope is all (default), documents, or logs. All terms must occur within one document or one record. Per term, a log title scores 4, document/file paths score 2, and body/summary scores 1; a document path does not also score as a title. Ties follow fixed document order, then UTC descending, unknown time last, source path and line. Repeated records stay separate.

Matching applies NFC and ASCII A–Z case folding only. ASCII whitespace splits terms; NBSP, ideographic spaces and U+2028 do not. The raw query limit is 256 Unicode code points and 16 terms before deduplication; limit is 1–50 (default 20). NFC parity for characters introduced after Unicode 11 is not guaranteed between Python 3.7 and newer browsers. Use `--query=--flag` for literal option-like text. Empty queries, duplicate options and unknown arguments fail.

Each source includes the collected file's SHA-256 and a one-based **LF-delimited line range**. Documents use the first matching body line; a path-only match has null lines. Logs use the original JSONL line. snapshotId identifies the input manifest, independent of time, query or output path. Treat refs as opaque identifiers local to that snapshot. Regenerate and check the original/hash after edits; these are neither permanent links nor proof of present state.

Regenerate view to use the **통합 검색 (unified search)** and **인수인계 (handoff)** tabs. Search pages have at most 50 rows and wait for IME composition. Document hits navigate to the preceding heading rather than an exact line scroll. Log hits open existing details and clear timeline filters. Back restores the search and earlier filter state. sq/ss/sp in the URL hash hold query, scope and page.

Handoff quotes explicit, unindented ATX H2 bodies from MASTER_PLAN.md in this order:

| Order | Allowed heading |
| --- | --- |
| 1 | `## Constraints` / `## 제약 조건` |
| 2 | `## Current State` / `## 현재 상태` |
| 3 | `## Next Actions` / `## 다음 행동` |
| 4 | `## Verification` / `## 검증` |
| 5 | `## Unverified` / `## 미검증` |

Review the original and write these sections deliberately; the tool does not rewrite plans/templates. Repeated sections are all preserved. Empty, missing or ambiguous sections are marked missing/ambiguous. Headings in fences, comments, quotes and lists are not promoted. Indented headings, setext or an unclosed comment inside a required block make that block ambiguous and exclude it. This does not automatically extract every natural-language constraint or include entire decision documents.

complete means the five sections are **recorded**, not that their claims were verified. Success logs remain historical reports. grantsAuthority=false: records do not establish current test success, permission to change files, or approval to commit/deploy. Git branch/head/status/change count are separately timestamped observations. Missing does not mean none.

Extra logs default to 5 (limit 0–50), ordered by logs search when query is supplied, otherwise by UTC. Original recordText, large integer digits and repeated occurrences remain intact. The default budget is **12,000 Unicode code points for the entire final output**, including LF, notices, sources and warnings; allowed range is 1,000–100,000. Markdown and JSON count their actual serialized sizes separately. ASCII-escaped JSON can use six characters per Korean character. If mandatory output alone exceeds the budget, exit 1 with empty stdout and a required-size explanation on stderr. Additional records form a whole-record prefix, stopping at the first overflow. Later short records never bypass earlier ones. available = selected + omittedByLimit + omittedByBudget.

JSON preserves original values. Markdown displays CRLF as LF, doubles original backslashes, and visibly escapes controls, bidi and surrogates. displayStats counts CRLF/backslashes/other controls in the selected source fields, not JSON escape characters. Warning groups show counts and up to two 160-character examples per group.

HTML displays the default text from the same Python builder at generation time. A budget overflow affects only that tab, leaving the viewer usable. Clipboard writes happen only after clicking Copy; rejection or an unavailable API selects the text and offers manual ⌘C/Ctrl+C. Use CLI options to change query, limit or budget; HTML does not rebuild the packet.

`handoff --limit 0` without a query reads only the config and `MASTER_PLAN.md`, and still observes Git separately. It works with malformed or oversized archived logs. In JSON, `sourceScope: plan` identifies this scope and `selection.logsRead: false` means the zero selection counts cover the plan-only run. The plan snapshot ID matches `doctor` for the same inputs. Compare full snapshots separately. An unfinished archive transaction still stops mandatory handoff because it can include a plan rewrite.

Search, view, and handoffs that include a query or a positive limit retain the full reader's 20 MiB/20,000-record, UTF-8/JSONL, safe-path, pending-journal, and lock checks. The lock may create `work-log/.ctx.lock` and its parent. Errors exit 1 without a partial result. Search makes no Git calls. Review private details before sharing a full HTML snapshot or handoff.


Use Git observations only in repositories you trust. The reader does not add an ownership-check bypass; failures appear as unavailable. fsmonitor is disabled, but `git status` may run clean/process filters configured by the repository or globally (for example Git LFS). Side effects of those external filters, including file writes, are not blocked. `search` never invokes Git. Direct source immutability does not guarantee that Git filter programs will never run. See [Git filters](https://git-scm.com/docs/gitattributes#_filter) and [ownership checks](https://git-scm.com/docs/git-config#Documentation/git-config.txt-safedirectory).

Long search-result titles have a preview of at most 160 code points; JSON and details retain the original title. Text-mode search visibly escapes LF/TAB/U+2028/U+2029 in titles/snippets to keep them on one line. A required handoff block affected by an unclosed fence is excluded as ambiguous. Inspect the source for unsupported or ambiguous container syntax, such as list-contained fences. Comment markers inside inline code are not HTML comments. Warning total sums occurrences by code: bidi may belong to two codes, and characters in different selected fields are counted separately.

<a id="session-hooks"></a>
## Deliver the handoff at session start

Session hooks give an agent the recorded plan without being asked:

```bash
bash ctx.sh session install
bash ctx.sh session status
```

`install` adds one `SessionStart` hook for each supported agent enabled in `ctx.config.json`: `.claude/settings.json` for Claude Code, `.codex/hooks.json` for Codex, and `.agents/hooks.json` for Antigravity. Name one to choose it yourself, for example `session install claude`. Other hooks and settings are kept, although the JSON is reformatted with two-space indentation. Invalid JSON and symlinked settings files are left unchanged and reported.

- **Commit the hook files** together with `ctx.sh` and `ctx.config.json` so new worktrees and teammates get them. In a checkout without ctx-kit or without context, the hook adds nothing.
- **Claude Code:** start it in the project root. It does not read `.claude/settings.json` from a parent directory.
- **Codex:** open `/hooks` and trust the hook. Codex skips new or changed hooks until you do, and loads project hooks only in trusted projects.
- **Antigravity:** the app runs project hooks only after you trust the folder. Its hook runs once, when a new conversation starts.
- **Cursor:** it can load the Claude hook from `.claude/settings.json` through its third-party import setting. ctx-kit does not write a Cursor hook file.

In Claude Code and Codex, the hook runs when a session starts, resumes, is cleared, or is compacted. Antigravity has no hook event for resuming or compacting; ask the agent to run `bash ctx.sh handoff --limit 0` then. The text quotes the five handoff sections from `MASTER_PLAN.md`, names the ones not recorded, and reports how many commits were made after `plan record`. The plan part is limited to about 6,000 characters; longer sections are cut with a pointer to the file. Preview the text with:

```bash
bash ctx.sh session start
```

In a [linked worktree](#linked-worktrees), the hook also repairs broken rule links. The agent may have looked for its rules before the repair, so that first session receives the rules in the hook text, up to about 3,000 characters.

The plan text becomes part of the agent conversation and its saved transcript, so keep secrets out of the plan. A ctx-kit problem is reported to the agent as text and does not stop the session.

To remove only the ctx-kit entries, run `bash ctx.sh session uninstall`. A settings file that contained nothing else is deleted.

<a id="linked-worktrees"></a>
## Share context across linked worktrees

A worktree created with `git worktree add` does not receive ignored files. When it has no initialized context of its own, ctx-kit uses the context in the main checkout. Reads, `log`, `backfill`, `archive`, `plan record`, and post-commit records go there, so they remain after the worktree is removed. Records keep the branch and commit of the worktree that wrote them. Track `ctx.sh` and `ctx.config.json` in Git so each worktree has the CLI.

If Git tracks the generated rule links, they are broken in a new worktree. Committed [session hooks](#session-hooks) repair them when an agent starts. Without the hooks, run this once there before starting an agent:

```bash
bash ctx.sh sync
```

`sync` links the context directory to the main checkout and, when the link is not already ignored, adds it to the repository's `info/exclude`. That file applies to every checkout. Removing the worktree removes only the link.

- **Separate context:** run `bash ctx.sh init` inside the worktree. Its records are deleted with that worktree. A context tracked by Git also stays with its own branch.
- **Copied context:** a copy counts as a separate context. Do not list the context directory in `.worktreeinclude`.
- **Leftover logs:** older versions could leave a `work-log/` inside a worktree. New records go to the main checkout and the old file is not merged. Commands print a warning on stderr while it remains. Save the records you need before removing the worktree; `sync` stops until you move that directory away.
- **One plan for all worktrees:** parallel sessions edit the same `MASTER_PLAN.md`. The writer lock protects ctx-kit commands, not manual edits.
- **No main checkout:** worktrees of a bare repository, or of a main checkout without context, cannot share. `log`, `backfill`, and `archive` stop with an error instead of saving records that would be lost.
- **Fresh clones and cloud sessions:** ignored context is not part of a clone, so this does not cover them.

## Keep the active context small

Review the plan and decisions first, then archive when their completed or retired content can leave the active context:

```bash
bash ctx.sh archive --keep 30
bash ctx.sh timeline --limit 5 --json
```

| Option | Meaning |
| --- | --- |
| `--keep`, `-k` | Keep this many rows at the end of the active timeline; default `30`, nonnegative integer required. `0` moves all active rows. |
| `--no-tasks` | Leave completed task lines in `MASTER_PLAN.md`. |
| `--no-logs` | Leave active timeline rows in place. |
| `--no-decisions` | Leave ADR sections in `decisions.md`. |

For example, to archive only old active log rows:

```bash
bash ctx.sh archive --keep 20 --no-tasks --no-decisions
```

The default operation moves:

- Completed checkbox **lines** beginning with `-` or `*` and `[x]` or `[X]` to `archive/completed-tasks.md`. It does not move a whole nested task block or its surrounding prose. Review indented explanations and child tasks afterward.
- Retired ADR sections to `archive/decisions-deprecated.md`. Use recognizable level 2–4 ADR headings, such as `## ADR-001 Use local storage`, and a status marker such as `Status: Deprecated` or `상태: 폐기됨`. The parser also recognizes `Superseded`, `Obsolete`, `Cancelled`, and `대체됨` status values, case-insensitively for English. It searches section text for these markers; arbitrary headings or custom status formats may not be detected.
- Older timeline rows to `archive/timeline-YYYY-MM.jsonl`. Rows without a recognizable date prefix go to `timeline-legacy.jsonl`. Existing IDs and distinct occurrences of legacy rows are preserved; archival does not deduplicate them.

When monthly archived logs exist, the command generates `work-log/timeline-digest.md`: a month-by-month list of each archived entry's date, title, and applicable commit reference. This is a deterministic index, not an AI-written synthesis. The digest and export may reduce the material you load, but no fixed token reduction is guaranteed.

Inspect the retained plan and ADRs, the relevant archive files, and the digest after the command. `--no-logs` still permits digest regeneration from existing monthly archives. If the context directory has its own Git repository, `archive` also attempts a local snapshot; a Git identity or commit failure can occur after the archive files changed.

### Interrupted writes and concurrent work

CLI storage writers use an exclusive `work-log/.ctx.lock`, waiting up to 30 seconds, and stage replacement files before changing their destinations. Local context Git snapshot operations use the same lock. This does not coordinate arbitrary manual edits by other tools.

An archive records its pending replacements in the internal `work-log/.ctx-archive-transaction.json` journal. After an interruption, the next storage writer attempts to finish those replacements. If affected files changed outside that transaction, recovery refuses to overwrite them. Preserve the journal and files and follow [troubleshooting](troubleshooting.md); do not delete the journal or blindly repeat `log`. Read-only `timeline` and `export` do not perform this recovery.

## Share selected context with a web LLM

```bash
bash ctx.sh export
bash ctx.sh export --all
```

Review the output before pasting it into an external service. The default export includes available `MASTER_PLAN.md`, `decisions.md`, `backlog.md`, the warm digest, and a rendered view of the latest 10 active timeline rows. It does not include `AGENT_RULES.md` or generated source bundles.

`--all` additionally includes `archive/completed-tasks.md`, `archive/decisions-deprecated.md`, and every `archive/timeline-*.jsonl` file, including legacy records. Timeline files appear in filename order as JSONL blocks with their filenames. Each complete record retains its summary, files, metadata, and repeated occurrences. Review sensitive details and output volume before sharing; default export still omits these monthly details.

Export prints terminal headers and ANSI color escapes; there is no `--plain` option. Redirecting output preserves those bytes. A recent-timeline rendering error or an archived-JSONL read/validation error returns nonzero without printing “Export complete.” Output emitted before an error may be incomplete; discard it, fix the reported source, and retry. Export remains read-only: it creates no writer lock and does not recover a pending archive transaction.

## Collect reviewed source files for an LLM

Edit the `generate.project` section of `ctx.config.json`, keeping the rest of your configuration. Start with an explicit allowlist of files you have reviewed:

```json
{
  "generate": {
    "project": {
      "output": "sample-context/generated/project-raw.md",
      "collect": [
        "README.md",
        "docs/architecture.md"
      ]
    }
  }
}
```

With both files present:

```bash
bash ctx.sh generate project
```

The terminal output includes the following, with color formatting omitted here:

```text
[ctx generate project]

  + README.md
  + docs/architecture.md

  ✓ 2 file(s) collected → sample-context/generated/project-raw.md
  Open and paste into your LLM.
```

Open `sample-context/generated/project-raw.md` and verify its `## [README.md]` and `## [docs/architecture.md]` sections and contents before sharing. The command concatenates matching files with headings; it does not summarize them. Paths are relative to the project root, and recursive glob patterns are supported. Overlapping patterns can include a file more than once.

Input patterns are expanded before writing. The output and its symlink or hard-link aliases are excluded, and other matching files are collected. A missing configured type or output is an error. If no inputs remain, the command reports an error on stderr and exits nonzero without changing an existing output or creating a new one.

Successful collection replaces the output atomically and preserves its existing permissions. Errors before replacement leave the output untouched by this run. A detected output change before replacement also stops the command; concurrent writers are not locked. The final output cannot be a symlink, including a broken link, or another non-regular entry such as a directory or FIFO; the command rejects it without changing the entry or its target. See [Troubleshooting](troubleshooting.md#generate-fails-or-export-is-incomplete).

Collection does not honor `.gitignore` as a filter and performs no secret or binary scan. Review patterns and output yourself, especially before replacing exact paths with broad globs. Output exclusion does not filter other private files or deduplicate overlapping patterns.

## Opt in to local Git snapshots and committed logs

Hook installation changes `.gitignore`, `ctx.config.json`, `pre-commit` and `post-commit` in the effective hooks directory, and the context directory. A usable Git author identity is needed for local snapshots. Check your identity and the effective location before installation.

```bash
git var GIT_AUTHOR_IDENT
bash ctx.sh hook status
bash ctx.sh hook install
bash ctx.sh hook status
```

If the identity check fails, configure your normal project or global Git identity first. A project-only identity is not automatically a configuration for the independent context repository; see [Git identity troubleshooting](troubleshooting.md).

Installation initializes an independent Git repository inside the context directory, adds a context ignore rule when needed, enables `git_sync.enabled`, and installs pre-commit and post-commit wrappers. It defaults `auto_log` to `true` only when the key is absent; an existing `false` value is preserved. Inspect the reported configuration with `hook status`.

New ignore rules are anchored at the project root and escape pattern characters so the configured directory is matched literally. Names containing `%`, backslashes, `*`, `?`, brackets, `#`, `!`, spaces, Unicode, or apostrophes do not become formatting instructions or broader patterns. Installation verifies the new rule with Git before proceeding. A Git exclusion-check error or a context path containing CR/LF line breaks stops installation before enabling integration. Existing `.gitignore` and `.git/info/exclude` rules are preserved; an already ignored directory needs no new rule. Review broad or malformed rules from older installations manually.

Existing hooks are saved beside the wrappers as `pre-commit.ctx-kit-original` and `post-commit.ctx-kit-original`, preserving bytes, permissions and symlinks. The pre-commit wrapper runs its executable original first with the same working directory, arguments and input. Its failure still blocks the commit. The ctx pre-commit step only reports a missing post-commit installation and returns success. The wrapper bytes from older installations remain recognized.

The post-commit wrapper captures the full HEAD commit ID before invoking the executable original post-commit hook. It passes through the original arguments and input, attempts ctx recording even if the original fails, and returns the original hook's exit code. Git has already created the commit at this point.

With `git_sync.enabled` and `auto_log` both `true`, post-commit records the captured commit's ID, author date, subject, body and file names using the same builder as `backfill`. Files inside the configured context directory are excluded literally, including force-tracked context paths. Empty and context-only commits are recorded with an empty file list. Message content can itself contain private details. The existing backfill convention joins subject and body and trims surrounding whitespace. The `branch` and `dirty` fields describe the project when post-commit observes it, including changes left by `--only` or partial staging and changes to already tracked context files. Backfill's empty branch and `dirty: false` are historical defaults. Author dates can put amended commits earlier in the timeline.

Under the shared writer lock, both machine writers recover an interrupted archive and check active plus archived commit references before adding a row. A reference already represented by any row prevents another machine-generated row. Explicit `log` calls can still record multiple work units for the same commit. Existing `pending` rows retain their original values as observations of earlier commit attempts whose success is unknown.

After recording, the hook snapshots context changes in the independent local Git repository, clearing inherited project Git variables and suppressing recursive ctx recording. A failed log write or context snapshot reports its cause and a `backfill` recovery command on stderr. The project commit remains created. Repair the underlying error first, then recover missing records with `backfill`; use a later successful hook or the context repository's normal workflow to snapshot remaining local changes.

Automatic merges made by `git merge` use a separate hook path. Recover their records with `backfill`. `merge --no-commit` followed by `git commit` uses post-commit. `--no-verify` still permits post-commit to run. Review [hook path requirements](troubleshooting.md) for linked worktrees and custom paths.


To remove the ctx-kit wrapper and disable Git sync:

```bash
bash ctx.sh hook uninstall
bash ctx.sh hook status
```

Uninstall restores each saved original hook exactly, including permissions or a symlink, or removes the wrapper if no original existed. It keeps context history, the ignore rule, and the independent context repository. Installation and removal refuse to overwrite a modified wrapper or conflicting backup, or proceed without a required backup; preserve those files and inspect the reported error before retrying.

Both operations save configuration through [atomic replacement](configuration.md#configuration-writes). A failed configuration write or replacement preserves the existing JSON, but earlier hook, ignore-rule, or context-repository changes are not rolled back. Inspect `ctx.config.json` and `bash ctx.sh hook status` before retrying; after an uninstall failure, the original hook may already have been restored or the wrapper removed.

## Upgrade an existing installation

After replacing `ctx.sh`, run `bash ctx.sh hook install` for installations using Git integration. Check both hooks with `bash ctx.sh hook status`, then use `bash ctx.sh backfill --limit 30` to recover the transition gap. Use `--all` when the gap exceeds 30 commits. Replacing the script alone keeps the older pre-commit wrapper, while both automatic logging and automatic context snapshots wait for post-commit installation.

Keep a recoverable copy of your existing configuration and context, including customized rules. Obtain the new `ctx.sh` from a reviewed repository revision and replace the script at its current location. Preserve `ctx.config.json` and the directory selected by `source`.

To adopt the shorter rules, compare that revision's root `AGENT_RULES.md` with your configured source file. Replace the old startup reading sequence with the on-demand lookup guidance and remove the fixed opening and closing responses. Keep your project-specific rules. Adapt `sample-context/` references to your configured directory and `bash ctx.sh` examples to `bash scripts/ctx.sh` when applicable. Re-running `init` preserves existing rule content.

Verify the result:

```bash
bash ctx.sh version
bash ctx.sh sync
bash ctx.sh status
bash ctx.sh timeline --limit 5 --json
bash ctx.sh hook status
```

Resolve any link conflicts without overwriting existing agent instructions; see [configuration](configuration.md) and [troubleshooting](troubleshooting.md). Run only the checks relevant to enabled features, then record the upgrade and its verification through the normal closure workflow when authorized.
