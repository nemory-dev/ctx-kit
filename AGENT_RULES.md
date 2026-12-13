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
