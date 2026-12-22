# AGENTS.md

`mattermost-helpers` is a bash CLI for the Mattermost REST API v4. Everything lives in `script.sh`: Homebrew installs that single file.

## Rules

- Must run on bash 3.2 (stock macOS): no associative arrays, no `mapfile`, no `${x,,}`. Expanding an empty array fails under `set -u`.
- Never put a password or token in the arguments of a process. Tokens go through `$AUTH_HEADER`, passwords through a builtin `printf` pipe, database credentials through `PG*` variables.
- Build JSON with `jq`, never by concatenation. Pass text written by other people through the `clean` filter of `JQ_LIB` before printing it.
- Call the API through `api`, then `require_ok` (or `fetch` for a GET that must succeed).
- Read the history of a channel with `open_channel` and `next_page`, and check `PAGE_ERROR` after the loop: an incomplete read ends with a non-zero exit code.
- `--dry-run` sends no request that changes anything, not even to open a direct channel.
- Anything that deletes or leaves calls `require_consent_possible` before any work, offers `--dry-run`, and asks with `confirm`.
- `delete-messages` must never delete a reply it was not asked to delete, nor anything that is not backed up as it is now: `check_target` runs right before each deletion. The tests cover it; keep it that way.
- `server-backup` and `server-cleanup` never delete files. Cleanup moves them aside for a person to remove.

## Adding a command

1. Help text in `command_usage`, one line in `usage`, a `cmd_<name>` function, a case in `main`.
2. New flags go in `parse_args`; each command lists the flags it accepts.
3. Offline and live checks in `test.sh`, and a row in the README table.

## Tests and releases

- `./test.sh` runs offline, `./test.sh live CONTAINER` runs every command against a disposable server.
- Run the offline tests with `TEST_BASH=/bin/bash` on macOS.
- semantic-release publishes on every `feat:` or `fix:` pushed to `main` and stamps `VERSION`. The Homebrew formula in maxgfr/homebrew-tap follows within a day.
