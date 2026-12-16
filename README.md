# mattermost-helpers

[![Release](https://img.shields.io/github/v/release/maxgfr/mattermost-helpers)](https://github.com/maxgfr/mattermost-helpers/releases)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Homebrew](https://img.shields.io/badge/homebrew-maxgfr%2Ftap-orange)](https://github.com/maxgfr/homebrew-tap)

Everyday Mattermost chores from the terminal: mark everything as read, clean up your messages, channels and teams, send, search and export. One bash script on top of the REST API, no admin rights needed for your own account.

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
| `send TARGET [TEXT]` | Send a message to a channel or a `@user`, from arguments or standard input |
| `search TERMS` | Search messages, in every team or one (`--team`) |
| `export CHANNEL [--format md\|jsonl] [-o FILE]` | Export the history of a channel |
| `status [online\|away\|dnd\|offline\|clear]` | Show or set your status, with `--message` and `--emoji` |
| `keep-online` | Stay online until you stop it |
| `mute CHANNEL`, `unmute CHANNEL` | Mute or unmute a channel |
| `leave-channels --inactive DAYS` | Leave channels where nobody posted for a while |
| `leave-team [TEAM]` | Leave a team |
| `delete-messages` | Back up then delete your own messages |
| `user-edit USER` | Change a username, email, name, nickname or position |
| `server-backup` | Back up the database and uploaded files of a server |
| `server-cleanup --older-than DAYS` | Purge deleted posts from the database and set their files aside |

`mattermost-helpers <command> --help` lists the options. A channel is a name, `team/name`, `@username` for a direct message, or a channel ID. `--json` is available on `whoami`, `unread`, `teams`, `channels` and `search`.

### Examples

```bash
# Post the end of a build log
make test 2>&1 | tail -20 | mattermost-helpers send dev

# Do not disturb, with a reason
mattermost-helpers status dnd --message "Deep work" --emoji tomato

# Always online: until Ctrl-C, or in the background even after a restart
mattermost-helpers keep-online
brew services start mattermost-helpers

# Channels silent for a year: look first, then leave
mattermost-helpers leave-channels --inactive 365 --dry-run
mattermost-helpers leave-channels --inactive 365

# Delete your messages older than 2025 in one channel
mattermost-helpers delete-messages --channel dev --before 2025-01-01 --dry-run
mattermost-helpers delete-messages --channel dev --before 2025-01-01
```

## Before you delete

- `delete-messages` saves the text of your messages in `./mattermost-backup-<date>/` first. Attachments are not saved.
- Deleting the first message of a thread deletes the whole thread, so messages that other people replied to are kept. `--include-threads` deletes them **along with those replies**.
- Only channels you are still in can be scanned. Delete before you leave.
- Commands that delete or leave ask for confirmation, and refuse to run without a terminal unless you pass `--yes`. Try `--dry-run` first.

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
