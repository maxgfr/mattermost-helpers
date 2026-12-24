#!/usr/bin/env bash

# mattermost-helpers: everyday Mattermost chores from the terminal.
# Talks to the REST API v4 with curl and jq. Runs on bash 3.2 (stock macOS).

set -euo pipefail
umask 077

VERSION="1.3.4"
PROG="mattermost-helpers"
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/mattermost-helpers"
CONFIG_FILE="$CONFIG_DIR/config"

# --- Output -----------------------------------------------------------------

info() { echo "$*" >&2; }
warn() { echo "Warning: $*" >&2; }
die() { echo "Error: $*" >&2; exit 1; }
usage_error() { echo "Error: $*" >&2; echo "Run '$PROG --help' for usage." >&2; exit 2; }

# save_output FILE: copy it to --output, which may have appeared since it was checked.
save_output() {
  if ! (set -C; : > "$OPT_OUTPUT") 2>/dev/null; then
    if [[ -e "$OPT_OUTPUT" ]]; then die "$OPT_OUTPUT already exists"; else die "Cannot write $OPT_OUTPUT"; fi
  fi
  cat "$1" > "$OPT_OUTPUT"
}

# Single-line progress, only when someone is watching.
progress() { if [[ -t 2 ]]; then printf '\r\033[K%s' "$*" >&2; fi; }
progress_end() { if [[ -t 2 ]]; then printf '\r\033[K' >&2; fi; }

# Align tab-separated rows.
table() { if command -v column >/dev/null 2>&1; then column -t -s $'\t'; else cat; fi; }

count_lines() { wc -l < "$1" | tr -d ' '; }

# Other people's text goes to the terminal: drop control characters so a message
# cannot send escape sequences.
# shellcheck disable=SC2016 # jq variables
JQ_LIB='def clean: gsub("[\\x00-\\x08\\x0b-\\x1f\\x7f]"; "");
def day: (. / 1000 | floor | strftime("%Y-%m-%d %H:%M"));
def local_day: (. / 1000 | floor | strflocaltime("%Y-%m-%d %H:%M"));
# A list of messages where every ID of `order` comes with its message.
def is_post_list: (.order | type) == "array"
  and ((.posts | type) == "object" or (.order == [] and .posts == null))
  and (.posts as $p | all(.order[]; $p[.].id == .));
# What must not have changed between the backup of a message and its deletion.
def fingerprint: [.user_id, (.root_id // ""), .message, (.file_ids // [])] | tojson | @base64;
# The server leaves a file out of the metadata when it fails to look it up: it is
# still listed, by its ID.
def attachments: (.metadata.files // []) as $known
  | ($known + ((.file_ids // []) - [$known[].id] | map({id: ., name: "unnamed"})))[];
def is_system: (.type // "") | startswith("system_");
def mentions($me): (.message // "") | test("(^|[^a-z0-9._-])@(all|channel|here|"
  + ($me | gsub("\\."; "\\.")) + ")(?![a-z0-9_-]|\\.[a-z0-9])"; "i");'

# --- Help -------------------------------------------------------------------

usage() {
  cat <<EOF
$PROG $VERSION - everyday Mattermost chores from the terminal

Usage: $PROG <command> [options]

Session
  login [URL]           Log in and remember the session
  logout                Revoke the session and forget it
  whoami                Show the current user and server

Read
  unread                List channels with unread messages and mentions
  read-all              Mark channels, direct messages and threads as read
  teams                 List your teams
  channels              List your channels
  search TERMS          Search messages
  export CHANNEL        Export the history of a channel
  download-files CHANNEL  Download the attachments of a channel
  digest                Summarize mentions, direct and unread messages
  watch                 Notify on mentions, direct messages and keywords
  saved                 List your saved messages

Write
  send TARGET [TEXT]    Send a message to a channel or a @user
  schedule [TARGET]     Schedule a message, list or cancel them
  remind POST           Get a reminder about a message later
  status [STATE]        Show or set your status
  keep-online           Stay online until you stop it

Organize
  join NAME             Join public channels, by name or pattern
  mute CHANNEL          Mute a channel
  unmute CHANNEL        Unmute a channel
  leave-channels        Leave channels with no recent message
  leave-team [TEAM]     Leave a team
  delete-messages       Back up then delete your own messages
  sessions              List or revoke your logged-in devices

Administer
  user-edit USER        Change a username, email, name, nickname or position
  server-backup         Back up the database and files (run it on the server)
  server-cleanup        Purge deleted posts, set their files aside (same)

Shell
  completion SHELL      Print the completion script for bash or zsh

Run '$PROG <command> --help' for the options of a command.

A CHANNEL is a name, team/name, @username (direct message) or a channel ID.

Environment
  MM_URL, MM_TOKEN      Use this server and token instead of the saved session
EOF
}

command_usage() {
  case "$1" in
    login) cat <<EOF
Usage: $PROG login [URL] [--user NAME] [--token]

Log in with a username and password (and an MFA code if the server asks).
The password is prompted, never taken as an argument.

  --user NAME   Username or email (prompted when omitted)
  --token       Paste a token instead: a personal access token or, with SSO,
                the value of the MMAUTHTOKEN cookie of your browser session

The session is saved in $CONFIG_FILE, readable by you only.
EOF
      ;;
    logout) cat <<EOF
Usage: $PROG logout

Revoke the session created by 'login' and delete it from this machine.
A pasted token is only forgotten locally, not revoked.
EOF
      ;;
    whoami) echo "Usage: $PROG whoami [--json]" ;;
    unread) cat <<EOF
Usage: $PROG unread [--team TEAM] [--json]

List channels with unread messages. Muted channels appear only when you are
mentioned. With --team, direct messages are left out.
EOF
      ;;
    read-all) cat <<EOF
Usage: $PROG read-all [--team TEAM] [--dry-run]

Mark every unread channel, direct message and thread as read.

  --team TEAM   Only this team (direct messages are left alone)
  --dry-run     List what would be marked, change nothing
EOF
      ;;
    teams) echo "Usage: $PROG teams [--json]" ;;
    channels) echo "Usage: $PROG channels [--team TEAM] [--json]" ;;
    search) cat <<EOF
Usage: $PROG search TERMS... [--team TEAM] [--json]

Search messages, newest first, up to 100 per team. Modifiers: from:, in:, before:,
after:, on:, "exact phrase". Put -- before a term starting with a dash.
EOF
      ;;
    export) cat <<EOF
Usage: $PROG export CHANNEL [--format md|jsonl] [--output FILE] [--team TEAM]

Export the history of a channel, oldest message first, to standard output.
System messages are left out; attachments are listed by name, not downloaded.

  --format FORMAT     md (default) or jsonl (raw posts plus the username)
  -o, --output FILE   Write to FILE, which must not exist
EOF
      ;;
    download-files) cat <<EOF
Usage: $PROG download-files CHANNEL [--mine] [--output DIR] [--team TEAM]

Download the attachments of a channel. Run it again to fetch only new files.

  --mine             Only the files you sent
  -o, --output DIR   Default: ./mattermost-files-<channel>
EOF
      ;;
    digest) cat <<EOF
Usage: $PROG digest [--since DURATION] [--output FILE] [--team TEAM]

Print the recent messages that matter to you as Markdown: mentions, direct
messages and unread messages, by channel. Muted channels only count when you are
mentioned. Nothing is marked as read.

  --since DURATION    30m, 8h, 7d... (default: 24h)
  -o, --output FILE   Write to FILE, which must not exist
EOF
      ;;
    watch) cat <<EOF
Usage: $PROG watch [--keyword WORD]... [--no-notify]

Check every 30 seconds and show a desktop notification (macOS, or Linux with
notify-send) for each new mention, direct message or keyword, until Ctrl-C.

  --keyword WORD   Also match this text, in any case; can be repeated
  --no-notify      Only print in the terminal
EOF
      ;;
    saved) echo "Usage: $PROG saved [--json]" ;;
    schedule) cat <<EOF
Usage: $PROG schedule TARGET [TEXT...] (--at TIME | --in DURATION) [--team TEAM]
       $PROG schedule [--json]
       $PROG schedule --cancel ID [--yes]

Let the server send a message later. Without arguments, list what is scheduled.
Mattermost reserves this feature to servers with a paid license.

  --at TIME       HH:MM (the next one) or "YYYY-MM-DD HH:MM", local time
  --in DURATION   30m, 2h, 1d...
  --dry-run       Check the target or the ID, schedule or cancel nothing
  -y, --yes       Do not ask for confirmation before cancelling
EOF
      ;;
    remind) cat <<EOF
Usage: $PROG remind POST (--at TIME | --in DURATION)

Get a direct message from Mattermost about a post later. POST is the link of the
message or its ID.

  --at TIME       HH:MM (the next one) or "YYYY-MM-DD HH:MM", local time
  --in DURATION   30m, 2h, 1d...
EOF
      ;;
    join) cat <<EOF
Usage: $PROG join NAME... [--team TEAM] [--dry-run] [--yes]

Join public channels. NAME may be a quoted pattern such as 'project-*', which
asks for confirmation. Look around with: $PROG join '*' --dry-run
EOF
      ;;
    sessions) cat <<EOF
Usage: $PROG sessions [--json]
       $PROG sessions --revoke ID [--dry-run] [--yes]
       $PROG sessions --inactive DAYS [--dry-run] [--yes]

List your logged-in devices, or log them out: one, or all those unused for DAYS
days. Personal access tokens are left alone by --inactive.
EOF
      ;;
    completion) cat <<EOF
Usage: $PROG completion bash|zsh

Homebrew installs it for you. Otherwise, for bash: source <($PROG completion bash)
EOF
      ;;
    send) cat <<EOF
Usage: $PROG send TARGET [TEXT...] [--file FILE]... [--team TEAM]

Send a message to a channel or a @user. @user is always a direct message, and a
name that fits several channels is refused. Without TEXT or FILE, read standard
input. --file attaches a file, up to 10 times:

  $PROG send @alice "Build is green" --file report.pdf
  make test 2>&1 | tail -20 | $PROG send dev
EOF
      ;;
    status) cat <<EOF
Usage: $PROG status [online|away|dnd|offline] [--message TEXT] [--emoji NAME]
                          [--for DURATION]
       $PROG status clear

Without arguments, show the current status. 'clear' removes the custom message.

  --message TEXT   Custom status message
  --emoji NAME     Its emoji (default: speech_balloon)
  --for DURATION   End dnd and the custom message after 30m, 2h, 1d...
EOF
      ;;
    keep-online) cat <<EOF
Usage: $PROG keep-online

Set your status to online every minute, so it never turns to away or offline,
until you press Ctrl-C. Do not disturb and out of office are left alone.

To keep it running in the background, also after a restart:

  brew services start $PROG
EOF
      ;;
    mute|unmute) echo "Usage: $PROG $1 CHANNEL [--team TEAM]" ;;
    leave-channels) cat <<EOF
Usage: $PROG leave-channels --inactive DAYS [options]

Leave the channels where nobody posted for DAYS days.

  --inactive DAYS     Required
  --include-private   Also leave private channels (you need an invite to return)
  --team TEAM         Only this team
  --dry-run           List the channels, leave nothing
  -y, --yes           Do not ask for confirmation
EOF
      ;;
    leave-team) cat <<EOF
Usage: $PROG leave-team [TEAM] [--dry-run] [--yes]

Leave a team. Without TEAM, choose from a list.
EOF
      ;;
    delete-messages) cat <<EOF
Usage: $PROG delete-messages [options]

Delete your own messages and their attachments, after saving them in
./mattermost-backup-<date>. A message whose attachment cannot be saved in full is
kept. So is one that was edited, or got a reply, after it was saved: each message
is read again right before it is deleted. The exit code is 1 when a channel could
not be scanned in full, or a message not saved, checked or deleted.

Nobody can see or restore them in Mattermost anymore, but Mattermost only hides
deleted data: it stays in the database, on the disk and in the backups of the
server. Only an administrator can erase it, for instance with 'server-cleanup'.

  --channel CHANNEL    Only this channel (default: every channel you are in)
  --before YYYY-MM-DD  Only messages older than this date (UTC)
  --include-threads    Also delete your messages that start a thread holding
                       other messages to keep. Mattermost deletes the WHOLE
                       thread, including the replies of other people. They are
                       saved first, in thread-replies.jsonl.
  --blank-threads      Instead, replace the text of those messages with
                       "(message deleted)" and remove their attachments. The
                       replies stay. Others cannot see the old version, but it
                       remains in the edit history, which your account can open.
  --skip-files         Do not save the attachments
  --team TEAM          Only this team
  --dry-run            Scan, count and back up the text, delete nothing
  -y, --yes            Do not ask for confirmation

Safe to run again: it rescans and picks up whatever is left.
EOF
      ;;
    user-edit) cat <<EOF
Usage: $PROG user-edit USER [options]

Change the profile of a user: yourself, or anyone if you are an administrator.
USER is a username, a user ID or 'me'. An empty value clears a field.

  --username NAME     --email EMAIL        --nickname NAME
  --first-name NAME   --last-name NAME     --position TEXT
EOF
      ;;
    server-backup) cat <<EOF
Usage: $PROG server-backup [options]

Save the PostgreSQL database and the uploaded files to a new directory,
mattermost-server-<date>. Run it on the Mattermost server; needs pg_dump.
Old backups are never deleted.

  --server-dir DIR   Mattermost directory (default: /opt/mattermost)
  --data-dir DIR     Uploaded files (default: read from config.json)
  -o, --output DIR   Where to create the backup (default: current directory)
  --full             Also save the Mattermost directory itself

$(database_help)
EOF
      ;;
    server-cleanup) cat <<EOF
Usage: $PROG server-cleanup --older-than DAYS [options]

Purge from the database the posts that users deleted more than DAYS days ago:
Mattermost only hides them, and keeps their files. The edit history of posts
goes too. Their files are moved to a new directory, mattermost-purged-<date>:
check it, then delete it yourself to free the space.
Run it on the Mattermost server, after a backup; needs psql.

  --older-than DAYS  Required
  --server-dir DIR   Mattermost directory (default: /opt/mattermost)
  --data-dir DIR     Uploaded files (default: read from config.json)
  -o, --output DIR   Where to move the files (default: current directory)
  --skip-files       Clean the database only, leave the files in place
  --dry-run          Count, change nothing
  -y, --yes          Do not ask for confirmation

$(database_help)
EOF
      ;;
    *) return 1 ;;
  esac
}

database_help() {
  cat <<EOF
The database comes from, in this order: the standard PostgreSQL variables when
PGDATABASE is set (PGHOST, PGUSER, PGPASSWORD...), MM_SQLSETTINGS_DATASOURCE,
then config.json in the Mattermost directory. MySQL is not supported.
EOF
}

# --- Arguments --------------------------------------------------------------

ARGS=()
OPT_YES=false OPT_JSON=false OPT_DRY_RUN=false OPT_TOKEN=false
OPT_INCLUDE_THREADS=false OPT_INCLUDE_PRIVATE=false
OPT_TEAM="" OPT_USER="" OPT_CHANNEL="" OPT_BEFORE="" OPT_INACTIVE=""
OPT_FORMAT="" OPT_OUTPUT="" OPT_MESSAGE="" OPT_EMOJI=""
OPT_FULL=false OPT_SKIP_FILES=false
OPT_SERVER_DIR="" OPT_DATA_DIR="" OPT_OLDER_THAN=""
OPT_FOR="" OPT_AT="" OPT_IN="" OPT_SINCE="" OPT_CANCEL="" OPT_REVOKE="" OPT_KEYWORDS=""
OPT_MINE=false OPT_NO_NOTIFY=false OPT_BLANK_THREADS=false
PATCH=()
FILES=()

