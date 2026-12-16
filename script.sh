#!/usr/bin/env bash

# mattermost-helpers: everyday Mattermost chores from the terminal.
# Talks to the REST API v4 with curl and jq. Runs on bash 3.2 (stock macOS).

set -euo pipefail
umask 077

VERSION="1.1.0"
PROG="mattermost-helpers"
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/mattermost-helpers"
CONFIG_FILE="$CONFIG_DIR/config"

# --- Output -----------------------------------------------------------------

info() { echo "$*" >&2; }
warn() { echo "Warning: $*" >&2; }
die() { echo "Error: $*" >&2; exit 1; }
usage_error() { echo "Error: $*" >&2; echo "Run '$PROG --help' for usage." >&2; exit 2; }

# Single-line progress, only when someone is watching.
progress() { if [[ -t 2 ]]; then printf '\r\033[K%s' "$*" >&2; fi; }
progress_end() { if [[ -t 2 ]]; then printf '\r\033[K' >&2; fi; }

# Align tab-separated rows.
table() { if command -v column >/dev/null 2>&1; then column -t -s $'\t'; else cat; fi; }

count_lines() { wc -l < "$1" | tr -d ' '; }

# Other people's text goes to the terminal: drop control characters so a message
# cannot send escape sequences.
JQ_LIB='def clean: gsub("[\\x00-\\x08\\x0b-\\x1f\\x7f]"; "");
def day: (. / 1000 | floor | strftime("%Y-%m-%d %H:%M"));'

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

Write
  send TARGET [TEXT]    Send a message to a channel or a @user
  status [STATE]        Show or set your status
  keep-online           Stay online until you stop it

Clean up
  mute CHANNEL          Mute a channel
  unmute CHANNEL        Unmute a channel
  leave-channels        Leave channels with no recent message
  leave-team [TEAM]     Leave a team
  delete-messages       Back up then delete your own messages

Administer
  user-edit USER        Change a username, email, name, nickname or position
  server-backup         Back up the database and files (run it on the server)
  server-cleanup        Purge deleted posts, set their files aside (same)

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
    send) cat <<EOF
Usage: $PROG send TARGET [TEXT...] [--team TEAM]

Send a message to a channel or a @user. Without TEXT, read standard input:

  $PROG send @alice "Build is green"
  make test 2>&1 | tail -20 | $PROG send dev
EOF
      ;;
    status) cat <<EOF
Usage: $PROG status [online|away|dnd|offline] [--message TEXT] [--emoji NAME]
       $PROG status clear

Without arguments, show the current status. 'clear' removes the custom message.

  --message TEXT   Custom status message
  --emoji NAME     Its emoji (default: speech_balloon)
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
Usage: $PROG leave-team [TEAM] [--yes]

Leave a team. Without TEAM, choose from a list.
EOF
      ;;
    delete-messages) cat <<EOF
Usage: $PROG delete-messages [options]

