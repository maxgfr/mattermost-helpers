# mattermost-helpers

[![Release](https://img.shields.io/github/v/release/maxgfr/mattermost-helpers)](https://github.com/maxgfr/mattermost-helpers/releases)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Homebrew](https://img.shields.io/badge/homebrew-maxgfr%2Ftap-orange)](https://github.com/maxgfr/homebrew-tap)

Everyday Mattermost chores from the terminal: mark everything as read, get notified, clean up your messages, channels and teams, send, search and export. One bash script on top of the REST API, no admin rights needed for your own account.

## Install

```bash
brew install maxgfr/tap/mattermost-helpers
```

Or manually, with `curl` and [jq](https://jqlang.org) installed (bash 3.2 or later, so the one on your Mac is fine):

```bash
curl -fsSL https://raw.githubusercontent.com/maxgfr/mattermost-helpers/main/script.sh -o /usr/local/bin/mattermost-helpers
chmod +x /usr/local/bin/mattermost-helpers
```

## Quick start

```bash
mattermost-helpers login https://mattermost.example.com
mattermost-helpers unread
mattermost-helpers read-all
```

The password is prompted, never passed as an argument. If your company uses SSO, run `login --token` and paste a personal access token, or the value of the `MMAUTHTOKEN` cookie from your browser.

## Commands

| Command | What it does |
|---|---|
| `login`, `logout`, `whoami` | Manage the session |
| `unread` | List channels and threads with unread messages and mentions |
| `read-all [--team T]` | Mark channels, direct messages and threads as read |
| `teams`, `channels [--team T]` | List what you are in |
| `send TARGET [TEXT]` | Send a message to a channel or a `@user`, from arguments or standard input, with `--file` |
| `search TERMS` | Search messages, in every team or one (`--team`) |
| `export CHANNEL [--format md\|jsonl] [-o FILE]` | Export the history of a channel |
| `download-files CHANNEL` | Download the attachments of a channel |
| `digest [--since 24h]` | Summarize mentions, direct and unread messages as Markdown |
| `watch [--keyword WORD]` | Desktop notification on mentions, direct messages and keywords |
| `saved` | List your saved messages |
| `schedule TARGET TEXT --at 09:00` | Let the server send a message later (paid Mattermost plans only) |
| `remind POST --in 2h` | Get a reminder about a message |
| `status [online\|away\|dnd\|offline\|clear]` | Show or set your status, with `--message`, `--emoji` and `--for 2h` |
| `keep-online` | Stay online until you stop it |
| `join NAME...` | Join public channels, by name or pattern |
| `mute CHANNEL`, `unmute CHANNEL` | Mute or unmute a channel |
| `leave-channels --inactive DAYS` | Leave channels where nobody posted for a while |
| `leave-team [TEAM]` | Leave a team |
| `delete-messages` | Back up then delete your own messages |
| `sessions [--revoke ID] [--inactive DAYS]` | List your logged-in devices, or log them out |
| `user-edit USER` | Change a username, email, name, nickname or position |
| `server-backup` | Back up the database and uploaded files of a server |
| `server-cleanup --older-than DAYS` | Purge deleted posts from the database and set their files aside |

`mattermost-helpers <command> --help` lists the options. A channel is a name, `team/name`, `@username` for a direct message, or a channel ID. `@username` never designates a channel, whatever the channel is called, and a name that fits several channels or teams is refused with the choices. `--json` is available on `whoami`, `unread`, `teams`, `channels`, `search`, `saved`, `schedule` and `sessions`. Homebrew installs the bash and zsh completions.

### Examples

```bash
# Post the end of a build log
make test 2>&1 | tail -20 | mattermost-helpers send dev

# Do not disturb, with a reason
mattermost-helpers status dnd --message "Deep work" --emoji tomato --for 2h

# Always online: until Ctrl-C, or in the background even after a restart
mattermost-helpers keep-online
brew services start mattermost-helpers

# What did I miss this week?
mattermost-helpers digest --since 7d -o digest.md

# Be told about your name, direct messages and a keyword
mattermost-helpers watch --keyword incident

# Join every project channel: look first
mattermost-helpers join 'project-*' --dry-run

# Channels silent for a year: look first, then leave
mattermost-helpers leave-channels --inactive 365 --dry-run
mattermost-helpers leave-channels --inactive 365

# Delete your messages older than 2025 in one channel
mattermost-helpers delete-messages --channel dev --before 2025-01-01 --dry-run
mattermost-helpers delete-messages --channel dev --before 2025-01-01
```

## Before you delete

- `delete-messages` saves your messages and their attachments in `./mattermost-backup-<date>/` first. A message whose attachment cannot be saved in full, size checked, is kept, unless you pass `--skip-files`.
- Each message, and its thread when it starts one, is read again right before it is deleted. It is kept if it was edited or got a reply since the scan, yours included, or if the thread cannot be read in full.
- Deleted messages and attachments disappear for everyone, you included, but Mattermost only hides them. They stay in the database, on the disk and in the backups of the server until an administrator erases them, for instance with `server-cleanup`. No script can do that from an ordinary account.
- Copies that other people downloaded or reposted are not affected, and kept messages keep their attachments.
- Deleting the first message of a thread deletes the whole thread, so messages that other people replied to are kept. `--blank-threads` replaces their text with "(message deleted)", removes their attachments and leaves the replies alone. The old version stays in the edit history, closed to other users but open to anyone logged in to your account. `--include-threads` deletes them **along with the replies**, new ones included, which are saved first in `thread-replies.jsonl`.
- Only channels you are still in can be scanned. Delete before you leave.
- Commands that delete or leave ask for confirmation, and refuse to run without a terminal unless you pass `--yes`. This includes `schedule --cancel` and `sessions --revoke`. Try `--dry-run` first: it never changes anything on the server.

## On your own server

`server-backup` and `server-cleanup` run on the Mattermost host, as a user who can read its files. They support PostgreSQL, need `pg_dump` or `psql`, and read the connection from `config.json`.

```bash
mattermost-helpers server-backup --server-dir /opt/mattermost --output /var/backup
mattermost-helpers server-cleanup --older-than 90 --output /var/backup --dry-run
```

A backup holds `database.dump` (restore it with `pg_restore`), `data.tar.gz` and `config.json`, which contains secrets: keep it private. Old backups are never deleted.

`server-cleanup` removes rows from the database for good, edit history included. It moves the matching files to `mattermost-purged-<date>/` and leaves their deletion to you. Files still used by another post stay in place.

These two commands and `user-edit` are inspired by [essentialkaos/mattermost-scripts](https://github.com/essentialkaos/mattermost-scripts). For full server administration, see the official [mmctl](https://docs.mattermost.com/administration-guide/manage/mmctl-command-line-tool.html).

## Scripts and CI

Set `MM_URL` and `MM_TOKEN` to skip `login`. The saved session lives in `~/.config/mattermost-helpers/config`, readable by you only; the token never appears in the process list.

The exit code is 1 when a history could not be read in full, a file could not be saved, or a message could not be checked or deleted. When the server hides older messages because of its plan, `export` still writes the others, then fails. Messages that `delete-messages` keeps because of a reply or an edit are counted in its output and are not an error.

## Development

```bash
./test.sh                     # offline checks

# every command, against a disposable server
docker run -d --name mattermost -p 127.0.0.1:8065:8065 mattermost/mattermost-preview
./test.sh live mattermost
```

On Apple Silicon, add `--platform linux/amd64` to `docker run`.

## License

[MIT](LICENSE)