# parse_args MAX_POSITIONAL "allowed flags" "$@"; MAX_POSITIONAL -1 = no limit
parse_args() {
  local max="$1" allowed=" $2 " flag value
  shift 2
  while [[ $# -gt 0 ]]; do
    flag="$1"
    case "$flag" in
      --) shift; while [[ $# -gt 0 ]]; do ARGS+=("$1"); shift; done; break ;;
      -y) flag="--yes" ;;
      -o) flag="--output" ;;
      -?*) : ;;
      *) ARGS+=("$1"); shift; continue ;;
    esac
    [[ "$allowed" == *" $flag "* ]] || usage_error "Unknown option: $1"
    case "$flag" in
      --yes) OPT_YES=true; shift; continue ;;
      --json) OPT_JSON=true; shift; continue ;;
      --dry-run) OPT_DRY_RUN=true; shift; continue ;;
      --token) OPT_TOKEN=true; shift; continue ;;
      --include-threads) OPT_INCLUDE_THREADS=true; shift; continue ;;
      --include-private) OPT_INCLUDE_PRIVATE=true; shift; continue ;;
      --full) OPT_FULL=true; shift; continue ;;
      --skip-files) OPT_SKIP_FILES=true; shift; continue ;;
      --blank-threads) OPT_BLANK_THREADS=true; shift; continue ;;
      --mine) OPT_MINE=true; shift; continue ;;
      --no-notify) OPT_NO_NOTIFY=true; shift; continue ;;
      --username|--email|--nickname|--first-name|--last-name|--position)
        # An empty value is fine here: it clears the field.
        [[ $# -ge 2 ]] || usage_error "Option $1 needs a value"
        flag="${flag#--}"
        PATCH+=(--arg "${flag/-/_}" "$2")
        shift 2
        continue
        ;;
    esac
    # An empty value would silently widen a filter, so it is refused.
    [[ $# -ge 2 && -n "$2" ]] || usage_error "Option $1 needs a value"
    value="$2"
    case "$flag" in
      --team) OPT_TEAM="$value" ;;
      --user) OPT_USER="$value" ;;
      --channel) OPT_CHANNEL="$value" ;;
      --before) OPT_BEFORE="$value" ;;
      --inactive) OPT_INACTIVE="$value" ;;
      --format) OPT_FORMAT="$value" ;;
      --output) OPT_OUTPUT="$value" ;;
      --message) OPT_MESSAGE="$value" ;;
      --emoji) OPT_EMOJI="$value" ;;
      --server-dir) OPT_SERVER_DIR="$value" ;;
      --data-dir) OPT_DATA_DIR="$value" ;;
      --older-than) OPT_OLDER_THAN="$value" ;;
      --for) OPT_FOR="$value" ;;
      --at) OPT_AT="$value" ;;
      --in) OPT_IN="$value" ;;
      --since) OPT_SINCE="$value" ;;
      --cancel) OPT_CANCEL="$value" ;;
      --revoke) OPT_REVOKE="$value" ;;
      --keyword) OPT_KEYWORDS="$OPT_KEYWORDS$value"$'\n' ;;
      --file) FILES+=("$value") ;;
    esac
    shift 2
  done
  if [[ "$max" -ge 0 && ${#ARGS[@]} -gt "$max" ]]; then
    usage_error "Unexpected argument: ${ARGS[$max]}"
  fi
}

is_days() { [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]]; }

# parse_duration OPTION VALUE: seconds
parse_duration() {
  [[ "$2" =~ ^([1-9][0-9]{0,4})([mhd])$ ]] || usage_error "$1 needs a duration such as 30m, 2h or 1d"
  case "${BASH_REMATCH[2]}" in
    m) echo $((BASH_REMATCH[1] * 60)) ;;
    h) echo $((BASH_REMATCH[1] * 3600)) ;;
    d) echo $((BASH_REMATCH[1] * 86400)) ;;
  esac
}

# Epoch seconds from --at (local time) or --in.
parse_when() {
  local seconds
  if [[ -n "$OPT_IN" && -z "$OPT_AT" ]]; then
    seconds=$(parse_duration --in "$OPT_IN") || exit 2
    echo $(($(date +%s) + seconds))
  elif [[ -n "$OPT_AT" && -z "$OPT_IN" ]]; then
    # Find the UTC time whose local reading is the one given; the second pass
    # settles the days when the clocks change. A round trip refuses 02-31.
    jq -nr --arg at "$OPT_AT" '
      def offset: (localtime | mktime) - .;
      def epoch: strptime("%Y-%m-%d %H:%M") | mktime as $t | ($t - ($t | offset)) as $u | $t - ($u | offset);
      def date: strflocaltime("%Y-%m-%d");
      (now | floor) as $now
      | (if ($at | test("^[0-9]{1,2}:[0-9]{2}$")) then
          (($now | date) + " " + $at | epoch) as $today
          | if $today > $now then $today else ($now + 86400 | date) + " " + $at | epoch end
        else ($at | epoch) as $t
          | if ($t | date) == $at[:10] then $t else error("invalid") end
        end)
      | if . > $now then . else error("past") end' 2>/dev/null \
      || usage_error "--at needs a future time, HH:MM or \"YYYY-MM-DD HH:MM\" (got: $OPT_AT)"
  else
    usage_error "Give a time with either --at or --in"
  fi
}

# Destructive commands never run unattended without --yes.
require_consent_possible() {
  if [[ "$OPT_YES" == true || "$OPT_DRY_RUN" == true || -t 0 ]]; then return 0; fi
  die "Refusing to continue without a terminal to confirm. Pass --yes to skip the confirmation."
}

# confirm WORD PROMPT: true when the user types WORD
confirm() {
  local answer=""
  if [[ "$OPT_YES" == true ]]; then return 0; fi
  read -r -p "$2" answer || true
  if [[ "$answer" == "$1" ]]; then return 0; fi
  info "Not confirmed, nothing changed."
  return 1
}

# --- API --------------------------------------------------------------------

TMP_DIR=""
BODY="" AUTH_HEADER="" HTTP_CODE=""
MM_SERVER="" MM_AUTH="" MM_KIND=""
ME_ID="" ME_NAME="" ME_CREATED=0

cleanup() { if [[ -n "$TMP_DIR" ]]; then rm -rf "$TMP_DIR"; fi; }
trap cleanup EXIT
trap 'echo >&2; echo "Interrupted." >&2; exit 130' INT TERM

setup() {
  local tool
  for tool in curl jq; do
    command -v "$tool" >/dev/null 2>&1 || die "Missing dependency: $tool"
  done
  TMP_DIR=$(mktemp -d)
  BODY="$TMP_DIR/body"
  AUTH_HEADER="$TMP_DIR/auth"
  : > "$AUTH_HEADER"
}

# api METHOD PATH [JSON_FILE]: sets HTTP_CODE, writes the response to $BODY.
# The token goes through a header file so it never shows up in `ps`.
# curl --retry covers timeouts, 429 (honouring Retry-After) and 5xx. RETRIES=0 turns
# it off for a request that must not be repeated blindly.
RETRIES=4
api() {
  local method="$1" path="$2" data="${3:-}"
  : > "$BODY"
  if [[ -n "$data" ]]; then
    HTTP_CODE=$(curl -sS --max-time 60 --retry "$RETRIES" -o "$BODY" -D "$TMP_DIR/headers" -w '%{http_code}' \
      -X "$method" -H "@$AUTH_HEADER" -H "X-Requested-With: XMLHttpRequest" \
      -H "Content-Type: application/json" --data-binary "@$data" \
      "$MM_SERVER/api/v4$path" </dev/null) || HTTP_CODE="000"
  else
    HTTP_CODE=$(curl -sS --max-time 60 --retry "$RETRIES" -o "$BODY" -D "$TMP_DIR/headers" -w '%{http_code}' \
      -X "$method" -H "@$AUTH_HEADER" -H "X-Requested-With: XMLHttpRequest" \
      "$MM_SERVER/api/v4$path" </dev/null) || HTTP_CODE="000"
  fi
}

api_ok() { [[ "$HTTP_CODE" == 2?? ]]; }

# api_done: a change was made. A sign-in page may come with a 200 too.
api_done() { api_ok && jq -e 'type == "object"' "$BODY" >/dev/null 2>&1; }

# api_wait ATTEMPT: after a failure that may pass, wait as curl --retry does. 1 when
# another attempt is useless.
api_wait() {
  local delay
  case "$HTTP_CODE" in 000|408|429|500|502|503|504) : ;; *) return 1 ;; esac
  if [[ "$1" -gt 4 ]]; then return 1; fi
  delay=$(awk 'tolower($1) == "retry-after:" { print $2; exit }' "$TMP_DIR/headers" | tr -d '\r')
  [[ "$delay" =~ ^[0-9]{1,4}$ ]] || delay=$((1 << ($1 - 1)))
  sleep "$delay"
}

error_message() {
  local message
  message=$(jq -r "$JQ_LIB"' .message // empty | clean' "$BODY" 2>/dev/null) || message=""
  if [[ -z "$message" ]] && api_ok; then message="unexpected answer from the server"; fi
  echo "${message:-no details}"
}

require_ok() {
  if [[ "$HTTP_CODE" == 401 ]]; then
    die "Session expired or invalid token. Run '$PROG login'."
  fi
  api_ok || die "$1 (HTTP $HTTP_CODE): $(error_message)"
  jq -e 'true' "$BODY" >/dev/null 2>&1 || die "$1: the server did not answer with JSON. Check the URL: $MM_SERVER"
}

# fetch PATH WHAT: GET or die
fetch() { api GET "$1"; require_ok "Cannot load $2"; }

# save_file ID DESTINATION SIZE: 1, with the reason in FILE_ERROR, unless the whole
# file is there. SIZE is the one the server recorded, or - to ask for it: an error
# page or a cut download must not pass for the file. The API gives no checksum.
FILE_ERROR=""
save_file() {
  local size="$3" actual
  if [[ "$size" == - ]]; then
    api GET "/files/$1/info"
    size=""
    if api_ok; then size=$(jq -r --arg id "$1" 'select(.id == $id) | .size | numbers' "$BODY" 2>/dev/null) || size=""; fi
    if [[ -z "$size" ]]; then FILE_ERROR="HTTP $HTTP_CODE, its size is unknown"; return 1; fi
  fi
  : > "$2.part"
  HTTP_CODE=$(curl -sS --retry 4 --connect-timeout 30 --speed-limit 1 --speed-time 60 \
    -o "$2.part" -w '%{http_code}' -H "@$AUTH_HEADER" "$MM_SERVER/api/v4/files/$1" </dev/null) || HTTP_CODE="000"
  actual=$(wc -c < "$2.part" | tr -d ' ')
  if ! api_ok; then
    FILE_ERROR="HTTP $HTTP_CODE"
  elif [[ "$actual" != "$size" ]]; then
    FILE_ERROR="received $actual bytes instead of $size"
  elif mv "$2.part" "$2"; then
    return 0
  else
    FILE_ERROR="cannot write it"
  fi
  rm -f "$2.part"
  return 1
}