Permanently delete your own messages, after saving their text in
./mattermost-backup-<date>/my-posts.jsonl (attachments are not saved).

  --channel CHANNEL    Only this channel (default: every channel you are in)
  --before YYYY-MM-DD  Only messages older than this date (UTC)
  --include-threads    Also delete your messages that start a thread holding
                       other messages to keep. Mattermost deletes the WHOLE
                       thread, including the replies of other people.
  --team TEAM          Only this team
  --dry-run            Scan, count and back up, delete nothing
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
PATCH=()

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
    esac
    shift 2
  done
  if [[ "$max" -ge 0 && ${#ARGS[@]} -gt "$max" ]]; then
    usage_error "Unexpected argument: ${ARGS[$max]}"
  fi
}

is_days() { [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]]; }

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
  info "Cancelled."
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
# curl --retry covers timeouts, 429 (honouring Retry-After) and 5xx.
api() {
  local method="$1" path="$2" data="${3:-}"
  : > "$BODY"
  if [[ -n "$data" ]]; then
    HTTP_CODE=$(curl -sS --max-time 60 --retry 4 -o "$BODY" -D "$TMP_DIR/headers" -w '%{http_code}' \
      -X "$method" -H "@$AUTH_HEADER" -H "X-Requested-With: XMLHttpRequest" \
      -H "Content-Type: application/json" --data-binary "@$data" \
      "$MM_SERVER/api/v4$path" </dev/null) || HTTP_CODE="000"
  else
    HTTP_CODE=$(curl -sS --max-time 60 --retry 4 -o "$BODY" -D "$TMP_DIR/headers" -w '%{http_code}' \
      -X "$method" -H "@$AUTH_HEADER" -H "X-Requested-With: XMLHttpRequest" \
      "$MM_SERVER/api/v4$path" </dev/null) || HTTP_CODE="000"
  fi
}

api_ok() { [[ "$HTTP_CODE" == 2?? ]]; }

error_message() {
  local message
  message=$(jq -r "$JQ_LIB"' .message // empty | clean' "$BODY" 2>/dev/null) || message=""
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
    if ! api_ok && [[ "$HTTP_CODE" != 401 ]]; then
      warn "The server did not revoke the session (HTTP $HTTP_CODE)"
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
  local found
  found=$(jq -r --arg t "$1" '
    ([.[] | select(.id == $t or .name == $t)]
     + [.[] | select((.display_name | ascii_downcase) == ($t | ascii_downcase))])
    | first // empty | [.id, .name] | @tsv' "$TEAMS")
  [[ -n "$found" ]] || die "You are not in a team named '$1'. See '$PROG teams'."
  IFS=$'\t' read -r TEAM_ID TEAM_NAME <<< "$found"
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
        else ($t[.team_id] // "?") + "/" + .name end)})
    | sort_by(.type == "D" or .type == "G", .label)' "$TMP_DIR/channels.raw" > "$CHANNELS"
  if [[ -n "$TEAM_ID" ]]; then
    jq --arg team "$TEAM_ID" 'map(select(.team_id == $team))' "$CHANNELS" > "$TMP_DIR/channels.team"
    mv "$TMP_DIR/channels.team" "$CHANNELS"
  fi
}

# Sets CHANNEL_ID and CHANNEL_LABEL. The most specific kind of match wins.
find_channel() {
  local ref="${1#\~}" matches="$TMP_DIR/matches"
  jq -r --arg r "$ref" '
    [.[] | select(.id == $r or .label == $r)] as $exact
    | [.[] | select(.name == $r)] as $named
    | [.[] | select((.display_name // "" | ascii_downcase) == ($r | ascii_downcase))] as $shown
    | (if ($exact | length) > 0 then $exact elif ($named | length) > 0 then $named else $shown end)
    | .[] | [.id, .label] | @tsv' "$CHANNELS" > "$matches"
  case "$(count_lines "$matches")" in
    0) return 1 ;;
    1) IFS=$'\t' read -r CHANNEL_ID CHANNEL_LABEL < "$matches" ;;
    *) die "Several channels match '$1', use one of: $(cut -f2 "$matches" | paste -sd ' ' -)" ;;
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

# --- Unread -----------------------------------------------------------------

UNREAD="" COLLAPSED=false

# With collapsed threads, replies count in the threads, not in the channel.
load_collapsed_setting() {
  local value=""
  api GET "/users/me/preferences/display_settings/name/collapsed_reply_threads"
  if api_ok; then value=$(jq -r '.value // empty' "$BODY"); fi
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
    if ! api_ok; then
      progress_end
      warn "$label: HTTP $HTTP_CODE, $(error_message)"
      failed=$((failed + 1))
    fi
  done 3< "$TMP_DIR/targets"
  progress_end

  while IFS=$'\t' read -r -u 3 id name; do
    api PUT "/users/me/teams/$id/threads/read"
    # Servers without collapsed threads refuse this call; there is nothing to mark.
    if ! api_ok && [[ "$COLLAPSED" == true ]]; then
      warn "Threads of $name: HTTP $HTTP_CODE, $(error_message)"
      failed=$((failed + 1))
    fi
  done 3< <(selected_teams)

  [[ "$failed" -eq 0 ]] || die "$failed item(s) could not be marked as read"
  echo "Marked $total channel(s) and all threads as read."
}

# --- Messages ---------------------------------------------------------------

cmd_send() {
  local text user_id
  parse_args -1 "--team" "$@"
  [[ ${#ARGS[@]} -ge 1 ]] || usage_error "send needs a channel or a @user"
  if [[ ${#ARGS[@]} -ge 2 ]]; then
    text="${ARGS[*]:1}"
  else
    if [[ -t 0 ]]; then info "Type the message, then Ctrl-D:"; fi
    text=$(cat)
  fi
  [[ "$text" == *[![:space:]]* ]] || die "The message is empty"
  connect
  load_teams
  apply_team_option
  load_channels
  if ! find_channel "${ARGS[0]}"; then
    [[ "${ARGS[0]}" == @?* ]] || die "No channel '${ARGS[0]}' among yours. See '$PROG channels'."
    # First message to this person: open the direct channel.
    CHANNEL_LABEL="${ARGS[0]}"
    fetch "/users/username/$(jq -rn --arg u "${CHANNEL_LABEL#@}" '$u | @uri')" "user $CHANNEL_LABEL"
    user_id=$(jq -r '.id' "$BODY")
    jq -n --arg a "$ME_ID" --arg b "$user_id" '[$a, $b]' > "$TMP_DIR/direct"
    api POST "/channels/direct" "$TMP_DIR/direct"
    require_ok "Cannot open a direct channel with $CHANNEL_LABEL"
    CHANNEL_ID=$(jq -r '.id' "$BODY")
  fi
  # The server drops duplicates of a pending_post_id, so a retry cannot post twice.
  printf '%s' "$text" | jq -Rs --arg c "$CHANNEL_ID" --arg p "$ME_ID:$(date +%s)$$" \
    '{channel_id: $c, message: ., pending_post_id: $p}' > "$TMP_DIR/post"
  api POST "/posts" "$TMP_DIR/post"
  require_ok "Cannot send the message"
  echo "Sent to $CHANNEL_LABEL"
}

cmd_search() {
  local id name
  parse_args -1 "--team --json" "$@"
  [[ ${#ARGS[@]} -ge 1 ]] || usage_error "search needs some terms"
  connect
  load_teams
  apply_team_option
  load_channels
  jq -n --arg terms "${ARGS[*]}" '{terms: $terms, is_or_search: false, page: 0, per_page: 100}' > "$TMP_DIR/terms"
  : > "$TMP_DIR/found"
  while IFS=$'\t' read -r -u 3 id name; do
    api POST "/teams/$id/posts/search" "$TMP_DIR/terms"
    require_ok "Search failed"
    jq -c --arg team "$name" '(.posts // {})[] | . + {team: $team}' "$BODY" >> "$TMP_DIR/found"
  done 3< <(selected_teams)
  # Direct messages come back once per team.
  jq -s 'unique_by(.id) | sort_by(-.create_at)' "$TMP_DIR/found" > "$TMP_DIR/results"
  jq 'map(.user_id) | unique' "$TMP_DIR/results" > "$TMP_DIR/authors"
  load_users "$TMP_DIR/authors"
  jq --arg url "$MM_SERVER" --slurpfile users "$USERS" --slurpfile channels "$CHANNELS" '
    ($channels[0] | map({(.id): .label}) | add // {}) as $c
    | map({id, create_at, username: ($users[0][.user_id] // .user_id),
        channel: ($c[.channel_id] // .channel_id), message, url: "\($url)/\(.team)/pl/\(.id)"})' \
    "$TMP_DIR/results" > "$TMP_DIR/report"
  if [[ "$OPT_JSON" == true ]]; then
    cat "$TMP_DIR/report"
  elif [[ "$(jq 'length' "$TMP_DIR/report")" == 0 ]]; then
    echo "No message found."
  else
    jq -r "$JQ_LIB"' .[] | "\(.create_at | day)  @\(.username) in \(.channel | clean)",
      (.message | clean | split("\n")[] | "  " + .), "  \(.url)", ""' "$TMP_DIR/report"
  fi
}

cmd_export() {
  local format count=0 before="" size out="$TMP_DIR/export"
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

  : > "$TMP_DIR/posts"
  while true; do
    fetch "/channels/$CHANNEL_ID/posts?per_page=200${before:+&before=$before}" "messages of $CHANNEL_LABEL"
    size=$(jq '.order | length' "$BODY")
    if [[ "$size" -eq 0 ]]; then break; fi
    jq -c '.posts as $p | .order[] | $p[.] | select((.delete_at // 0) == 0)
      | select((.type // "") | startswith("system_") | not)' "$BODY" >> "$TMP_DIR/posts"
    before=$(jq -r '.order | last' "$BODY")
    count=$((count + size))
    progress "Reading $CHANNEL_LABEL: $count messages"
  done
  progress_end
  if jq -e '(.first_inaccessible_post_time // 0) != 0' "$BODY" >/dev/null; then
    warn "The server hides part of its older history: the export is incomplete."
  fi

  jq -s 'map(.user_id) | unique' "$TMP_DIR/posts" > "$TMP_DIR/authors"
  load_users "$TMP_DIR/authors"
  jq -sc --slurpfile users "$USERS" 'unique_by(.id) | sort_by(.create_at)[]
    | . + {username: ($users[0][.user_id] // .user_id)}' "$TMP_DIR/posts" > "$out.jsonl"
  if [[ "$format" == md ]]; then
    { printf '# %s\n\n' "$CHANNEL_LABEL"
      jq -r "$JQ_LIB"' "**@\(.username)** · \(.create_at | day) UTC"
        + (if (.root_id // "") != "" then " · reply" else "" end), "",
        (.message | clean), "",
        ((.metadata.files // [])[] | "- Attachment: \(.name | clean)", "")' "$out.jsonl"
    } > "$out.md"
  fi
  if [[ -n "$OPT_OUTPUT" ]]; then
    cat "$out.$format" > "$OPT_OUTPUT"
    info "Exported $(count_lines "$out.jsonl") messages from $CHANNEL_LABEL to $OPT_OUTPUT"
  else
    cat "$out.$format"
  fi
}

# --- Status and notifications -----------------------------------------------

cmd_status() {
  local state emoji
  parse_args 1 "--message --emoji" "$@"
  state="${ARGS[0]:-}"
  case "$state" in
    ""|online|away|dnd|offline) : ;;
    clear) [[ -z "$OPT_MESSAGE$OPT_EMOJI" ]] || usage_error "'status clear' takes no option" ;;
    *) usage_error "Unknown status '$state' (online, away, dnd, offline or clear)" ;;
  esac
  if [[ -n "$OPT_EMOJI" && -z "$OPT_MESSAGE" ]]; then usage_error "--emoji needs --message"; fi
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
    jq -n --arg id "$ME_ID" --arg s "$state" '{user_id: $id, status: $s}' > "$TMP_DIR/status"
    api PUT "/users/me/status" "$TMP_DIR/status"
    require_ok "Cannot set the status"
    echo "Status set to $state."
  fi
  if [[ -n "$OPT_MESSAGE" ]]; then
    emoji="${OPT_EMOJI:-speech_balloon}"
    emoji="${emoji#:}"
    jq -n --arg t "$OPT_MESSAGE" --arg e "${emoji%:}" '{text: $t, emoji: $e}' > "$TMP_DIR/status"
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
    if ! api_ok; then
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
  api_ok || return 0
  for id in $(jq -r --slurpfile t "$TEAMS" '[.[].team_id] - [$t[0][].id] | unique[]' "$BODY"); do
    api GET "/teams/$id"
    if api_ok; then
      jq --slurpfile t "$TEAMS" '$t[0] + [.]' "$BODY" > "$TMP_DIR/teams.new"
      mv "$TMP_DIR/teams.new" "$TEAMS"
    fi
  done
}

cmd_leave_team() {
  local choice="" total
  parse_args 1 "--yes" "$@"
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
    if [[ -z "$choice" ]]; then info "Cancelled."; return 0; fi
    [[ "$choice" =~ ^[1-9][0-9]{0,3}$ && "$choice" -le "$total" ]] || die "Invalid choice: $choice"
    resolve_team "$(jq -r --argjson i "$choice" '.[$i - 1].id' "$TEAMS")"
  fi
  confirm y "Leave the team $TEAM_NAME and all its channels? [y/N] " || return 0
  api DELETE "/teams/$TEAM_ID/members/$ME_ID"
  require_ok "Cannot leave $TEAM_NAME"
  echo "Left the team $TEAM_NAME."
}

# --- Deleting ---------------------------------------------------------------

cmd_delete_messages() {
  local cutoff=null out mine failed_log channel_id label before oldest_id oldest_at
  local index=0 channel_count scan_errors=0 hidden=false
  local total kept targets post_id is_root processed=0 deleted=0 skipped=0 errors=0
  parse_args 0 "--channel --before --include-threads --team --dry-run --yes" "$@"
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
    before=""
    progress "Scanning $index/$channel_count: $label"
    while true; do
      api GET "/channels/$channel_id/posts?per_page=200${before:+&before=$before}"
      if ! api_ok; then
        progress_end
        if [[ "$HTTP_CODE" == 401 ]]; then require_ok "Cannot scan $label"; fi
        warn "Cannot fully scan $label (HTTP $HTTP_CODE): $(error_message)"
        scan_errors=$((scan_errors + 1))
        break
      fi
      jq -c --arg me "$ME_ID" --arg channel "$label" --argjson cutoff "$cutoff" '
        .posts as $p | .order[] | $p[.]
        | select(.user_id == $me and (.delete_at // 0) == 0)
        | select((.type // "") | startswith("system_") | not)
        | select($cutoff == null or .create_at < $cutoff)
        | . + {channel_label: $channel}' "$BODY" >> "$mine"
      # Threads holding a reply we must keep: deleting the root would delete it.
      jq -r --arg me "$ME_ID" --argjson cutoff "$cutoff" '
        .posts[] | select((.root_id // "") != "" and (.delete_at // 0) == 0)
        | select(.user_id != $me or ($cutoff != null and .create_at >= $cutoff))
        | .root_id' "$BODY" >> "$TMP_DIR/protected"
      if jq -e '(.first_inaccessible_post_time // 0) != 0' "$BODY" >/dev/null; then hidden=true; fi
      IFS=$'\t' read -r oldest_id oldest_at < <(jq -r '.posts as $p | (.order | last) as $id
        | if $id then [$id, $p[$id].create_at] else ["-", 0] end | @tsv' "$BODY")
      if [[ "$oldest_id" == "-" || "$oldest_at" -lt "$ME_CREATED" ]]; then break; fi
      before="$oldest_id"
    done
  done 3< "$TMP_DIR/scan"
  progress_end

  jq -rs --rawfile protected "$TMP_DIR/protected" --argjson all "$OPT_INCLUDE_THREADS" '
    ($protected | split("\n") | map({(.): true}) | add // {}) as $keep
    | unique_by(.id) | sort_by(-.create_at)[]
    | [.id, ((.root_id // "") == ""), ($keep[.id] // false)] | @tsv' "$mine" > "$TMP_DIR/plan"
  total=$(count_lines "$TMP_DIR/plan")
  kept=$(awk -F '\t' '$3 == "true"' "$TMP_DIR/plan" | wc -l | tr -d ' ')
  if [[ "$OPT_INCLUDE_THREADS" == true ]]; then
    cp "$TMP_DIR/plan" "$TMP_DIR/targets"
  else
    awk -F '\t' '$3 != "true"' "$TMP_DIR/plan" > "$TMP_DIR/targets"
  fi
  targets=$(count_lines "$TMP_DIR/targets")

  echo "Your messages found:         $total"
  echo "  starting a shared thread:  $kept"
  echo "To delete:                   $targets"
  echo "Backup (text only):          $mine"
  if [[ "$kept" -gt 0 && "$OPT_INCLUDE_THREADS" == true ]]; then
    warn "other replies in those $kept thread(s), including other people's, will be deleted too. They are not backed up."
  elif [[ "$kept" -gt 0 ]]; then
    echo "Those $kept message(s) are kept. --include-threads deletes them with their replies."
  fi
  if [[ "$scan_errors" -gt 0 ]]; then
    warn "$scan_errors channel(s) could not be fully scanned: the counts are incomplete."
  fi
  if [[ "$hidden" == true ]]; then
    warn "The server hides part of its older history: those messages cannot be deleted here."
  fi
  if [[ "$OPT_DRY_RUN" == true ]]; then echo "Dry run: nothing was deleted."; return 0; fi
  if [[ "$targets" -eq 0 ]]; then echo "Nothing to delete."; return 0; fi
  confirm DELETE "Type DELETE to permanently delete $targets message(s): " || return 0

  while IFS=$'\t' read -r -u 3 post_id is_root _; do
    processed=$((processed + 1))
    progress "Deleting $processed/$targets, $errors error(s)"
    if [[ "$is_root" == true && "$OPT_INCLUDE_THREADS" != true ]]; then
      # Someone may have replied since the scan.
      api GET "/posts/$post_id/thread"
      if api_ok && jq -e --arg me "$ME_ID" '[.posts[] | select(.user_id != $me and (.delete_at // 0) == 0)]
          | length > 0' "$BODY" >/dev/null; then
        skipped=$((skipped + 1))
        continue
      fi
    fi
    # Delete only when the check above succeeded (or was not needed).
    if [[ "$is_root" != true || "$OPT_INCLUDE_THREADS" == true ]] || api_ok; then
      api DELETE "/posts/$post_id"
    fi
    case "$HTTP_CODE" in
      2??|404) deleted=$((deleted + 1)) ;; # 404: already gone
      401) progress_end; require_ok "Cannot delete" ;;
      *)
        errors=$((errors + 1))
        printf '%s\t%s\t%s\n' "$post_id" "$HTTP_CODE" "$(error_message)" >> "$failed_log"
        ;;
    esac
  done 3< "$TMP_DIR/targets"
  progress_end

  echo "Deleted $deleted message(s)."
  if [[ "$skipped" -gt 0 ]]; then echo "Kept $skipped message(s) that got a reply in the meantime."; fi
  [[ "$errors" -eq 0 ]] || die "$errors message(s) could not be deleted, see $failed_log"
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
  local cutoff expired posts files path aside present=0 moved=0 failed=0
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

  # List and delete in one transaction, so the list matches what was deleted.
  { echo "BEGIN ISOLATION LEVEL REPEATABLE READ;"
    cat "$TMP_DIR/paths.sql"
    echo "DELETE FROM fileinfo WHERE $expired;"
    echo "DELETE FROM posts WHERE $expired;"
    echo "COMMIT;"
  } | sql > "$TMP_DIR/paths" || die "The database refused the cleanup, nothing was changed"
  echo "Purged $posts post(s)."
  if [[ "$OPT_SKIP_FILES" == true || ! -s "$TMP_DIR/paths" ]]; then return 0; fi

  aside="$OUTPUT_DIR/mattermost-purged-$(date +%Y%m%d-%H%M%S)"
  mkdir "$aside"
  while IFS= read -r path; do
    if ! safe_path "$path"; then warn "Skipped unsafe path: $path"; continue; fi
    [[ -f "$DATA_DIR/$path" ]] || continue
    if mkdir -p "$aside/$(dirname "$path")" && mv "$DATA_DIR/$path" "$aside/$path"; then
      moved=$((moved + 1))
    else
      failed=$((failed + 1))
    fi
  done < "$TMP_DIR/paths"
  echo "Moved $moved file(s) to $aside"
  echo "Delete that directory to free the space."
  [[ "$failed" -eq 0 ]] || die "$failed file(s) could not be moved (see above)"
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