# upload_file CHANNEL_ID FILE: the response is in $BODY
upload_file() {
  local file="$2" name
  name=$(jq -rn --arg n "$(basename "$file")" '$n | @uri')
  if [[ "$file" != /* ]]; then file="./$file"; fi
  # --globoff: curl expands {} and [] in the names of uploaded files otherwise.
  HTTP_CODE=$(curl -sS --globoff --connect-timeout 30 --speed-limit 1 --speed-time 60 \
    -o "$BODY" -w '%{http_code}' -X POST -H "@$AUTH_HEADER" -H "X-Requested-With: XMLHttpRequest" \
    -H "Content-Type: application/octet-stream" -T "$file" \
    "$MM_SERVER/api/v4/files?channel_id=$1&filename=$name" </dev/null) || HTTP_CODE="000"
  require_ok "Cannot upload $2"
}

# --- Session ----------------------------------------------------------------

check_url() {
  case "$1" in
    https://?*|http://localhost|http://localhost:*|http://127.0.0.1|http://127.0.0.1:*) : ;;
    *) die "The server URL must start with https:// (got: $1)" ;;
  esac
}

set_auth() {
  [[ "$1" != *[[:space:]]* && -n "$1" ]] || die "Invalid token"
  MM_AUTH="$1"
  printf 'Authorization: Bearer %s\n' "$1" > "$AUTH_HEADER"
}

read_config() {
  local key value
  MM_SERVER="" MM_AUTH="" MM_KIND=""
  [[ -f "$CONFIG_FILE" ]] || return 1
  while IFS='=' read -r key value; do
    case "$key" in
      url) MM_SERVER="$value" ;;
      token) MM_AUTH="$value" ;;
      kind) MM_KIND="$value" ;;
    esac
  done < "$CONFIG_FILE"
  [[ -n "$MM_SERVER" && -n "$MM_AUTH" ]]
}

load_me() {
  fetch "/users/me" "your account"
  ME_ID=$(jq -r '.id' "$BODY")
  ME_NAME=$(jq -r '.username' "$BODY")
  ME_CREATED=$(jq -r '.create_at // 0' "$BODY")
  [[ ${#ME_ID} -eq 26 ]] || die "Unexpected answer from the server. Check the URL: $MM_SERVER"
}

# Server and token, without calling the server.
load_session() {
  if [[ -n "${MM_TOKEN:-}" ]]; then
    [[ -n "${MM_URL:-}" ]] || die "MM_TOKEN is set but MM_URL is not"
    MM_SERVER="${MM_URL%/}"
    MM_AUTH="$MM_TOKEN"
  else
    read_config || die "Not logged in. Run '$PROG login', or set MM_URL and MM_TOKEN."
    # Never send the saved token to another server.
    if [[ -n "${MM_URL:-}" && "${MM_URL%/}" != "$MM_SERVER" ]]; then
      die "MM_URL differs from the saved session ($MM_SERVER). Set MM_TOKEN too, or run '$PROG login'."
    fi
  fi
  check_url "$MM_SERVER"
  set_auth "$MM_AUTH"
}

connect() { load_session; load_me; }

cmd_login() {
  local url user password="" code="" token="" kind="session" tmp
  parse_args 1 "--user --token" "$@"
  url="${ARGS[0]:-${MM_URL:-}}"
  if [[ -z "$url" ]]; then read -r -p "Server URL: " url || true; fi
  MM_SERVER="${url%/}"
  check_url "$MM_SERVER"

  if [[ "$OPT_TOKEN" == true ]]; then
    kind="token"
    IFS= read -r -s -p "Token: " token || true
    echo >&2
  else
    user="$OPT_USER"
    if [[ -z "$user" ]]; then read -r -p "Username or email: " user || true; fi
    IFS= read -r -s -p "Password: " password || true
    echo >&2
    while true; do
      # printf is a builtin: the password does not reach the process list.
      printf '%s\n%s\n%s' "$user" "$code" "$password" | jq -Rs '
        split("\n") | {login_id: .[0], token: .[1], password: (.[2:] | join("\n"))}' > "$TMP_DIR/login"
      api POST "/users/login" "$TMP_DIR/login"
      rm -f "$TMP_DIR/login"
      if [[ -z "$code" ]] && ! api_ok && jq -e '.id | test("mfa")' "$BODY" >/dev/null 2>&1; then
        read -r -p "MFA code: " code || true
        if [[ -n "$code" ]]; then continue; fi
      fi
      break
    done
    api_ok || die "Login failed (HTTP $HTTP_CODE): $(error_message)"
    token=$(awk 'tolower($1) == "token:" { print $2; exit }' "$TMP_DIR/headers" | tr -d '\r')
    [[ -n "$token" ]] || die "Login succeeded but the server returned no session token"
  fi

  set_auth "$token"
  load_me
  mkdir -p "$CONFIG_DIR"
  tmp=$(mktemp "$CONFIG_DIR/config.XXXXXX")
  printf 'url=%s\ntoken=%s\nkind=%s\n' "$MM_SERVER" "$MM_AUTH" "$kind" > "$tmp"
  mv -f "$tmp" "$CONFIG_FILE"
  echo "Logged in to $MM_SERVER as @$ME_NAME"
}

cmd_logout() {
  parse_args 0 "" "$@"
  if ! read_config; then
    rm -f "$CONFIG_FILE"
    echo "Not logged in."
    return 0
  fi
  if [[ "$MM_KIND" == session ]]; then
    check_url "$MM_SERVER"
    set_auth "$MM_AUTH"
    api POST "/users/logout"
    if ! api_done && [[ "$HTTP_CODE" != 401 ]]; then
      rm -f "$CONFIG_FILE"
      die "The session is forgotten here, but the server did not revoke it (HTTP $HTTP_CODE). Revoke it from another device."
    fi
  fi
  rm -f "$CONFIG_FILE"
  echo "Logged out of $MM_SERVER"
}

cmd_whoami() {
  parse_args 0 "--json" "$@"
  connect
  if [[ "$OPT_JSON" == true ]]; then
    jq --arg url "$MM_SERVER" '{id, username, email, url: $url}' "$BODY"
  else
    echo "@$ME_NAME on $MM_SERVER"
  fi
}

# --- Teams, users and channels ----------------------------------------------

TEAMS="" CHANNELS="" USERS=""
TEAM_ID="" TEAM_NAME=""
CHANNEL_ID="" CHANNEL_LABEL=""

load_teams() {
  TEAMS="$TMP_DIR/teams.json"
  fetch "/users/me/teams" "your teams"
  cp "$BODY" "$TEAMS"
}

# Sets TEAM_ID and TEAM_NAME from a name, display name or ID.
resolve_team() {
  local matches="$TMP_DIR/matches"
  jq -r --arg t "$1" '
    [.[] | select(.id == $t)] as $exact
    | (if ($exact | length) > 0 then $exact
       else map(select(.name == $t or (.display_name | ascii_downcase) == ($t | ascii_downcase))) end)[]
    | [.id, .name] | @tsv' "$TEAMS" > "$matches"
  case "$(count_lines "$matches")" in
    0) die "You are not in a team named '$1'. See '$PROG teams'." ;;
    1) IFS=$'\t' read -r TEAM_ID TEAM_NAME < "$matches" ;;
    *) die "Several teams match '$1', use an ID: $(awk -F '\t' '{ print $2 " (" $1 ")" }' "$matches" | paste -sd ' ' -)" ;;
  esac
}

apply_team_option() { if [[ -n "$OPT_TEAM" ]]; then resolve_team "$OPT_TEAM"; fi; }

# load_users IDS_JSON_FILE: $USERS becomes an {id: username} object
load_users() {
  local ids="$1" total start=0
  USERS="$TMP_DIR/users.json"
  echo '{}' > "$USERS"
  total=$(jq 'length' "$ids")
  while (( start < total )); do
    jq -c --argjson s "$start" '.[$s:$s + 100]' "$ids" > "$TMP_DIR/ids"
    api POST "/users/ids" "$TMP_DIR/ids"
    require_ok "Cannot load usernames"
    jq --slurpfile known "$USERS" '$known[0] + (map({(.id): .username}) | add // {})' "$BODY" > "$TMP_DIR/users.new"
    mv "$TMP_DIR/users.new" "$USERS"
    start=$((start + 100))
  done
}

# Every channel you are in, each with a readable `label`: team/name, @user for a
# direct message, the member names for a group message.
load_channels() {
  local query="${1:-}"
  if [[ -z "$TEAMS" ]]; then load_teams; fi
  CHANNELS="$TMP_DIR/channels.json"
  # This endpoint is not paginated: one call returns everything.
  fetch "/users/me/channels$query" "your channels"
  cp "$BODY" "$TMP_DIR/channels.raw"
  jq --arg me "$ME_ID" '[.[] | select(.type == "D") | .name | split("__")
    | if .[0] == $me then .[1] else .[0] end] | unique' "$TMP_DIR/channels.raw" > "$TMP_DIR/dm_ids"
  load_users "$TMP_DIR/dm_ids"
  jq --arg me "$ME_ID" --slurpfile teams "$TEAMS" --slurpfile users "$USERS" '
    ($teams[0] | map({(.id): .name}) | add // {}) as $t
    | map(. + {label: (
        if .type == "D" then
          (.name | split("__") | if .[0] == $me then .[1] else .[0] end) as $id
          | "@" + ($users[0][$id] // $id)
        elif .type == "G" then .display_name
        else ($t[.team_id] // "?") + "/" + .name end),
        team_name: ($t[.team_id] // $teams[0][0].name)})
    | sort_by(.type == "D" or .type == "G", .label)' "$TMP_DIR/channels.raw" > "$CHANNELS"
  if [[ -n "$TEAM_ID" ]]; then
    jq --arg team "$TEAM_ID" 'map(select(.team_id == $team))' "$CHANNELS" > "$TMP_DIR/channels.team"
    mv "$TMP_DIR/channels.team" "$CHANNELS"
  fi
}

# Sets CHANNEL_ID and CHANNEL_LABEL. An ID or a team/name designates one channel.
# @user only ever designates a direct message: anyone can name a channel "@user".
# Anything else is compared to both names of the channels, and must fit only one.
find_channel() {
  local ref="${1#\~}" matches="$TMP_DIR/matches"
  jq -r --arg r "$ref" '($r | ascii_downcase) as $low
    | [.[] | select(.id == $r or ((.type == "O" or .type == "P") and .label == $r))] as $exact
    | (if $r | startswith("@") then map(select(.type == "D" and (.label | ascii_downcase) == $low))
       elif ($exact | length) > 0 then $exact
       else map(select(.name == $r or (.type != "D" and (.display_name // "" | ascii_downcase) == $low))) end)[]
    | [.id, .label, (if (.type == "O" or .type == "P") and (.label | startswith("?") | not) then .label else .id end)]
    | @tsv' "$CHANNELS" > "$matches"
  case "$(count_lines "$matches")" in
    0) return 1 ;;
    1) IFS=$'\t' read -r CHANNEL_ID CHANNEL_LABEL _ < "$matches" ;;
    *) die "Several channels match '$1', use one of: $(cut -f3 "$matches" | paste -sd ' ' -)" ;;
  esac
}

resolve_channel() {
  find_channel "$1" || die "No channel '$1' among yours. See '$PROG channels'."
}

cmd_teams() {
  parse_args 0 "--json" "$@"
  connect
  load_teams
  if [[ "$OPT_JSON" == true ]]; then
    jq 'map({id, name, display_name})' "$TEAMS"
  else
    jq -r "$JQ_LIB"' sort_by(.name)[] | [.name, (.display_name | clean)] | @tsv' "$TEAMS" | table
  fi
}

cmd_channels() {
  parse_args 0 "--team --json" "$@"
  connect
  load_teams
  apply_team_option
  load_channels
  if [[ "$OPT_JSON" == true ]]; then
    jq 'map({id, label, type, display_name, last_post_at})' "$CHANNELS"
  else
    jq -r "$JQ_LIB"' .[] | [(.label | clean),
      ({O: "public", P: "private", D: "direct", G: "group"}[.type] // .type),
      (if .last_post_at > 0 then .last_post_at | day else "-" end)] | @tsv' "$CHANNELS" | table
  fi
}

# --- History ----------------------------------------------------------------

PAGE_CHANNEL="" PAGE_ANCHOR="" PAGE_NUMBER=0 PAGE_OLDEST=0 PAGE_HIDDEN=0 PAGE_ERROR=""
PAGE_RESTARTED=false

# Read the messages of a channel, newest first, each of them once:
#   open_channel ID
#   while next_page; do ... $TMP_DIR/page ... done
# Every page holds one message per line. The loop ends after the last page, or with
# PAGE_ERROR set when the rest could not be read: callers must check it.
# PAGE_OLDEST is the time of the oldest message read, and PAGE_HIDDEN the time of the
# latest one that the server hides because of its plan (0 when it hides nothing).
open_channel() {
  PAGE_CHANNEL="$1" PAGE_ANCHOR="" PAGE_NUMBER=0 PAGE_OLDEST=0 PAGE_HIDDEN=0 PAGE_ERROR=""
  PAGE_RESTARTED=false
  echo '{"seen": [], "here": []}' > "$TMP_DIR/page.state"
}

# `before` skips the messages created in the same millisecond as its message. So the
# anchor is the last message newer than the oldest one: pages overlap a little, and
# `seen` drops the duplicates. When a page holds a single millisecond, the anchor
# stays and the page number moves. `here` lists what came since the anchor: pages of
# the same anchor never overlap, unless the server orders these messages differently
# from one page to the next. A message seen twice then means another one is missing.
next_page() {
  local size new broken hidden anchor
  while true; do
    api GET "/channels/$PAGE_CHANNEL/posts?per_page=200&page=$PAGE_NUMBER${PAGE_ANCHOR:+&before=$PAGE_ANCHOR}"
    if ! api_ok; then PAGE_ERROR="HTTP $HTTP_CODE, $(error_message)"; return 1; fi
    if ! jq -c --slurpfile state "$TMP_DIR/page.state" --arg anchor "$PAGE_ANCHOR" --argjson number "$PAGE_NUMBER" \
        --argjson restarted "$PAGE_RESTARTED" "$JQ_LIB"'
        def set: map({(.): true}) | add // {};
        if is_post_list and (.posts as $p | all(.order[]; $p[.].create_at | type == "number")) then . else error("not posts") end
        | (.posts // {}) as $p | (.order | to_entries | unique_by(.value) | sort_by(.key) | map(.value)) as $order
        | ($state[0].seen | set) as $seen | ($state[0].here | set) as $here
        | [$order[] | select($seen[.] | not)] as $new
        | ([$order[] | $p[.].create_at] | min) as $oldest
        | ([$order[] | $p[.] | select(.create_at > $oldest)] | min_by(.create_at) | .id) as $next
        | {size: ($order | length), new: $new, oldest: ($oldest // 0), hidden: (.first_inaccessible_post_time // 0),
           broken: ($number > 0 and any($order[]; $here[.]))}
          + if $next then {anchor: $next, here: [], seen: ([$order[] | select($p[.].create_at == $oldest)]
              + if $restarted then $state[0].seen else [] end)}
            else {anchor: $anchor, seen: ($state[0].seen + $new), here: ($state[0].here + $order)} end' \
        "$BODY" > "$TMP_DIR/page.new" 2>/dev/null \
      || [[ ! -s "$TMP_DIR/page.new" ]] \
      || ! jq -c --slurpfile state "$TMP_DIR/page.new" '(.posts // {}) as $p | $state[0].new[] | $p[.]' "$BODY" > "$TMP_DIR/page"; then
      PAGE_ERROR="the server did not answer with a list of messages"
      return 1
    fi
    IFS=' ' read -r size new broken PAGE_OLDEST hidden anchor < <(jq -r \
      '"\(.size) \(.new | length) \(.broken) \(.oldest) \(.hidden) \(.anchor)"' "$TMP_DIR/page.new")
    if [[ "$hidden" -gt "$PAGE_HIDDEN" ]]; then PAGE_HIDDEN="$hidden"; fi
    if [[ "$broken" == true && -z "$PAGE_ANCHOR" && "$PAGE_RESTARTED" == false ]]; then
      # Without an anchor, new messages shift the pages. They also provide an anchor.
      PAGE_RESTARTED=true PAGE_NUMBER=0
      jq -c '.here = []' "$TMP_DIR/page.state" > "$TMP_DIR/page.new"
      mv "$TMP_DIR/page.new" "$TMP_DIR/page.state"
      continue
    fi
    mv "$TMP_DIR/page.new" "$TMP_DIR/page.state"
    if [[ "$broken" == true ]]; then
      PAGE_ERROR="the server repeats messages sent at the same time, others may be missing"
      return 1
    fi
    if [[ "$size" -eq 0 ]]; then return 1; fi
    if [[ "$anchor" == "$PAGE_ANCHOR" ]]; then PAGE_NUMBER=$((PAGE_NUMBER + 1)); else PAGE_NUMBER=0; fi
    PAGE_ANCHOR="$anchor"
    if [[ "$new" -gt 0 ]]; then return 0; fi
  done
}

# require_history WHAT: stop here when the loop over next_page ended too early.
require_history() {
  if [[ -z "$PAGE_ERROR" ]]; then return 0; fi
  progress_end
  if [[ "$HTTP_CODE" == 401 ]]; then require_ok "Cannot load $1"; fi
  die "Cannot load $1: $PAGE_ERROR"
}

# Posts of $BODY, or die
require_posts() {
  require_ok "$1"
  jq -e "$JQ_LIB is_post_list" "$BODY" >/dev/null 2>&1 || die "$1: the server did not answer with a list of messages"
}

# --- Unread -----------------------------------------------------------------

UNREAD="" COLLAPSED=false

# With collapsed threads, replies count in the threads, not in the channel.
load_collapsed_setting() {
  local value=""
  api GET "/users/me/preferences/display_settings/name/collapsed_reply_threads"
  # The server answers 400 when this preference was never set.
  if [[ "$HTTP_CODE" != 400 && "$HTTP_CODE" != 404 ]]; then
    require_ok "Cannot load your display settings"
    value=$(jq -r '.value // empty' "$BODY")
  fi
  api GET "/config/client?format=old"
  require_ok "Cannot load the server settings"
  COLLAPSED=$(jq -r --arg pref "$value" '(.CollapsedThreads // "disabled") as $s
    | if $s == "always_on" then true elif $s == "disabled" then false
      elif $pref != "" then $pref == "on" else $s == "default_on" end' "$BODY")
}

# Channels with their unread counters. `unread` follows what the app shows,
# `stale` is true as soon as anything at all is left to mark as read.
load_unread() {
  local team
  load_collapsed_setting
  : > "$TMP_DIR/members"
  for team in $(jq -r '.[].id' "$TEAMS"); do
    fetch "/users/me/teams/$team/channels/members" "your unread counters"
    jq -c '.[]' "$BODY" >> "$TMP_DIR/members"
  done
  UNREAD="$TMP_DIR/unread.json"
  jq --slurpfile members "$TMP_DIR/members" --argjson collapsed "$COLLAPSED" '
    ($members | map({(.channel_id): .}) | add // {}) as $m
    | map(. as $c | $m[.id] // empty
      | ([$c.total_msg_count - .msg_count, 0] | max) as $all
      | ([($c.total_msg_count_root // 0) - (.msg_count_root // 0), 0] | max) as $root
      | {id: $c.id, label: $c.label,
         unread: (if $collapsed then $root else $all end),
         mentions: (if $collapsed then (.mention_count_root // 0) else .mention_count end),
         muted: (.notify_props.mark_unread == "mention"),
         stale: ($all > 0 or $root > 0 or .mention_count > 0 or (.mention_count_root // 0) > 0)})' \
    "$CHANNELS" > "$UNREAD"
}

# Teams concerned by --team, as "id<TAB>name" lines.
selected_teams() {
  jq -r --arg team "$TEAM_ID" '.[] | select($team == "" or .id == $team) | [.id, .name] | @tsv' "$TEAMS"
}

# Appends one {team, unread, mentions} line per team with unread threads.
load_unread_threads() {
  local id name
  : > "$TMP_DIR/threads.jsonl"
  if [[ "$COLLAPSED" != true ]]; then return 0; fi
  while IFS=$'\t' read -r -u 3 id name; do
    fetch "/users/me/teams/$id/threads?per_page=1&totalsOnly=true" "your threads"
    jq -c --arg team "$name" '{team: $team, unread: (.total_unread_threads // 0),
      mentions: (.total_unread_mentions // 0)} | select(.unread > 0)' "$BODY" >> "$TMP_DIR/threads.jsonl"
  done 3< <(selected_teams)
}

cmd_unread() {
  parse_args 0 "--team --json" "$@"
  connect
  load_teams
  apply_team_option
  load_channels
  load_unread
  load_unread_threads
  jq --slurpfile threads "$TMP_DIR/threads.jsonl" '{
    channels: (map(select(.mentions > 0 or (.unread > 0 and (.muted | not))))
      | sort_by(-.mentions, -.unread) | map(del(.stale))),
    threads: $threads}' "$UNREAD" > "$TMP_DIR/report"
  if [[ "$OPT_JSON" == true ]]; then
    cat "$TMP_DIR/report"
  elif jq -e '(.channels | length) + (.threads | length) == 0' "$TMP_DIR/report" >/dev/null; then
    echo "Nothing unread."
  else
    jq -r "$JQ_LIB"' ["CHANNEL", "UNREAD", "MENTIONS"],
      (.channels[] | [(.label | clean), .unread, .mentions]),
      (.threads[] | [.team + " (threads)", .unread, .mentions]) | @tsv' "$TMP_DIR/report" | table
  fi
}

cmd_read_all() {
  local id label name total index=0 failed=0
  parse_args 0 "--team --dry-run" "$@"
  connect
  load_teams
  apply_team_option
  load_channels
  load_unread
  jq -r "$JQ_LIB"' .[] | select(.stale) | [.id, (.label | clean)] | @tsv' "$UNREAD" > "$TMP_DIR/targets"
  total=$(count_lines "$TMP_DIR/targets")

  if [[ "$OPT_DRY_RUN" == true ]]; then
    load_unread_threads
    cut -f2 "$TMP_DIR/targets"
    jq -r '"\(.team): \(.unread) thread(s)"' "$TMP_DIR/threads.jsonl"
    info "Dry run: $total channel(s) to mark as read, nothing changed."
    return 0
  fi

  while IFS=$'\t' read -r -u 3 id label; do
    index=$((index + 1))
    progress "Marking channels as read: $index/$total"
    jq -n --arg id "$id" '{channel_id: $id, prev_channel_id: ""}' > "$TMP_DIR/view"
    api POST "/channels/members/me/view" "$TMP_DIR/view"
    if [[ "$HTTP_CODE" == 401 ]]; then progress_end; require_ok "Cannot mark $label as read"; fi
    if ! api_done; then
      progress_end
      warn "$label: HTTP $HTTP_CODE, $(error_message)"
      failed=$((failed + 1))
    fi
  done 3< "$TMP_DIR/targets"
  progress_end

  while IFS=$'\t' read -r -u 3 id name; do
    api PUT "/users/me/teams/$id/threads/read"
    # Servers without collapsed threads refuse this call; there is nothing to mark.
    if ! api_done && [[ "$COLLAPSED" == true ]]; then
      warn "Threads of $name: HTTP $HTTP_CODE, $(error_message)"
      failed=$((failed + 1))
    fi
  done 3< <(selected_teams)

  [[ "$failed" -eq 0 ]] || die "$failed item(s) could not be marked as read"
  echo "Marked $total channel(s) and all threads as read."
}

# --- Digest and notifications -----------------------------------------------

cmd_digest() {
  local cutoff since out id hidden=false
  parse_args 0 "--since --output --team" "$@"
  since=$(parse_duration --since "${OPT_SINCE:-24h}") || exit 2
  if [[ -n "$OPT_OUTPUT" && -e "$OPT_OUTPUT" ]]; then die "$OPT_OUTPUT already exists"; fi
  connect
  load_teams
  apply_team_option
  load_channels
  load_unread
  cutoff=$((($(date +%s) - since) * 1000))
  : > "$TMP_DIR/recent"
  for id in $(jq -r --argjson c "$cutoff" '.[] | select(.last_post_at >= $c) | .id' "$CHANNELS"); do
    # Page by page: with `since`, the server returns 1000 messages at most, in any order.
    open_channel "$id"
    while next_page; do
      jq -c "$JQ_LIB"' select(.create_at >= $c and (.delete_at // 0) == 0 and .user_id != $me)
        | select(is_system | not)' --arg me "$ME_ID" --argjson c "$cutoff" "$TMP_DIR/page" >> "$TMP_DIR/recent"
      if [[ "$PAGE_OLDEST" -lt "$cutoff" ]]; then break; fi
    done
    require_history "recent messages"
    if [[ "$PAGE_HIDDEN" -ge "$cutoff" ]]; then hidden=true; fi
  done
  jq -s 'map(.user_id) | unique' "$TMP_DIR/recent" > "$TMP_DIR/authors"
  load_users "$TMP_DIR/authors"
  out="$TMP_DIR/digest.md"
  jq -rs "$JQ_LIB"' ($members | map({(.channel_id): .}) | add // {}) as $m
    | ($channels[0] | map({(.id): .}) | add // {}) as $c
    | unique_by(.id) | map(. as $p | $c[.channel_id] as $channel | $m[.channel_id] as $member
      | mentions($me) as $mentioned | ($channel.type == "D" or $channel.type == "G") as $direct
      | . + {channel: $channel, mentioned: $mentioned}
      | select($mentioned or $direct
          or (.create_at > ($member.last_viewed_at // 0) and $member.notify_props.mark_unread != "mention")))
    | "# Mattermost digest, last \($since)", "",
      (if length == 0 then "Nothing new." else empty end),
      (group_by(.channel_id) | sort_by((map(select(.mentioned)) | length | -.), .[0].channel.label)[]
        | "## \(.[0].channel.label | clean)", "",
          (sort_by(.create_at)[]
            | "- **@\($users[0][.user_id] // .user_id)** \(.create_at | local_day)"
              + (if .mentioned then " (mention)" else "" end)
              + " [link](\($url)/\(.channel.team_name)/pl/\(.id))",
              (.message | clean | split("\n")[] | "  > " + .),
              (attachments | "  > Attachment: \(.name | clean)")), "")' \
    --arg me "$ME_NAME" --arg url "$MM_SERVER" --arg since "${OPT_SINCE:-24h}" \
    --slurpfile members "$TMP_DIR/members" --slurpfile channels "$CHANNELS" --slurpfile users "$USERS" \
    "$TMP_DIR/recent" > "$out"
  if [[ -n "$OPT_OUTPUT" ]]; then
    save_output "$out"
    info "Digest saved in $OPT_OUTPUT"
  else
    cat "$out"
  fi
  if [[ "$hidden" == true ]]; then die "The server hides part of these messages: the digest is incomplete."; fi
}

# notify TITLE TEXT
notify() {
  if [[ "$OPT_NO_NOTIFY" == true ]]; then return 0; fi
  if command -v osascript >/dev/null 2>&1; then
    osascript -e 'on run argv' -e 'display notification (item 2 of argv) with title (item 1 of argv)' \
      -e 'end run' -- "$1" "$2" >/dev/null 2>&1 || true
  elif command -v notify-send >/dev/null 2>&1; then
    notify-send -- "$1" "$2" >/dev/null 2>&1 || true
  fi
}

WATCH_SEEN=""

# One round. Every time comes from the server, so clocks need not agree. Returns 1
# on any failure without moving WATCH_SEEN: the next round picks everything up.
watch_round() {
  local latest id
  api GET "/users/me/channels"
  api_ok || return 1
  latest=$(jq '[.[].last_post_at] | max // 0' "$BODY" 2>/dev/null) || return 1
  if [[ -z "$WATCH_SEEN" ]]; then WATCH_SEEN="$latest"; fi
  if [[ "$latest" -le "$WATCH_SEEN" ]]; then return 0; fi
  cp "$BODY" "$TMP_DIR/watched"
  : > "$TMP_DIR/new"
  for id in $(jq -r --argjson t "$WATCH_SEEN" '.[] | select(.last_post_at > $t) | .id' "$TMP_DIR/watched"); do
    api GET "/channels/$id/posts?since=$WATCH_SEEN"
    api_ok || return 1
    if jq -e '(.order | length) >= 1000' "$BODY" >/dev/null 2>&1; then
      warn "Too many new messages at once in a channel: some alerts may be missing."
    fi
    jq -c "$JQ_LIB"' ($keywords | ascii_downcase | split("\n") | map(select(. != ""))) as $words
      | ($watched[0][] | select(.id == $id)) as $channel
      | .posts[] | select(.create_at > $from and .create_at <= $to and .user_id != $me_id)
      | select((.delete_at // 0) == 0 and (is_system | not))
      | (.message | ascii_downcase) as $text
      | select($channel.type == "D" or $channel.type == "G" or mentions($me)
          or any($words[]; . as $w | $text | contains($w)))
      | {user_id, create_at, message, where: (if $channel.type == "D" then "" else $channel.display_name end)}' \
      --arg id "$id" --arg me "$ME_NAME" --arg me_id "$ME_ID" --arg keywords "$OPT_KEYWORDS" \
      --argjson from "$WATCH_SEEN" --argjson to "$latest" --slurpfile watched "$TMP_DIR/watched" \
      "$BODY" >> "$TMP_DIR/new" || return 1
  done
  if [[ -s "$TMP_DIR/new" ]]; then
    jq -s 'map(.user_id) | unique' "$TMP_DIR/new" > "$TMP_DIR/ids"
    api POST "/users/ids" "$TMP_DIR/ids"
    api_ok || return 1
    jq -rs "$JQ_LIB"' ($users[0] | map({(.id): .username}) | add // {}) as $u | sort_by(.create_at)[]
      | ["@" + ($u[.user_id] // "?") + (if .where == "" then "" else " in " + (.where | clean) end),
         (.message | clean | gsub("\\s+"; " ") | if . == "" then "(attachment)" else .[:200] end)] | @tsv' \
      --slurpfile users "$BODY" "$TMP_DIR/new" > "$TMP_DIR/alerts" || return 1
    while IFS=$'\t' read -r -u 3 title text; do
      printf '%s  %s: %s\n' "$(date '+%H:%M')" "$title" "$text"
      notify "$title" "$text"
    done 3< "$TMP_DIR/alerts"
  fi
  WATCH_SEEN="$latest"
}

cmd_watch() {
  local title text failing=false
  parse_args 0 "--keyword --no-notify" "$@"
  connect
  info "Watching $MM_SERVER as @$ME_NAME. Press Ctrl-C to stop."
  while true; do
    if watch_round; then
      if [[ "$failing" == true ]]; then info "Connected again."; fi
      failing=false
    else
      if [[ "$HTTP_CODE" == 401 ]]; then require_ok "Cannot watch"; fi
      if [[ "$failing" == false ]]; then info "The server does not answer (HTTP $HTTP_CODE), retrying."; fi
      failing=true
    fi
    sleep 30 &
    wait $!
  done
}

# --- Messages ---------------------------------------------------------------

# Sets TEXT from the arguments after the target, or from standard input.
TEXT=""
read_text() {
  if [[ ${#ARGS[@]} -ge 2 ]]; then
    TEXT="${ARGS[*]:1}"
  else
    if [[ -t 0 ]]; then info "Type the message, then Ctrl-D:"; fi
    TEXT=$(cat)
  fi
  [[ "$TEXT" == *[![:space:]]* ]] || die "The message is empty"
}

# Like resolve_channel, but opens the direct channel of a @user if needed. A dry run
# only checks that the user exists.
resolve_target() {
  local name user_id
  if find_channel "$1"; then return 0; fi
  [[ "$1" == @?* ]] || die "No channel '$1' among yours. See '$PROG channels'."
  CHANNEL_LABEL="$1"
  name=$(jq -rn --arg u "${1#@}" '$u | ascii_downcase')
  fetch "/users/username/$(jq -rn --arg u "$name" '$u | @uri')" "user $1"
  user_id=$(jq -r --arg u "$name" 'select((.username | ascii_downcase) == $u) | .id' "$BODY" 2>/dev/null) || user_id=""
  [[ ${#user_id} -eq 26 ]] || die "Cannot load user $1: unexpected answer from the server"
  if [[ "$OPT_DRY_RUN" == true ]]; then return 0; fi
  jq -n --arg a "$ME_ID" --arg b "$user_id" '[$a, $b]' > "$TMP_DIR/direct"
  api POST "/channels/direct" "$TMP_DIR/direct"
  require_ok "Cannot open a direct channel with $1"
  CHANNEL_ID=$(jq -r --arg a "$ME_ID" --arg b "$user_id" '
    select(.type == "D" and (.name | split("__") | sort) == ([$a, $b] | sort)) | .id' "$BODY" 2>/dev/null) || CHANNEL_ID=""
  [[ ${#CHANNEL_ID} -eq 26 ]] || die "Cannot open a direct channel with $1: unexpected answer from the server"
}

cmd_send() {
  local file
  parse_args -1 "--file --team" "$@"
  [[ ${#ARGS[@]} -ge 1 ]] || usage_error "send needs a channel or a @user"
  [[ ${#FILES[@]} -le 10 ]] || usage_error "A message holds 10 files at most"
  if [[ ${#FILES[@]} -gt 0 ]]; then
    for file in "${FILES[@]}"; do [[ -f "$file" && -r "$file" ]] || die "Cannot read the file: $file"; done
  fi
  if [[ ${#FILES[@]} -eq 0 || ${#ARGS[@]} -ge 2 ]]; then read_text; fi
  connect
  load_teams
  apply_team_option
  load_channels
  resolve_target "${ARGS[0]}"
  : > "$TMP_DIR/file_ids"
  if [[ ${#FILES[@]} -gt 0 ]]; then
    for file in "${FILES[@]}"; do
      upload_file "$CHANNEL_ID" "$file"
      jq -er '.file_infos[0].id' "$BODY" >> "$TMP_DIR/file_ids" || die "Cannot upload $file: unexpected answer from the server"
    done
  fi
  # The server drops duplicates of a pending_post_id, so a retry cannot post twice.
  printf '%s' "$TEXT" | jq -Rs --arg c "$CHANNEL_ID" --arg p "$ME_ID:$(date +%s)$$" \
    --rawfile files "$TMP_DIR/file_ids" \
    '{channel_id: $c, message: ., pending_post_id: $p, file_ids: ($files | split("\n") | map(select(. != "")))}' \
    > "$TMP_DIR/post"
  api POST "/posts" "$TMP_DIR/post"
  require_ok "Cannot send the message"
  echo "Sent to $CHANNEL_LABEL"
}

# Your scheduled messages, in $TMP_DIR/report.
load_scheduled() {
  local id
  : > "$TMP_DIR/scheduled"
  while IFS=$'\t' read -r -u 3 id _; do
    fetch "/posts/scheduled/team/$id?includeDirectChannels=true" "your scheduled messages"
    jq -c --arg id "$id" 'if has($id) then .[] | arrays | .[] else error("no list") end' "$BODY" \
      >> "$TMP_DIR/scheduled" 2>/dev/null || die "Cannot load your scheduled messages: unexpected answer from the server"
  done 3< <(selected_teams)
  jq -s --slurpfile channels "$CHANNELS" '($channels[0] | map({(.id): .label}) | add // {}) as $c
    | unique_by(.id) | sort_by(.scheduled_at)
    | map({id, scheduled_at, channel: ($c[.channel_id] // .channel_id), message})' \
    "$TMP_DIR/scheduled" > "$TMP_DIR/report"
}

print_scheduled() {
  jq -r "$JQ_LIB"' .[] | [.id, (.scheduled_at | local_day), (.channel | clean),
    (.message | clean | gsub("\n"; " ") | .[:60])] | @tsv' "$1" | table
}

cmd_schedule() {
  local at
  parse_args -1 "--at --in --team --json --cancel --dry-run --yes" "$@"
  if [[ -n "$OPT_CANCEL" ]]; then
    [[ ${#ARGS[@]} -eq 0 && "$OPT_CANCEL" =~ ^[a-z0-9]{26}$ ]] || usage_error "--cancel needs the ID of a scheduled message"
    require_consent_possible
  elif [[ ${#ARGS[@]} -gt 0 ]]; then
    at=$(parse_when) || exit 2
    read_text
  elif [[ -n "$OPT_AT$OPT_IN" ]]; then
    usage_error "schedule needs a channel or a @user"
  fi
  connect
  load_teams
  apply_team_option
  load_channels
  if [[ ${#ARGS[@]} -gt 0 ]]; then
    resolve_target "${ARGS[0]}"
    if [[ "$OPT_DRY_RUN" == true ]]; then
      info "Dry run: message for $CHANNEL_LABEL at $(jq -nr "$JQ_LIB"" $at * 1000 | local_day"), nothing scheduled."
      return 0
    fi
    printf '%s' "$TEXT" | jq -Rs --arg c "$CHANNEL_ID" --arg u "$ME_ID" --argjson at "$at" \
      '{channel_id: $c, user_id: $u, message: ., scheduled_at: ($at * 1000)}' > "$TMP_DIR/post"
    # A lost answer may hide a success, and nothing tells the server it is a retry.
    RETRIES=0
    api POST "/posts/schedule" "$TMP_DIR/post"
    RETRIES=4
    require_ok "Cannot schedule the message"
    echo "Scheduled for $(jq -nr "$JQ_LIB"" $at * 1000 | local_day") to $CHANNEL_LABEL"
    return 0
  fi
  load_scheduled
  if [[ -n "$OPT_CANCEL" ]]; then
    jq --arg id "$OPT_CANCEL" 'map(select(.id == $id))' "$TMP_DIR/report" > "$TMP_DIR/cancel"
    [[ "$(jq 'length' "$TMP_DIR/cancel")" == 1 ]] || die "No scheduled message has the ID $OPT_CANCEL. See '$PROG schedule'."
    print_scheduled "$TMP_DIR/cancel"
    if [[ "$OPT_DRY_RUN" == true ]]; then info "Dry run: 1 scheduled message to cancel, nothing changed."; return 0; fi
    confirm y "Cancel this scheduled message? [y/N] " || return 0
    api DELETE "/posts/schedule/$OPT_CANCEL"
    require_ok "Cannot cancel"
    echo "Cancelled."
  elif [[ "$OPT_JSON" == true ]]; then
    cat "$TMP_DIR/report"
  elif [[ "$(jq 'length' "$TMP_DIR/report")" == 0 ]]; then
    echo "Nothing scheduled."
  else
    print_scheduled "$TMP_DIR/report"
  fi
}

cmd_remind() {
  local post at
  parse_args 1 "--at --in" "$@"
  [[ ${#ARGS[@]} -eq 1 ]] || usage_error "remind needs the link of a message"
  post="${ARGS[0]%/}"
  post="${post##*/}"
  [[ "$post" =~ ^[a-z0-9]{26}$ ]] || usage_error "Not a message link or ID: ${ARGS[0]}"
  at=$(parse_when) || exit 2
  connect
  # The server accepts unknown posts silently.
  fetch "/posts/$post" "this message"
  jq -n --argjson at "$at" '{target_time: $at}' > "$TMP_DIR/reminder"
  api POST "/users/me/posts/$post/reminder" "$TMP_DIR/reminder"
  require_ok "Cannot set the reminder"
  echo "Reminder set for $(jq -nr "$JQ_LIB"" $at * 1000 | local_day")"
}

# Print $TMP_DIR/results, an array of posts, with names and links.
print_posts() {
  jq 'map(.user_id) | unique' "$TMP_DIR/results" > "$TMP_DIR/authors"
  load_users "$TMP_DIR/authors"
  jq --arg url "$MM_SERVER" --slurpfile users "$USERS" --slurpfile channels "$CHANNELS" --slurpfile teams "$TEAMS" '
    ($channels[0] | map({(.id): .}) | add // {}) as $c
    | map(($c[.channel_id] // {label: .channel_id, team_name: $teams[0][0].name}) as $channel
      | {id, create_at, username: ($users[0][.user_id] // .user_id), channel: $channel.label, message,
         url: "\($url)/\($channel.team_name)/pl/\(.id)"})' "$TMP_DIR/results" > "$TMP_DIR/report"
  if [[ "$OPT_JSON" == true ]]; then
    cat "$TMP_DIR/report"
  elif [[ "$(jq 'length' "$TMP_DIR/report")" == 0 ]]; then
    echo "No message found."
  else
    jq -r "$JQ_LIB"' .[] | "\(.create_at | day)  @\(.username) in \(.channel | clean)",
      (.message | clean | split("\n")[] | "  " + .), "  \(.url)", ""' "$TMP_DIR/report"
  fi
}

cmd_saved() {
  local page=0 total
  parse_args 0 "--json" "$@"
  connect
  load_teams
  load_channels
  : > "$TMP_DIR/found"
  # The server cuts the pages, then leaves out the channels you cannot read anymore:
  # a page may be short, or empty, before the last one. Your preferences tell the count.
  fetch "/users/me/preferences" "your saved messages"
  total=$(jq 'map(select(.category == "flagged_post")) | length' "$BODY" 2>/dev/null) ||
    die "Cannot load your saved messages: the server did not answer with your preferences"
  while [[ $((page * 200)) -lt "$total" ]]; do
    api GET "/users/me/posts/flagged?page=$page&per_page=200"
    require_posts "Cannot load your saved messages"
    jq -c '.posts as $p | .order[] | $p[.]' "$BODY" >> "$TMP_DIR/found"
    page=$((page + 1))
  done
  jq -s 'unique_by(.id) | sort_by(-.create_at)' "$TMP_DIR/found" > "$TMP_DIR/results"
  print_posts
}

cmd_search() {
  local id
  parse_args -1 "--team --json" "$@"
  [[ ${#ARGS[@]} -ge 1 ]] || usage_error "search needs some terms"
  connect
  load_teams
  apply_team_option
  load_channels
  jq -n --arg terms "${ARGS[*]}" '{terms: $terms, is_or_search: false, page: 0, per_page: 100}' > "$TMP_DIR/terms"
  : > "$TMP_DIR/found"
  while IFS=$'\t' read -r -u 3 id _; do
    api POST "/teams/$id/posts/search" "$TMP_DIR/terms"
    require_posts "Search failed"
    jq -c '(.posts // {})[]' "$BODY" >> "$TMP_DIR/found"
  done 3< <(selected_teams)
  # Direct messages come back once per team.
  jq -s 'unique_by(.id) | sort_by(-.create_at)' "$TMP_DIR/found" > "$TMP_DIR/results"
  print_posts
}

# Every message of CHANNEL_ID, newest first, in $TMP_DIR/posts.
read_history() {
  local count=0
  : > "$TMP_DIR/posts"
  open_channel "$CHANNEL_ID"
  while next_page; do
    jq -c "$JQ_LIB"' select((.delete_at // 0) == 0 and (is_system | not))' "$TMP_DIR/page" >> "$TMP_DIR/posts"
    count=$((count + $(count_lines "$TMP_DIR/page")))
    progress "Reading $CHANNEL_LABEL: $count messages"
  done
  require_history "messages of $CHANNEL_LABEL"
  progress_end
}

# After the work: what the server let us read was not everything.
require_whole_history() {
  [[ "$PAGE_HIDDEN" -eq 0 ]] || die "The server hides part of the older history of $CHANNEL_LABEL: the result is incomplete."
}

# Attachments of the posts in a JSON lines file: file ID, post ID, root ID (or -),
# size (or -) and a file name that is unique, sortable and safe.
list_files() {
  jq -r "$JQ_LIB"' . as $post | attachments
    | [.id, $post.id, (if ($post.root_id // "") == "" then "-" else $post.root_id end), (.size // "-"),
       ($post.create_at / 1000 | floor | strftime("%Y%m%d-%H%M%S")) + "_" + .id[:8] + "_"
       + (.name | clean | gsub("[/\\\\\n\t]"; "_") | if length > 50 then .[-50:] else . end)] | @tsv' "$1"
}

cmd_download_files() {
  local dir id name size index=0 total new=0 failed=0
  parse_args 1 "--mine --output --team" "$@"
  [[ ${#ARGS[@]} -eq 1 ]] || usage_error "download-files needs a channel"
  connect
  load_teams
  apply_team_option
  load_channels "?include_deleted=true"
  resolve_channel "${ARGS[0]}"
  dir="${OPT_OUTPUT:-mattermost-files-$(printf '%s' "${CHANNEL_LABEL#@}" | tr -c 'A-Za-z0-9._-' '-')}"
  read_history
  if [[ "$OPT_MINE" == true ]]; then
    jq -c --arg me "$ME_ID" 'select(.user_id == $me)' "$TMP_DIR/posts" > "$TMP_DIR/posts.mine"
    mv "$TMP_DIR/posts.mine" "$TMP_DIR/posts"
  fi
  list_files "$TMP_DIR/posts" | sort -u > "$TMP_DIR/files"
  total=$(count_lines "$TMP_DIR/files")
  if [[ "$total" -eq 0 ]]; then echo "No attachment in $CHANNEL_LABEL."; require_whole_history; return 0; fi
  mkdir -p "$dir"
  while IFS=$'\t' read -r -u 3 id _ _ size name; do
    index=$((index + 1))
    progress "Downloading $index/$total"
    if [[ -e "$dir/$name" ]]; then
      if [[ "$size" == - || "$(wc -c < "$dir/$name" | tr -d ' ')" == "$size" ]]; then continue; fi
      FILE_ERROR="already there with another size, move it away to download it again"
    elif save_file "$id" "$dir/$name" "$size"; then
      new=$((new + 1))
      continue
    fi
    progress_end
    warn "$name: $FILE_ERROR"
    failed=$((failed + 1))
  done 3< "$TMP_DIR/files"
  progress_end
  echo "Downloaded $new new file(s) of $total to $dir"
  [[ "$failed" -eq 0 ]] || die "$failed file(s) could not be downloaded"
  require_whole_history
}

cmd_export() {
  local format out="$TMP_DIR/export"
  parse_args 1 "--format --output --team" "$@"
  [[ ${#ARGS[@]} -eq 1 ]] || usage_error "export needs a channel"
  format="${OPT_FORMAT:-md}"
  case "$format" in md|jsonl) : ;; *) usage_error "Unknown format '$format' (md or jsonl)" ;; esac
  if [[ -n "$OPT_OUTPUT" && -e "$OPT_OUTPUT" ]]; then die "$OPT_OUTPUT already exists"; fi
  connect
  load_teams
  apply_team_option
  load_channels "?include_deleted=true"
  resolve_channel "${ARGS[0]}"

  read_history

  jq -s 'map(.user_id) | unique' "$TMP_DIR/posts" > "$TMP_DIR/authors"
  load_users "$TMP_DIR/authors"
  jq -sc --slurpfile users "$USERS" 'unique_by(.id) | sort_by(.create_at)[]
    | . + {username: ($users[0][.user_id] // .user_id)}' "$TMP_DIR/posts" > "$out.jsonl"
  if [[ "$format" == md ]]; then
    { printf '# %s\n\n' "$CHANNEL_LABEL"
      jq -r "$JQ_LIB"' "**@\(.username)** · \(.create_at | day) UTC"
        + (if (.root_id // "") != "" then " · reply" else "" end), "",
        (.message | clean), "",
        (attachments | "- Attachment: \(.name | clean)", "")' "$out.jsonl"
    } > "$out.md"
  fi
  if [[ -n "$OPT_OUTPUT" ]]; then
    save_output "$out.$format"
    info "Exported $(count_lines "$out.jsonl") messages from $CHANNEL_LABEL to $OPT_OUTPUT"
  else
    cat "$out.$format"
  fi
  require_whole_history
}

# --- Status and notifications -----------------------------------------------

cmd_status() {
  local state emoji end=0
  parse_args 1 "--message --emoji --for" "$@"
  state="${ARGS[0]:-}"
  case "$state" in
    ""|online|away|dnd|offline) : ;;
    clear) [[ -z "$OPT_MESSAGE$OPT_EMOJI$OPT_FOR" ]] || usage_error "'status clear' takes no option" ;;
    *) usage_error "Unknown status '$state' (online, away, dnd, offline or clear)" ;;
  esac
  if [[ -n "$OPT_EMOJI" && -z "$OPT_MESSAGE" ]]; then usage_error "--emoji needs --message"; fi
  if [[ -n "$OPT_FOR" ]]; then
    if [[ "$state" != dnd && -z "$OPT_MESSAGE" ]]; then usage_error "--for needs dnd or --message"; fi
    end=$(parse_duration --for "$OPT_FOR") || exit 2
    end=$(($(date +%s) + end))
  fi
  connect

  if [[ "$state" == clear ]]; then
    api DELETE "/users/me/status/custom"
    require_ok "Cannot clear the custom status"
    echo "Custom status cleared."
    return 0
  fi
  if [[ -z "$state$OPT_MESSAGE" ]]; then
    emoji=$(jq -r "$JQ_LIB"' .props.customStatus // "" | if . == "" then empty else fromjson end
      | select((.text // "") != "" or (.emoji // "") != "") | ":\(.emoji): \(.text)" | clean' "$BODY")
    fetch "/users/me/status" "your status"
    echo "$(jq -r '.status' "$BODY")${emoji:+  $emoji}"
    return 0
  fi
  if [[ -n "$state" ]]; then
    jq -n --arg id "$ME_ID" --arg s "$state" --argjson end "$end" \
      '{user_id: $id, status: $s} + (if $s == "dnd" and $end > 0 then {dnd_end_time: $end} else {} end)' > "$TMP_DIR/status"
    api PUT "/users/me/status" "$TMP_DIR/status"
    require_ok "Cannot set the status"
    echo "Status set to $state."
  fi
  if [[ -n "$OPT_MESSAGE" ]]; then
    emoji="${OPT_EMOJI:-speech_balloon}"
    emoji="${emoji#:}"
    jq -n --arg t "$OPT_MESSAGE" --arg e "${emoji%:}" --argjson end "$end" '{text: $t, emoji: $e}
      + (if $end > 0 then {duration: "date_and_time", expires_at: ($end | todate)} else {} end)' > "$TMP_DIR/status"
    api PUT "/users/me/status/custom" "$TMP_DIR/status"
    require_ok "Cannot set the custom status"
    echo "Custom status set."
  fi
}

# Runs for days, possibly as a service: network failures are retried forever,
# only a dead session stops it.
cmd_keep_online() {
  local state last=""
  parse_args 0 "" "$@"
  load_session
  info "Keeping you online on $MM_SERVER. Press Ctrl-C to stop."
  while true; do
    state=""
    api GET "/users/me/status"
    if api_ok; then
      ME_ID=$(jq -r '.user_id // empty' "$BODY" 2>/dev/null) || ME_ID=""
      state=$(jq -r '.status // empty' "$BODY" 2>/dev/null) || state=""
    fi
    case "$state" in
      ""|dnd|ooo) : ;;
      *)
        jq -n --arg id "$ME_ID" '{user_id: $id, status: "online"}' > "$TMP_DIR/status"
        api PUT "/users/me/status" "$TMP_DIR/status"
        if api_ok; then state="online"; else state=""; fi
        ;;
    esac
    if [[ "$HTTP_CODE" == 401 ]]; then require_ok "Cannot set the status"; fi
    # One line per change, not one per minute.
    state="${state:-unreachable server (HTTP $HTTP_CODE), retrying}"
    if [[ "$state" != "$last" ]]; then info "$(date '+%Y-%m-%d %H:%M:%S') $state"; fi
    last="$state"
    # In the background, so a signal is handled at once.
    sleep 60 &
    wait $!
  done
}

# set_mute COMMAND MARK_UNREAD "$@"
set_mute() {
  local name="$1" value="$2"
  shift 2
  parse_args 1 "--team" "$@"
  [[ ${#ARGS[@]} -eq 1 ]] || usage_error "$name needs a channel"
  connect
  load_teams
  apply_team_option
  load_channels
  resolve_channel "${ARGS[0]}"
  jq -n --arg u "$ME_ID" --arg c "$CHANNEL_ID" --arg v "$value" \
    '{user_id: $u, channel_id: $c, mark_unread: $v}' > "$TMP_DIR/props"
  api PUT "/channels/$CHANNEL_ID/members/$ME_ID/notify_props" "$TMP_DIR/props"
  require_ok "Cannot $name $CHANNEL_LABEL"
  echo "Done: $name $CHANNEL_LABEL"
}

# --- Joining and sessions ---------------------------------------------------

cmd_join() {
  local id team page size name label pattern joined=0 failed=0 total asks=false missing=0
  parse_args -1 "--team --dry-run --yes" "$@"
  [[ ${#ARGS[@]} -ge 1 ]] || usage_error "join needs the name of a channel"
  for pattern in "${ARGS[@]}"; do case "$pattern" in *[*?[]*) asks=true ;; esac; done
  if [[ "$asks" == true ]]; then require_consent_possible; fi
  connect
  load_teams
  apply_team_option
  load_channels
  : > "$TMP_DIR/public"
  while IFS=$'\t' read -r -u 3 id team; do
    page=0
    while true; do
      fetch "/teams/$id/channels?page=$page&per_page=200" "the public channels of $team"
      size=$(jq 'length' "$BODY")
      jq -r "$JQ_LIB"' ($mine[0] | map(.id)) as $in | .[] | select(.id | IN($in[]) | not)
        | [.id, .name, $team + "/" + .name, (.display_name | clean)] | @tsv' \
        --arg team "$team" --slurpfile mine "$CHANNELS" "$BODY" >> "$TMP_DIR/public"
      if [[ "$size" -lt 200 ]]; then break; fi
      page=$((page + 1))
    done
  done 3< <(selected_teams)
  : > "$TMP_DIR/matches"
  for pattern in "${ARGS[@]}"; do
    pattern="${pattern#\~}"
    : > "$TMP_DIR/matched"
    while IFS=$'\t' read -r -u 3 id name label _; do
      # shellcheck disable=SC2053 # a pattern on purpose
      if [[ "$name" == $pattern || "$label" == $pattern ]]; then printf '%s\t%s\n' "$id" "$label" >> "$TMP_DIR/matched"; fi
    done 3< "$TMP_DIR/public"
    total=$(count_lines "$TMP_DIR/matched")
    if [[ "$total" -eq 0 ]]; then
      warn "No public channel to join matches '$pattern'"
      missing=$((missing + 1))
    fi
    # The same plain name may exist in two teams.
    case "$pattern" in *[*?[]*) : ;; *)
      if [[ "$total" -gt 1 ]]; then
        die "Several channels match '$pattern', use one of: $(cut -f2 "$TMP_DIR/matched" | paste -sd ' ' -)"
      fi ;;
    esac
    cat "$TMP_DIR/matched" >> "$TMP_DIR/matches"
  done
  sort -u "$TMP_DIR/matches" > "$TMP_DIR/targets"
  total=$(count_lines "$TMP_DIR/targets")
  [[ "$total" -gt 0 ]] || die "Nothing to join"
  if [[ "$asks" == true || "$OPT_DRY_RUN" == true ]]; then cut -f2 "$TMP_DIR/targets"; fi
  if [[ "$OPT_DRY_RUN" == true ]]; then
    info "Dry run: $total channel(s) to join, nothing changed."
    [[ "$missing" -eq 0 ]] || die "$missing name(s) match no channel to join"
    return 0
  fi
  if [[ "$asks" == true ]]; then confirm y "Join these $total channel(s)? [y/N] " || return 0; fi
  jq -n --arg u "$ME_ID" '{user_id: $u}' > "$TMP_DIR/member"
  while IFS=$'\t' read -r -u 3 id label; do
    api POST "/channels/$id/members" "$TMP_DIR/member"
    if [[ "$HTTP_CODE" == 401 ]]; then require_ok "Cannot join $label"; fi
    if api_done; then
      joined=$((joined + 1))
    else
      warn "$label: HTTP $HTTP_CODE, $(error_message)"
      failed=$((failed + 1))
    fi
  done 3< "$TMP_DIR/targets"
  echo "Joined $joined channel(s)."
  [[ "$((failed + missing))" -eq 0 ]] || die "$((failed + missing)) name(s) or channel(s) could not be joined"
}

cmd_sessions() {
  local total id
  parse_args 0 "--json --revoke --inactive --dry-run --yes" "$@"
  if [[ -n "$OPT_REVOKE" ]]; then
    [[ "$OPT_REVOKE" =~ ^[a-z0-9]{26}$ && -z "$OPT_INACTIVE" ]] || usage_error "--revoke needs the ID of a session"
    require_consent_possible
  elif [[ -n "$OPT_INACTIVE" ]]; then
    is_days "$OPT_INACTIVE" || usage_error "--inactive needs a number of days"
    require_consent_possible
  fi
  connect
  fetch "/users/me/sessions" "your sessions"
  jq --arg days "$OPT_INACTIVE" --arg only "$OPT_REVOKE" 'map({id, last_activity_at, create_at, expires_at,
      type: (if .props.type == "UserAccessToken" then "access token"
        elif (.device_id // "") != "" or .props.isMobile == "true" then "mobile" else "web" end),
      device: ([.props.browser, .props.os, .props.platform] | map(select(. != null and . != "")) | unique | join(", "))})
    | map(select($only == "" or .id == $only))
    | map(select($days == "" or (.type != "access token" and (.last_activity_at | type) == "number"
        and .last_activity_at < (now - ($days | if . == "" then 0 else tonumber end) * 86400) * 1000)))
    | sort_by(-.last_activity_at)' "$BODY" > "$TMP_DIR/report"
  total=$(jq 'length' "$TMP_DIR/report")
  if [[ -n "$OPT_REVOKE" && "$total" -ne 1 ]]; then die "You have no session with the ID $OPT_REVOKE. See '$PROG sessions'."; fi
  if [[ "$OPT_JSON" == true && -z "$OPT_INACTIVE$OPT_REVOKE" ]]; then cat "$TMP_DIR/report"; return 0; fi
  jq -r "$JQ_LIB"' .[] | [.id, (.last_activity_at | local_day), .type,
    (.device | clean | if . == "" then "-" else . end)] | @tsv' "$TMP_DIR/report" | table
  if [[ -z "$OPT_INACTIVE$OPT_REVOKE" ]]; then return 0; fi
  if [[ "$total" -eq 0 ]]; then echo "No session unused for $OPT_INACTIVE days."; return 0; fi
  if [[ "$OPT_DRY_RUN" == true ]]; then info "Dry run: $total session(s) to revoke, nothing changed."; return 0; fi
  confirm y "Log out $total session(s)? [y/N] " || return 0
  jq -r '.[].id' "$TMP_DIR/report" > "$TMP_DIR/targets"
  while IFS= read -r -u 3 id; do
    jq -n --arg id "$id" '{session_id: $id}' > "$TMP_DIR/session"
    api POST "/users/me/sessions/revoke" "$TMP_DIR/session"
    require_ok "Cannot revoke session $id"
  done 3< "$TMP_DIR/targets"
  echo "Revoked $(count_lines "$TMP_DIR/targets") session(s)."
}

# --- Leaving ----------------------------------------------------------------

cmd_leave_channels() {
  local id label total failed=0
  parse_args 0 "--inactive --include-private --team --dry-run --yes" "$@"
  is_days "$OPT_INACTIVE" || usage_error "--inactive needs a number of days"
  require_consent_possible
  connect
  load_teams
  apply_team_option
  load_channels
  # town-square is the default channel of a team: nobody can leave it.
  jq -r --argjson days "$OPT_INACTIVE" --argjson private "$OPT_INCLUDE_PRIVATE" "$JQ_LIB"'
    ((now - $days * 86400) * 1000) as $cutoff
    | .[] | select(.type == "O" or (.type == "P" and $private)) | select(.name != "town-square")
    | select((.last_post_at | type) == "number" and (.create_at | type) == "number")
    | ([.last_post_at, .create_at] | max) as $last | select($last < $cutoff)
    | [.id, .label, ($last | day)] | @tsv' "$CHANNELS" > "$TMP_DIR/targets"
  total=$(count_lines "$TMP_DIR/targets")
  if [[ "$total" -eq 0 ]]; then
    echo "No channel inactive for $OPT_INACTIVE days."
    return 0
  fi
  cut -f2- "$TMP_DIR/targets" | table
  if [[ "$OPT_DRY_RUN" == true ]]; then
    info "Dry run: $total channel(s) to leave, nothing changed."
    return 0
  fi
  confirm y "Leave these $total channel(s)? [y/N] " || return 0
  while IFS=$'\t' read -r -u 3 id label _; do
    api DELETE "/channels/$id/members/$ME_ID"
    if [[ "$HTTP_CODE" == 401 ]]; then require_ok "Cannot leave $label"; fi
    if ! api_done; then
      warn "$label: HTTP $HTTP_CODE, $(error_message)"
      failed=$((failed + 1))
    fi
  done 3< "$TMP_DIR/targets"
  echo "Left $((total - failed)) channel(s)."
  [[ "$failed" -eq 0 ]] || die "$failed channel(s) could not be left"
}

# Some teams (archived ones, for instance) only show up in the unread counters.
add_hidden_teams() {
  local id
  api GET "/users/me/teams/unread"
  if ! api_ok; then warn "Cannot look for archived teams (HTTP $HTTP_CODE): some may be missing."; return 0; fi
  for id in $(jq -r --slurpfile t "$TEAMS" '[.[].team_id] - [$t[0][].id] | unique[]' "$BODY"); do
    api GET "/teams/$id"
    if api_ok; then
      jq --slurpfile t "$TEAMS" '$t[0] + [.]' "$BODY" > "$TMP_DIR/teams.new"
      mv "$TMP_DIR/teams.new" "$TEAMS"
    else
      warn "Cannot load the team $id (HTTP $HTTP_CODE), it is left out."
    fi
  done
}

cmd_leave_team() {
  local choice="" total
  parse_args 1 "--dry-run --yes" "$@"
  if [[ ${#ARGS[@]} -eq 0 && "$OPT_YES" == true ]]; then usage_error "--yes needs a team name"; fi
  require_consent_possible
  connect
  load_teams
  add_hidden_teams
  if [[ ${#ARGS[@]} -eq 1 ]]; then
    resolve_team "${ARGS[0]}"
  else
    total=$(jq 'length' "$TEAMS")
    if [[ "$total" -eq 0 ]]; then echo "You are in no team."; return 0; fi
    jq -r "$JQ_LIB"' to_entries[] | "\(.key + 1)) \(.value.display_name | clean) (\(.value.name))"' "$TEAMS"
    read -r -p "Team to leave (1-$total, empty to cancel): " choice || true
    if [[ -z "$choice" ]]; then info "Not confirmed, nothing changed."; return 0; fi
    [[ "$choice" =~ ^[1-9][0-9]{0,3}$ && "$choice" -le "$total" ]] || die "Invalid choice: $choice"
    resolve_team "$(jq -r --argjson i "$choice" '.[$i - 1].id' "$TEAMS")"
  fi
  if [[ "$OPT_DRY_RUN" == true ]]; then info "Dry run: would leave the team $TEAM_NAME, nothing changed."; return 0; fi
  confirm y "Leave the team $TEAM_NAME and all its channels? [y/N] " || return 0
  api DELETE "/teams/$TEAM_ID/members/$ME_ID"
  require_ok "Cannot leave $TEAM_NAME"
  echo "Left the team $TEAM_NAME."
}

# --- Deleting ---------------------------------------------------------------

BLANK_TEXT="(message deleted)"

# Empty a message without touching its replies. Older servers ignore the removal
# of attachments, so the answer is checked: 1 when anything is left.
blank_post() {
  jq -n --arg m "$BLANK_TEXT" '{message: $m, file_ids: []}' > "$TMP_DIR/blank"
  api PUT "/posts/$1/patch" "$TMP_DIR/blank"
  if [[ "$HTTP_CODE" == 401 ]]; then progress_end; require_ok "Cannot edit"; fi
  api_ok && jq -e --arg m "$BLANK_TEXT" '.message == $m and ((.file_ids // []) | length) == 0' "$BODY" >/dev/null
}

# The checks below run right before a deletion. CHECK_ERROR says why one failed.
CHECK_ERROR=""

post_error() {
  if [[ "$HTTP_CODE" == 404 ]]; then echo "not found: deleted in the meantime, or out of your reach"; else error_message; fi
}

# read_post ID: the post as it is now, in $TMP_DIR/current. 1 when it cannot be read.
read_post() {
  api GET "/posts/$1"
  if ! api_ok; then CHECK_ERROR=$(post_error); return 1; fi
  if ! jq -e --arg id "$1" '.id == $id and (.message | type) == "string" and (.delete_at // 0) == 0' "$BODY" >/dev/null 2>&1; then
    CHECK_ERROR="unexpected answer to the check of the message"
    return 1
  fi
  cp "$BODY" "$TMP_DIR/current"
}

# read_thread ROOT_ID: every message of the thread, one per line, in $TMP_DIR/thread.
# 1 when anything suggests that some are missing. Recent servers return threads by
# pages of 200, in order only when a direction is given; older ones in one piece.
read_thread() {
  local query="?direction=down" count=0 before
  : > "$TMP_DIR/thread.raw"
  CHECK_ERROR="the thread could not be read in full"
  while true; do
    api GET "/posts/$1/thread$query"
    if ! api_ok; then CHECK_ERROR=$(post_error); return 1; fi
    jq -c --arg root "$1" "$JQ_LIB"'
      if is_post_list and .posts[$root].id == $root and (.order | unique) == (.posts | keys)
        and (.first_inaccessible_post_time // 0) == 0
        and all(.posts[]; (.create_at | type) == "number" and (.id == $root or .root_id == $root))
      then .posts[] else error("incomplete") end' "$BODY" >> "$TMP_DIR/thread.raw" 2>/dev/null || return 1
    before="$count"
    count=$(jq -s 'unique_by(.id) | length' "$TMP_DIR/thread.raw") || return 1
    if ! jq -e '.has_next == true' "$BODY" >/dev/null; then break; fi
    if [[ "$count" -le "$before" ]]; then return 1; fi
    query=$(jq -r --arg root "$1" '[.posts[] | select(.id != $root)] | max_by([.create_at, .id])
      | "?direction=down&fromPost=\(.id)&fromCreateAt=\(.create_at)"' "$BODY") || return 1
  done
  # Every page repeats the root: the last one tells how it is now.
  jq -cs 'group_by(.id)[] | last | select((.delete_at // 0) == 0)' "$TMP_DIR/thread.raw" > "$TMP_DIR/thread" || return 1
  # The server also counts the replies.
  jq -es --arg root "$1" '(map(select(.id == $root) | .reply_count // 0) | max) as $count
    | (map(select(.id != $root)) | length) >= $count' "$TMP_DIR/thread" >/dev/null || return 1
  jq -c --arg root "$1" 'select(.id == $root)' "$TMP_DIR/thread" > "$TMP_DIR/current" || return 1
  if [[ ! -s "$TMP_DIR/current" ]]; then return 1; fi
  CHECK_ERROR=""
}

# same_as_backup FINGERPRINT: $TMP_DIR/current was not edited since it was saved.
same_as_backup() {
  printf '%s' "$1" > "$TMP_DIR/saved"
  jq -e --rawfile saved "$TMP_DIR/saved" "$JQ_LIB fingerprint == \$saved" "$TMP_DIR/current" >/dev/null
}

# find_unknown_replies ROOT_ID: the replies of $TMP_DIR/thread that are not backed up
# as they are now, in $TMP_DIR/unknown (ID and fingerprint).
find_unknown_replies() {
  : > "$TMP_DIR/unknown"
  jq -r --arg root "$1" "$JQ_LIB"' select(.id != $root) | [.id, fingerprint] | @tsv' "$TMP_DIR/thread" > "$TMP_DIR/replies" || return 1
  if [[ ! -s "$TMP_DIR/replies" ]]; then return 0; fi
  awk -F '\t' 'FILENAME == ARGV[1] { saved[$1] = $2; next } saved[$1] != $2' \
    "$TMP_DIR/saved_ids" "$TMP_DIR/replies" > "$TMP_DIR/unknown"
}

# save_replies BACKUP_DIR: save the replies of $TMP_DIR/unknown, with their files.
save_replies() {
  local file_id size name
  CHECK_ERROR="the replies could not be saved"
  jq -c --rawfile ids "$TMP_DIR/unknown" '($ids | split("\n") | map(split("\t")[0])) as $ids | select(.id | IN($ids[]))' \
    "$TMP_DIR/thread" > "$TMP_DIR/unsaved_replies" || return 1
  if [[ "$OPT_SKIP_FILES" != true ]]; then
    list_files "$TMP_DIR/unsaved_replies" > "$TMP_DIR/reply_files" || return 1
    mkdir -p "$1/files" || return 1
    while IFS=$'\t' read -r -u 4 file_id _ _ size name; do
      if ! save_file "$file_id" "$1/files/$name" "$size"; then
        CHECK_ERROR="cannot save $name from a reply: $FILE_ERROR"
        return 1
      fi
    done 4< "$TMP_DIR/reply_files"
  fi
  cat "$TMP_DIR/unsaved_replies" >> "$1/thread-replies.jsonl" || return 1
  cat "$TMP_DIR/unknown" >> "$TMP_DIR/saved_ids" || return 1
  CHECK_ERROR=""
}

# check_target ID IS_ROOT FINGERPRINT BACKUP_DIR: 0 when the message, and all that
# disappears with it, are backed up as they are now. 1 when it has a reply to keep,
# 2 when it was edited since the backup, 3 when this could not be established.
check_target() {
  if [[ "$2" != true ]]; then
    read_post "$1" || return 3
    same_as_backup "$3" || return 2
    return 0
  fi
  for _ in 1 2 3 4 5; do
    read_thread "$1" || return 3
    same_as_backup "$3" || return 2
    find_unknown_replies "$1" || return 3
    if [[ ! -s "$TMP_DIR/unknown" ]]; then return 0; fi
    if [[ "$OPT_INCLUDE_THREADS" != true ]]; then return 1; fi
    # Saving takes time: look at the thread once more afterwards.
    save_replies "$4" || return 3
  done
  CHECK_ERROR="the thread keeps changing"
  return 3
}

cmd_delete_messages() {
  local cutoff=null out mine failed_log channel_id label
  local index=0 channel_count scan_errors=0 hidden=false
  local total kept targets post_id is_root processed=0 deleted=0 skipped=0 errors=0
  local file_id root_id size name unsaved=0 attempt gone blanks blanked=0 question="" edited=0 fingerprint code incomplete=""
  parse_args 0 "--channel --before --include-threads --blank-threads --skip-files --team --dry-run --yes" "$@"
  if [[ "$OPT_INCLUDE_THREADS" == true && "$OPT_BLANK_THREADS" == true ]]; then
    usage_error "Choose either --include-threads or --blank-threads"
  fi
  if [[ -n "$OPT_BEFORE" ]]; then
    # The round trip refuses dates such as 2026-02-31.
    cutoff=$(jq -n --arg d "$OPT_BEFORE" '($d + "T00:00:00Z" | fromdateiso8601) as $t
      | if ($t | strftime("%Y-%m-%d")) == $d then $t * 1000 else error("invalid") end' 2>/dev/null) \
      || usage_error "Invalid date '$OPT_BEFORE' (expected YYYY-MM-DD)"
  fi
  require_consent_possible
  connect
  load_teams
  apply_team_option
  load_channels "?include_deleted=true"
  if [[ -n "$OPT_CHANNEL" ]]; then
    resolve_channel "$OPT_CHANNEL"
    printf '%s\t%s\n' "$CHANNEL_ID" "$CHANNEL_LABEL" > "$TMP_DIR/scan"
  else
    jq -r "$JQ_LIB"' .[] | [.id, (.label | clean)] | @tsv' "$CHANNELS" > "$TMP_DIR/scan"
  fi
  channel_count=$(count_lines "$TMP_DIR/scan")

  out=$(mktemp -d "$PWD/mattermost-backup-$(date +%Y%m%d-%H%M%S)-XXXXXX")
  mine="$out/my-posts.jsonl"
  failed_log="$out/failed.tsv"
  : > "$mine"
  : > "$TMP_DIR/protected"

  # Scan from newest to oldest: when a message is found, all its replies have
  # already been seen, even if the scan of the channel fails later on.
  while IFS=$'\t' read -r -u 3 channel_id label; do
    index=$((index + 1))
    progress "Scanning $index/$channel_count: $label"
    open_channel "$channel_id"
    while next_page; do
      jq -c --arg me "$ME_ID" --arg channel "$label" --argjson cutoff "$cutoff" '
        select(.user_id == $me and (.delete_at // 0) == 0)
        | select((.type // "") | startswith("system_") | not)
        | select($cutoff == null or .create_at < $cutoff)
        | . + {channel_label: $channel}' "$TMP_DIR/page" >> "$mine"
      # Threads holding a reply we must keep: deleting the root would delete it.
      jq -r --arg me "$ME_ID" --argjson cutoff "$cutoff" '
        .posts[] | select((.root_id // "") != "" and (.delete_at // 0) == 0)
        | select(.user_id != $me or ($cutoff != null and .create_at >= $cutoff))
        | .root_id' "$BODY" >> "$TMP_DIR/protected"
      if [[ "$PAGE_OLDEST" -lt "$ME_CREATED" ]]; then break; fi
    done
    if [[ "$PAGE_HIDDEN" -gt 0 ]]; then hidden=true; fi
    if [[ -n "$PAGE_ERROR" ]]; then
      progress_end
      if [[ "$HTTP_CODE" == 401 ]]; then require_ok "Cannot scan $label"; fi
      warn "Cannot fully scan $label: $PAGE_ERROR"
      scan_errors=$((scan_errors + 1))
    fi
  done 3< "$TMP_DIR/scan"
  progress_end

  # One line per message: ID, starts a thread, has other replies, is blank, fingerprint
  jq -rs --rawfile protected "$TMP_DIR/protected" "$JQ_LIB"'
    ($protected | split("\n") | map({(.): true}) | add // {}) as $keep
    | unique_by(.id) | sort_by(-.create_at)[]
    | [.id, ((.root_id // "") == ""), ($keep[.id] // false),
       (.message == $blank and ((.file_ids // []) | length) == 0), fingerprint] | @tsv' --arg blank "$BLANK_TEXT" "$mine" > "$TMP_DIR/plan"
  total=$(count_lines "$TMP_DIR/plan")
  kept=$(awk -F '\t' '$3 == "true"' "$TMP_DIR/plan" | wc -l | tr -d ' ')
  if [[ "$OPT_INCLUDE_THREADS" == true ]]; then
    cp "$TMP_DIR/plan" "$TMP_DIR/targets"
  else
    awk -F '\t' '$3 != "true"' "$TMP_DIR/plan" > "$TMP_DIR/targets"
  fi
  targets=$(count_lines "$TMP_DIR/targets")
  cut -f1,5 "$TMP_DIR/targets" > "$TMP_DIR/saved_ids"
  : > "$TMP_DIR/blanks"
  if [[ "$OPT_BLANK_THREADS" == true ]]; then
    awk -F '\t' '$3 == "true" && $4 != "true"' "$TMP_DIR/plan" > "$TMP_DIR/blanks"
  fi
  blanks=$(count_lines "$TMP_DIR/blanks")

  echo "Your messages found:         $total"
  echo "  starting a shared thread:  $kept"
  echo "To delete:                   $targets"
  if [[ "$OPT_BLANK_THREADS" == true ]]; then echo "To blank:                    $blanks"; fi
  echo "Backup:                      $out"
  if [[ "$kept" -gt 0 && "$OPT_INCLUDE_THREADS" == true ]]; then
    warn "other replies in those $kept thread(s), including other people's, will be deleted too. They are saved first, in thread-replies.jsonl."
  elif [[ "$kept" -gt 0 && "$OPT_BLANK_THREADS" != true ]]; then
    echo "Those $kept message(s) are kept. --blank-threads empties them, --include-threads deletes them with their replies."
  fi
  if [[ "$scan_errors" -gt 0 ]]; then
    incomplete="$scan_errors channel(s) could not be fully scanned: some of your messages may be missing."
  fi
  if [[ "$hidden" == true ]]; then
    warn "The server hides part of its older history: those messages cannot be deleted here."
    incomplete="${incomplete:-The scan is incomplete: the server hides part of its older history.}"
  fi
  if [[ "$OPT_DRY_RUN" == true ]]; then
    echo "Dry run: nothing was deleted."
    [[ -z "$incomplete" ]] || die "$incomplete"
    return 0
  fi
  if [[ "$((targets + blanks))" -eq 0 ]]; then
    [[ -z "$incomplete" ]] || die "Found nothing to delete, but $incomplete"
    echo "Nothing to delete."
    return 0
  fi
  if [[ -n "$incomplete" ]]; then warn "$incomplete"; fi
  if [[ "$blanks" -gt 0 ]]; then question=" and blank $blanks"; fi
  confirm DELETE "Type DELETE to delete $targets message(s)$question, with their attachments, for everyone: " || return 0

  # A message stays when its attachment cannot be saved, and so does the message
  # that starts its thread: deleting it would delete both.
  : > "$TMP_DIR/unsaved"
  if [[ "$OPT_SKIP_FILES" != true ]]; then
    cat "$TMP_DIR/targets" "$TMP_DIR/blanks" > "$TMP_DIR/touched"
    jq -c --rawfile targets "$TMP_DIR/touched" '
      ($targets | split("\n") | map(split("\t")[0] // "" | {(.): true}) | add // {}) as $t
      | select($t[.id])' "$mine" > "$TMP_DIR/posts"
    list_files "$TMP_DIR/posts" | sort -u > "$TMP_DIR/files"
    if [[ -s "$TMP_DIR/files" ]]; then mkdir -p "$out/files"; fi
    while IFS=$'\t' read -r -u 3 file_id post_id root_id size name; do
      progress "Saving the attachments: $name"
      # Two files with one name: the second must not replace the first.
      FILE_ERROR="another file has this name"
      if [[ -e "$out/files/$name" ]] || ! save_file "$file_id" "$out/files/$name" "$size"; then
        progress_end
        warn "Cannot save $name ($FILE_ERROR), its message is kept"
        printf '%s\n%s\n' "$post_id" "$root_id" >> "$TMP_DIR/unsaved"
      fi
    done 3< "$TMP_DIR/files"
    progress_end
  fi

  # record_failure REASON
  record_failure() {
    if [[ "$HTTP_CODE" == 401 ]]; then progress_end; require_ok "Cannot go on"; fi
    errors=$((errors + 1))
    printf '%s\t%s\t%s\n' "$post_id" "$HTTP_CODE" "$1" >> "$failed_log"
  }

  : > "$TMP_DIR/edited"
  while IFS=$'\t' read -r -u 3 post_id is_root _ _ fingerprint; do
    processed=$((processed + 1))
    progress "Deleting $processed/$targets, $errors error(s)"
    if grep -qxF -- "$post_id" "$TMP_DIR/unsaved"; then
      unsaved=$((unsaved + 1))
      continue
    fi
    # Much may have happened since the scan, or while the server refused the
    # deletion. Nothing is deleted on a doubt.
    attempt=0
    while true; do
      code=0
      check_target "$post_id" "$is_root" "$fingerprint" "$out" || code=$?
      if [[ "$code" -ne 0 ]]; then break; fi
      RETRIES=0
      api DELETE "/posts/$post_id"
      RETRIES=4
      attempt=$((attempt + 1))
      if api_ok || ! api_wait "$attempt"; then break; fi
    done
    case "$code" in
      0)
        if api_done; then
          deleted=$((deleted + 1))
          if [[ "$is_root" == true ]]; then
            # The replies kept because of an edit went with the thread, saved again.
            gone=$(jq -r '.id' "$TMP_DIR/thread" | grep -cxFf "$TMP_DIR/edited") || true
            deleted=$((deleted + gone)) edited=$((edited - gone))
          fi
        else
          record_failure "$(post_error)"
        fi
        ;;
      1)
        if [[ "$OPT_BLANK_THREADS" == true ]]; then
          printf '%s\ttrue\ttrue\tfalse\t%s\n' "$post_id" "$fingerprint" >> "$TMP_DIR/blanks"
        else
          skipped=$((skipped + 1))
        fi
        ;;
      2)
        edited=$((edited + 1))
        echo "$post_id" >> "$TMP_DIR/edited"
        ;;
      *) record_failure "$CHECK_ERROR" ;;
    esac
  done 3< "$TMP_DIR/targets"
  progress_end

  processed=0
  blanks=$(count_lines "$TMP_DIR/blanks")
  while IFS=$'\t' read -r -u 3 post_id _ _ _ fingerprint; do
    processed=$((processed + 1))
    progress "Blanking $processed/$blanks, $errors error(s)"
    if grep -qxF -- "$post_id" "$TMP_DIR/unsaved"; then
      unsaved=$((unsaved + 1))
    elif ! read_post "$post_id"; then
      record_failure "$CHECK_ERROR"
    elif ! same_as_backup "$fingerprint"; then
      edited=$((edited + 1))
    elif blank_post "$post_id"; then
      blanked=$((blanked + 1))
    elif api_ok; then
      record_failure "blank: the server left some of its content"
    else
      record_failure "blank: $(post_error)"
    fi
  done 3< "$TMP_DIR/blanks"
  progress_end

  echo "Deleted $deleted message(s)."
  if [[ "$OPT_BLANK_THREADS" == true ]]; then echo "Blanked $blanked message(s)."; fi
  if [[ "$blanked" -gt 0 ]]; then
    info "The old version of a blanked message stays in its edit history, which only your account can open."
  fi
  if [[ "$deleted" -gt 0 ]]; then
    info "They are hidden from everyone, not erased from the server: only an administrator can do that."
  fi
  if [[ "$skipped" -gt 0 ]]; then echo "Kept $skipped message(s) with replies that came, or changed, since the scan."; fi
  if [[ "$edited" -gt 0 ]]; then echo "Kept $edited message(s) edited since the backup. Run the command again."; fi
  if [[ "$unsaved" -gt 0 ]]; then
    echo "Kept $unsaved message(s) whose attachments could not be saved. --skip-files deletes them anyway."
  fi
  [[ "$errors" -eq 0 ]] || die "$errors message(s) could not be processed, see $failed_log"
  [[ "$unsaved" -eq 0 ]] || die "$unsaved message(s) could not be backed up"
  [[ -z "$incomplete" ]] || die "$incomplete"
}

# --- Administration ---------------------------------------------------------

cmd_user_edit() {
  local user path password=""
  parse_args 1 "--username --email --nickname --first-name --last-name --position" "$@"
  [[ ${#ARGS[@]} -eq 1 ]] || usage_error "user-edit needs a user"
  [[ ${#PATCH[@]} -gt 0 ]] || usage_error "user-edit needs something to change"
  connect
  user="${ARGS[0]#@}"
  if [[ "$user" == me ]]; then
    path="/users/me"
  elif [[ "$user" =~ ^[a-z0-9]{26}$ ]]; then
    path="/users/$user"
  else
    path="/users/username/$(jq -rn --arg u "$user" '$u | @uri')"
  fi
  fetch "$path" "user ${ARGS[0]}"
  cp "$BODY" "$TMP_DIR/before"
  path="/users/$(jq -r '.id' "$BODY")/patch"
  jq -n "${PATCH[@]}" '$ARGS.named' > "$TMP_DIR/patch"
  api PUT "$path" "$TMP_DIR/patch"
  # The server wants your password before it changes your own email.
  if [[ "$HTTP_CODE" == 400 && -t 0 && "$(jq -r '.id' "$TMP_DIR/before")" == "$ME_ID" ]] \
    && jq -e '.email' "$TMP_DIR/patch" >/dev/null; then
    IFS= read -r -s -p "Password: " password || true
    echo >&2
    printf '%s' "$password" | jq -Rs --slurpfile p "$TMP_DIR/patch" '$p[0] + {password: .}' > "$TMP_DIR/patch.new"
    api PUT "$path" "$TMP_DIR/patch.new"
  fi
  require_ok "Cannot update ${ARGS[0]}"
  jq -r --slurpfile old "$TMP_DIR/before" --slurpfile patch "$TMP_DIR/patch" "$JQ_LIB"'
    . as $new | $patch[0] | keys[]
    | "\(.): \($old[0][.] // "" | clean) -> \($new[.] // "" | clean)"' "$BODY"
}

SERVER_DIR="" DATA_DIR="" FILE_DRIVER="" OUTPUT_DIR=""

url_decode() { local v="${1//\\/\\\\}"; printf '%b' "${v//%/\\x}"; }

# Find the database and the files. The connection is passed to pg_dump and psql
# through PG* variables, so the password never shows up in `ps`.
locate_server() {
  local config source="" rest credentials="" address
  SERVER_DIR="${OPT_SERVER_DIR:-/opt/mattermost}"
  SERVER_DIR="${SERVER_DIR%/}"
  config="$SERVER_DIR/config/config.json"
  if [[ -f "$config" ]]; then
    [[ -r "$config" ]] || die "Cannot read $config. Run as the mattermost user or root."
    DATA_DIR=$(jq -r '.FileSettings.Directory // empty' "$config")
    FILE_DRIVER=$(jq -r '.FileSettings.DriverName // empty' "$config")
    source=$(jq -r '.SqlSettings.DataSource // empty' "$config")
    if [[ -n "$DATA_DIR" && "$DATA_DIR" != /* ]]; then DATA_DIR="$SERVER_DIR/${DATA_DIR#./}"; fi
  fi
  DATA_DIR="${MM_FILESETTINGS_DIRECTORY:-$DATA_DIR}"
  FILE_DRIVER="${MM_FILESETTINGS_DRIVERNAME:-$FILE_DRIVER}"
  if [[ -n "$OPT_DATA_DIR" ]]; then
    DATA_DIR="$OPT_DATA_DIR"
    FILE_DRIVER=local
  fi

  if [[ -n "${PGDATABASE:-}" ]]; then return 0; fi
  source="${MM_SQLSETTINGS_DATASOURCE:-$source}"
  [[ -n "$source" ]] || die "No database found: set PGDATABASE, PGHOST, PGUSER and PGPASSWORD, or pass --server-dir."
  case "$source" in
    postgres://*|postgresql://*) : ;;
    *) die "Unsupported data source (expected postgres://...). Set PGDATABASE, PGHOST, PGUSER and PGPASSWORD instead." ;;
  esac
  rest="${source#*://}"
  if [[ "$rest" == *\?* ]]; then
    if [[ "${rest#*\?}" =~ (^|&)sslmode=([a-z-]+) ]]; then export PGSSLMODE="${BASH_REMATCH[2]}"; fi
    rest="${rest%%\?*}"
  fi
  if [[ "$rest" == *@* ]]; then credentials="${rest%@*}"; rest="${rest##*@}"; fi
  address="${rest%%/*}"
  PGDATABASE=$(url_decode "${rest#*/}")
  export PGDATABASE
  if [[ -n "$credentials" ]]; then
    PGUSER=$(url_decode "${credentials%%:*}")
    export PGUSER
    if [[ "$credentials" == *:* ]]; then
      PGPASSWORD=$(url_decode "${credentials#*:}")
      export PGPASSWORD
    fi
  fi
  if [[ "$address" =~ :([0-9]+)$ ]]; then
    export PGPORT="${BASH_REMATCH[1]}"
    address="${address%:*}"
  fi
  address="${address#[}"
  export PGHOST="${address%]}"
}

# Check DATA_DIR and OUTPUT_DIR, and make both absolute.
locate_output() {
  OUTPUT_DIR="${OPT_OUTPUT:-$PWD}"
  [[ -d "$OUTPUT_DIR" && -w "$OUTPUT_DIR" ]] || die "Not a writable directory: $OUTPUT_DIR"
  OUTPUT_DIR=$(cd "$OUTPUT_DIR" && pwd -P)
  if [[ -z "$DATA_DIR" ]]; then return 0; fi
  [[ -d "$DATA_DIR" && -r "$DATA_DIR" ]] || die "Cannot read the file directory: $DATA_DIR"
  DATA_DIR=$(cd "$DATA_DIR" && pwd -P)
  case "$OUTPUT_DIR/" in "$DATA_DIR"/*) die "The output cannot go inside the file directory, see --output" ;; esac
}

# archive OUTPUT DIR [tar options]: .tar.gz of DIR
archive() {
  local output="$1" dir="$2" code=0
  shift 2
  tar -czf "$output" "$@" -C "$(dirname "$dir")" "$(basename "$dir")" || code=$?
  # GNU tar exits with 1 when a file changed while it was read: expected on a live server.
  if [[ "$code" -eq 1 ]] && tar --version 2>/dev/null | grep GNU >/dev/null; then
    warn "Some files changed while $dir was being saved."
    return 0
  fi
  [[ "$code" -eq 0 ]] || die "Cannot save $dir"
}

cmd_server_backup() {
  local final partial base
  parse_args 0 "--server-dir --data-dir --output --full" "$@"
  command -v pg_dump >/dev/null 2>&1 || die "Missing dependency: pg_dump"
  locate_server
  if [[ "$FILE_DRIVER" == amazons3 ]]; then
    warn "The files are stored on S3: they are not part of this backup."
    DATA_DIR=""
  elif [[ -z "$DATA_DIR" ]]; then
    die "No file directory found, pass --data-dir"
  fi
  locate_output
  if [[ "$OPT_FULL" == true ]]; then
    [[ -d "$SERVER_DIR" && -r "$SERVER_DIR" ]] || die "Cannot read the Mattermost directory: $SERVER_DIR"
    SERVER_DIR=$(cd "$SERVER_DIR" && pwd -P)
    case "$OUTPUT_DIR/" in "$SERVER_DIR"/*) die "A full backup cannot go inside the Mattermost directory, see --output" ;; esac
  fi

  # An interrupted backup keeps its .partial name and is never taken for a good one.
  final="$OUTPUT_DIR/mattermost-server-$(date +%Y%m%d-%H%M%S)"
  partial="$final.partial"
  mkdir "$partial"
  info "Saving the database..."
  pg_dump --no-password --format=custom --file="$partial/database.dump" || die "pg_dump failed"
  if [[ -n "$DATA_DIR" ]]; then
    info "Saving the files..."
    archive "$partial/data.tar.gz" "$DATA_DIR"
  fi
  if [[ -f "$SERVER_DIR/config/config.json" ]]; then cp "$SERVER_DIR/config/config.json" "$partial/config.json"; fi
  if [[ "$OPT_FULL" == true ]]; then
    info "Saving the Mattermost directory..."
    base=$(basename "$SERVER_DIR")
    set -- --exclude "$base/logs"
    case "$DATA_DIR" in "$SERVER_DIR"/*) set -- "$@" --exclude "$base/${DATA_DIR#"$SERVER_DIR"/}" ;; esac
    archive "$partial/server.tar.gz" "$SERVER_DIR" "$@"
  fi
  mv "$partial" "$final"
  echo "Backup saved in $final"
}

sql() { psql --no-password -X -q -A -t -v ON_ERROR_STOP=1; }

# Paths from the database must stay inside the file directory.
safe_path() { case "/$1/" in //*|*/../*) return 1 ;; *) return 0 ;; esac; }

cmd_server_cleanup() {
  local cutoff expired posts files path list aside="" present=0 moved=0 failed=0
  parse_args 0 "--older-than --server-dir --data-dir --output --skip-files --dry-run --yes" "$@"
  is_days "$OPT_OLDER_THAN" || usage_error "--older-than needs a number of days"
  require_consent_possible
  command -v psql >/dev/null 2>&1 || die "Missing dependency: psql"
  locate_server
  if [[ "$OPT_SKIP_FILES" != true ]]; then
    [[ "$FILE_DRIVER" != amazons3 ]] || die "The files are stored on S3. Pass --skip-files to clean the database only."
    [[ -n "$DATA_DIR" ]] || die "No file directory found, pass --data-dir or --skip-files"
    locate_output
  fi

  cutoff=$(jq -n --argjson d "$OPT_OLDER_THAN" '(now - $d * 86400) * 1000 | floor')
  expired="deleteat > 0 AND deleteat < $cutoff"
  posts=$(echo "SELECT count(*) FROM posts WHERE $expired;" | sql) || die "Cannot query the database"
  # A copied post shares the files of the original: leave those still in use.
  cat > "$TMP_DIR/paths.sql" <<EOF
WITH paths AS (
  SELECT p.path, f.deleteat > 0 AND f.deleteat < $cutoff AS expired
  FROM fileinfo f, LATERAL (VALUES (f.path), (f.thumbnailpath), (f.previewpath)) AS p(path)
  WHERE p.path <> ''
)
SELECT path FROM paths GROUP BY path HAVING bool_and(expired);
EOF
  sql < "$TMP_DIR/paths.sql" > "$TMP_DIR/paths" || die "Cannot query the database"
  echo "Deleted posts to purge:  $posts"
  if [[ "$OPT_SKIP_FILES" != true ]]; then
    files=$(count_lines "$TMP_DIR/paths")
    while IFS= read -r path; do
      if safe_path "$path" && [[ -f "$DATA_DIR/$path" ]]; then present=$((present + 1)); fi
    done < "$TMP_DIR/paths"
    echo "Files to set aside:      $present (previews included)"
    if [[ "$files" -gt 0 && "$present" -eq 0 ]]; then
      die "None of the $files expected files are in $DATA_DIR: wrong directory? Pass --data-dir, or --skip-files if they are already gone."
    fi
  fi
  if [[ "$OPT_DRY_RUN" == true ]]; then echo "Dry run: nothing was changed."; return 0; fi
  confirm DELETE "Posts cannot be restored without a backup. Type DELETE to continue: " || return 0

  # Once the rows are gone, only this list tells which files to move: it goes to its
  # final place before anything is deleted, and stays there until all are moved.
  list="$TMP_DIR/paths"
  if [[ "$OPT_SKIP_FILES" != true ]]; then
    aside="$OUTPUT_DIR/mattermost-purged-$(date +%Y%m%d-%H%M%S)"
    mkdir "$aside" || die "Cannot create $aside, nothing was changed"
    list="$aside/not-moved.txt"
  fi

  # List and delete in one transaction, so the list matches what was deleted.
  { echo "BEGIN ISOLATION LEVEL REPEATABLE READ;"
    cat "$TMP_DIR/paths.sql"
    echo "DELETE FROM fileinfo WHERE $expired;"
    echo "DELETE FROM posts WHERE $expired;"
    echo "COMMIT;"
  } | sql > "$list" || {
    if [[ -n "$aside" ]]; then rm -f "$list"; rmdir "$aside"; fi
    die "The database refused the cleanup, nothing was changed"
  }
  echo "Purged $posts post(s)."
  if [[ "$OPT_SKIP_FILES" == true ]]; then return 0; fi
  if [[ ! -s "$list" ]]; then rm -f "$list"; rmdir "$aside"; return 0; fi

  while IFS= read -r path; do
    if ! safe_path "$path"; then warn "Skipped unsafe path: $path"; continue; fi
    [[ -f "$DATA_DIR/$path" ]] || continue
    if mkdir -p "$aside/$(dirname "$path")" && mv "$DATA_DIR/$path" "$aside/$path"; then
      moved=$((moved + 1))
    else
      failed=$((failed + 1))
    fi
  done < "$list"
  if [[ "$failed" -eq 0 ]]; then rm -f "$list"; fi
  echo "Moved $moved file(s) to $aside"
  echo "Delete that directory to free the space."
  [[ "$failed" -eq 0 ]] || die "$failed file(s) could not be moved (see above). They are among those listed in $list"
}

# --- Completion -------------------------------------------------------------

command_list() { usage | awk '/^  [a-z]/ { print $1 }'; }
command_flags() { command_usage "$1" | { grep -oE -- '--[a-z][a-z-]+' || true; } | sort -u | paste -sd ' ' -; }

# Commands and options are read from the help, so they cannot drift apart.
# shellcheck disable=SC2016 # the output holds the variables of the target shell
cmd_completion() {
  local name
  parse_args 1 "" "$@"
  case "${ARGS[0]:-}" in
    bash)
      cat <<'EOF'
_mattermost_helpers() {
  local current="${COMP_WORDS[COMP_CWORD]}" words=""
  COMPREPLY=()
  if [[ $COMP_CWORD -eq 1 ]]; then
EOF
      echo "    words=\"$(command_list | paste -sd ' ' -)\""
      echo '  elif [[ "$current" == -* ]]; then'
      echo '    case "${COMP_WORDS[1]}" in'
      command_list | while read -r name; do echo "      $name) words=\"--help $(command_flags "$name")\" ;;"; done
      cat <<EOF
    esac
  fi
  if [[ -n "\$words" ]]; then COMPREPLY=(\$(compgen -W "\$words" -- "\$current")); fi
}
complete -o default -F _mattermost_helpers $PROG
EOF
      ;;
    zsh)
      echo "#compdef $PROG"
      echo 'local -a commands flags'
      echo 'commands=('
      usage | sed -nE "s/^  ([a-z][a-z-]*)( [^ ]+)* {2,}(.*)$/  '\1:\3'/p"
      echo ')'
      echo 'if (( CURRENT == 2 )); then _describe command commands; return; fi'
      echo 'case $words[2] in'
      command_list | while read -r name; do echo "  $name) flags=(--help $(command_flags "$name")) ;;"; done
      echo 'esac'
      echo 'if [[ $words[CURRENT] == -* ]]; then compadd -- $flags; else _files; fi'
      ;;
    *) usage_error "completion needs a shell: bash or zsh" ;;
  esac
}

# --- Main -------------------------------------------------------------------

main() {
  local command="${1:-}" arg
  case "$command" in
    ""|-h|--help|help)
      if [[ "$command" == help && -n "${2:-}" ]]; then
        command_usage "$2" || usage_error "Unknown command: $2"
      else
        usage
      fi
      return 0
      ;;
    -v|--version|version) echo "$VERSION"; return 0 ;;
  esac
  shift
  command_usage "$command" >/dev/null || usage_error "Unknown command: $command"
  for arg in "$@"; do
    case "$arg" in
      --) break ;;
      -h|--help) command_usage "$command"; return 0 ;;
    esac
  done
  setup
  case "$command" in
    login) cmd_login "$@" ;;
    logout) cmd_logout "$@" ;;
    whoami) cmd_whoami "$@" ;;
    unread) cmd_unread "$@" ;;
    read-all) cmd_read_all "$@" ;;
    teams) cmd_teams "$@" ;;
    channels) cmd_channels "$@" ;;
    search) cmd_search "$@" ;;
    export) cmd_export "$@" ;;
    send) cmd_send "$@" ;;
    download-files) cmd_download_files "$@" ;;
    digest) cmd_digest "$@" ;;
    watch) cmd_watch "$@" ;;
    saved) cmd_saved "$@" ;;
    schedule) cmd_schedule "$@" ;;
    remind) cmd_remind "$@" ;;
    join) cmd_join "$@" ;;
    sessions) cmd_sessions "$@" ;;
    completion) cmd_completion "$@" ;;
    status) cmd_status "$@" ;;
    keep-online) cmd_keep_online "$@" ;;
    mute) set_mute mute mention "$@" ;;
    unmute) set_mute unmute all "$@" ;;
    leave-channels) cmd_leave_channels "$@" ;;
    leave-team) cmd_leave_team "$@" ;;
    delete-messages) cmd_delete_messages "$@" ;;
    user-edit) cmd_user_edit "$@" ;;
    server-backup) cmd_server_backup "$@" ;;
    server-cleanup) cmd_server_cleanup "$@" ;;
  esac
}

main "$@"
