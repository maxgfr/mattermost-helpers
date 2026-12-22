#!/usr/bin/env bash

# Usage:
#   ./test.sh                  Offline checks, some against a simulated server (python3)
#   ./test.sh live CONTAINER   Every command, against a fresh and disposable
#                              mattermost/mattermost-preview container on port 8065
#
# TEST_BASH picks the bash that runs the script (e.g. /bin/bash for 3.2 on macOS).

set -euo pipefail
cd "$(dirname "$0")"

ROOT="$PWD"
TEST_BASH="${TEST_BASH:-bash}"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export XDG_CONFIG_HOME="$WORK/alice"
unset MM_URL MM_TOKEN PGDATABASE MM_SQLSETTINGS_DATASOURCE
COUNT=0
OUT=""

run() { "$TEST_BASH" "$ROOT/script.sh" "$@"; }
pass() { COUNT=$((COUNT + 1)); echo "ok - $1"; }
fail() { echo "FAILED - $1" >&2; echo "$OUT" >&2; exit 1; }

# expect CODE PATTERN ARGS...: exit code and output (stdout + stderr) of a command
expect() {
  local code="$1" pattern="$2" actual=0
  shift 2
  OUT=$(run "$@" 2>&1 </dev/null) || actual=$?
  [[ "$actual" == "$code" ]] || fail "'$*' exited with $actual, expected $code"
  [[ "$OUT" == *"$pattern"* ]] || fail "'$*' did not print: $pattern"
  pass "$* -> $code"
}

check() { if [[ "$2" == "$3" ]]; then pass "$1"; else OUT="got: $2"; fail "$1 (expected: $3)"; fi; }

offline() {
  local command
  echo "# bash $("$TEST_BASH" -c 'echo $BASH_VERSION')"
  expect 0 "Usage:" --help
  expect 0 "Usage:"
  expect 0 "." --version
  for command in login logout whoami unread read-all teams channels search export send status keep-online download-files digest watch saved schedule remind join sessions completion \
    mute unmute leave-channels leave-team delete-messages user-edit server-backup server-cleanup; do
    expect 0 "Usage: mattermost-helpers $command" "$command" --help
    expect 0 "Usage: mattermost-helpers $command" help "$command"
  done
  expect 2 "Unknown command" nope
  expect 2 "Unknown option" teams --nope
  expect 2 "Unknown option" unread --yes
  expect 2 "Unexpected argument" teams extra
  expect 2 "needs a value" unread --team
  expect 2 "needs a value" delete-messages --channel ""
  expect 2 "Invalid date" delete-messages --before 2026-02-31 --dry-run
  expect 2 "Invalid date" delete-messages --before yesterday --dry-run
  expect 2 "number of days" leave-channels --dry-run
  expect 2 "number of days" leave-channels --inactive 0 --dry-run
  expect 2 "number of days" server-cleanup --dry-run
  local post=abcdefghijklmnopqrstuvwxyz
  expect 2 "duration" digest --since soon
  expect 2 "duration" remind "$post" --in 2
  expect 2 "either --at or --in" remind "$post"
  expect 2 "either --at or --in" remind "$post" --in 2h --at 10:00
  expect 2 "future time" remind "$post" --at 25:00
  expect 2 "future time" remind "$post" --at "2020-01-01 10:00"
  expect 2 "future time" remind "$post" --at "2099-02-31 10:00"
  expect 2 "Not a message" remind hello --in 2h
  expect 1 "Not logged in" remind "https://example.com/acme/pl/$post" --at "2099-02-28 10:00"
  expect 1 "Not logged in" remind "$post" --at 00:00
  expect 2 "--for needs" status online --for 2h
  expect 2 "needs a channel" schedule --in 2h
  expect 1 "Cannot read the file" send dev --file /nope
  expect 1 "Refusing" join '*'
  expect 1 "Refusing" sessions --inactive 30
  expect 2 "bash or zsh" completion fish
  expect 2 "Choose either" delete-messages --include-threads --blank-threads --dry-run
  run completion bash > "$WORK/completion.bash"
  # shellcheck disable=SC1091
  check "bash completion" "$(source "$WORK/completion.bash"; COMP_WORDS=(mattermost-helpers status --f); COMP_CWORD=2; _mattermost_helpers; echo "${COMPREPLY[@]}")" "--for"
  expect 2 "Unknown status" status sleeping
  expect 2 "something to change" user-edit bob
  expect 2 "needs a team name" leave-team --yes
  expect 1 "Refusing" delete-messages
  expect 1 "Refusing" leave-channels --inactive 30
  expect 1 "Refusing" leave-team some-team
  expect 1 "Refusing" server-cleanup --older-than 30
  expect 1 "Not logged in" teams
  expect 1 "Not logged in" keep-online
  expect 1 "must start with https" login http://example.com
  expect 0 "Not logged in" logout
  MM_TOKEN=x expect 1 "MM_URL is not" teams
  mkdir -p "$XDG_CONFIG_HOME/mattermost-helpers"
  printf 'url=https://a.invalid\ntoken=secret\nkind=token\n' > "$XDG_CONFIG_HOME/mattermost-helpers/config"
  MM_URL=https://b.invalid expect 1 "differs from the saved session" teams
  expect 0 "Logged out" logout
}

# --- Simulated server -------------------------------------------------------

# What a healthy server cannot show: error pages, long threads, missing metadata.
# MODE picks the fault; every write is logged in $WORK/writes.
fake_server() {
  cat > "$WORK/server.py" <<'PY'
import json, re, sys, time
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, urlparse

work, me, bob = sys.argv[1], "a" * 26, "b" * 26
now = int(time.time() * 1000)

def post(pid, user, at, root="", **more):
    return {"id": pid.ljust(26, "0"), "user_id": user, "create_at": at, "delete_at": 0, "root_id": root,
            "message": pid, "type": "", "channel_id": "c" * 26, **more}

def listing(posts, **more):
    return {"order": [p["id"] for p in posts], "posts": {p["id"]: p for p in posts}, **more}

root = post("root", me, now - 5000)
thread = [root] + [post(f"mine{i:04}", me, now - 4000 + i, root["id"]) for i in range(250)]
late = post("late", bob, now - 1000, root["id"])
file_post = post("file", me, now - 5000, file_ids=["f" * 26], metadata={})
busy = [post(f"busy{i:04}", bob, now - i * 10, message=f"@alice {i}") for i in range(1200)]

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def answer(self, body, code=200):
        data = body.encode() if isinstance(body, str) else json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    def do_GET(self):
        mode = open(work + "/mode").read().strip()
        url = urlparse(self.path)
        path, query = url.path[7:], {k: v[0] for k, v in parse_qs(url.query).items()}
        if mode.startswith("forbidden ") and re.search(mode[10:], path): return self.answer({"message": "no access"}, 403)
        if mode.startswith("html ") and re.search(mode[5:], path): return self.answer("<html>Sign in to the proxy</html>")
        if path == "/users/me": return self.answer({"id": me, "username": "alice", "create_at": 1})
        if path == "/users/me/teams": return self.answer([{"id": "t" * 26, "name": "team", "display_name": "Team"}])
        if path == "/users/me/channels":
            return self.answer([{"id": "c" * 26, "name": "dev", "display_name": "Dev", "type": "O", "team_id": "t" * 26,
                                 "last_post_at": now, "create_at": 1, "total_msg_count": 9}])
        if path.endswith("/channels/members"): return self.answer([{"channel_id": "c" * 26, "msg_count": 9, "mention_count": 0,
                                                                    "last_viewed_at": now, "notify_props": {}}])
        if path == "/config/client": return self.answer({"CollapsedThreads": "disabled"})
        if path.endswith("/thread"):
            if "fromPost" in query: return self.answer(listing([root] + thread[200:] + [late], has_next=False))
            return self.answer(listing(thread[:200], has_next=True) if mode == "thread" else listing([root]))
        if path.endswith("/posts"):
            posts = {"files": [file_post], "digest": busy, "thread": thread[::-1]}.get(mode, [root])
            if "since" in query: return self.answer(listing(posts[-1000:]))  # as in GetPostsSince: any 1000 of them
            if "before" in query: posts = posts[[p["id"] for p in posts].index(query["before"]) + 1:]
            return self.answer(listing(posts[:int(query["per_page"])]))
        self.answer({"message": "not found"}, 404)
    def write(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or "null")
        if self.path.endswith("/users/ids"): return self.answer([{"id": i, "username": "bob"} for i in body])
        with open(work + "/writes", "a") as log: log.write(f"{self.command} {self.path[7:]}\n")
        self.answer({"status": "OK"})
    do_POST = do_PUT = do_DELETE = write

server = HTTPServer(("127.0.0.1", 0), Handler)
open(work + "/port", "w").write(str(server.server_port))
server.serve_forever()
PY
  python3 "$WORK/server.py" "$WORK" &
  SERVER_PID=$!
  trap 'kill "$SERVER_PID" 2>/dev/null; rm -rf "$WORK"' EXIT
  for _ in $(seq 50); do if [[ -s "$WORK/port" ]]; then break; fi; sleep 0.1; done
  MM_URL="http://127.0.0.1:$(cat "$WORK/port")"
  export MM_URL MM_TOKEN=token
}

# simulate MODE CODE PATTERN ARGS...
simulate() {
  echo "$1" > "$WORK/mode"
  shift
  : > "$WORK/writes"
  expect "$@"
}
writes() { wc -l < "$WORK/writes" | tr -d ' '; }

simulated() {
  local command kind
  fake_server
  mkdir "$WORK/run"
  cd "$WORK/run"
  simulate ok 0 "Deleted 1 message" delete-messages --yes
  check "the message is deleted" "$(cat "$WORK/writes")" "DELETE /posts/root0000000000000000000000"

  # An answer that is not a thread says nothing about the replies.
  simulate "html /thread$" 1 "could not be processed" delete-messages --yes
  check "nothing deleted after an unreadable thread" "$(writes)" 0
  # Recent servers return threads by pages of 200.
  simulate thread 0 "Kept 1 message" delete-messages --yes
  check "a reply on the second page of a thread is seen" "$(grep -c root0 "$WORK/writes" || true)" 0
  # The server may leave the attachments out of the metadata.
  simulate files 0 "Kept 1 message" delete-messages --yes
  check "a message whose attachment is unknown is kept" "$(writes)" 0

  # The server cuts `since` to 1000 messages, in no particular order.
  simulate digest 0 "@alice 0" digest --since 1d
  check "digest reads every message" "$(grep -c "@alice" <<< "$OUT")" 1200

  # A refused or foreign answer is an error, never "nothing found".
  for kind in forbidden html; do
    while IFS='|' read -r path command; do
      # shellcheck disable=SC2086
      simulate "$kind $path" 1 "Error" $command
      check "nothing written ($kind $path)" "$(writes)" 0
    done <<'EOF'
/users/me$|whoami
/teams$|teams
/channels$|channels
/channels$|leave-channels --inactive 1 --yes
/channels$|delete-messages --yes
/members$|unread
/members$|read-all
/posts$|export dev
/posts$|digest
/flagged$|saved
/sessions$|sessions --inactive 1 --yes
/team/|schedule
/teams/.*/channels$|join x*  --yes
EOF
  done
  cd "$ROOT"
}

# --- Live -------------------------------------------------------------------

URL="http://localhost:8065"
CONTAINER=""
PASSWORD='Pa"ss\w0rd=%1 !'

# call TOKEN METHOD PATH [JSON]: direct API access, to prepare and to verify
call() {
  curl -sS -X "$2" -H "Authorization: Bearer $1" -H "Content-Type: application/json" \
    ${4:+-d "$4"} "$URL/api/v4$3"
}
bob() { XDG_CONFIG_HOME="$WORK/bob" run "$@"; }
in_container() { docker exec -i "$CONTAINER" "$@"; }
new_user() {
  jq -n --arg u "$1" --arg p "$PASSWORD" '{username: $u, email: "\($u)@example.com", password: $p}' \
    | curl -sS -H "Authorization: Bearer ${2:-}" -H "Content-Type: application/json" -d @- "$URL/api/v4/users" \
    | jq -r .id
}
token_of() { sed -n 's/^token=//p' "$WORK/$1/mattermost-helpers/config"; }
post() { call "$1" POST /posts "$(jq -n --arg c "$2" --arg m "$3" --arg r "${4:-}" \
  '{channel_id: $c, message: $m, root_id: $r}')" | jq -r .id; }
exists() { call "$ALICE" GET "/posts/$1" | jq -r 'if .id and (.message != null) and (.status_code == null) then "yes" else "no" end'; }

live() {
  local bob_id team dev old ops dm root reply plain file_id blank
  CONTAINER="$1"
  for _ in $(seq 90); do
    if curl -sf "$URL/api/v4/system/ping" >/dev/null; then break; fi
    sleep 2
  done

  new_user alice >/dev/null
  OUT=$(printf '%s\n' "$PASSWORD" | run login "$URL/" --user alice 2>&1) || fail login
  pass "login with a password full of special characters"
  ALICE=$(token_of alice)
  bob_id=$(new_user bob "$ALICE")
  XDG_CONFIG_HOME="$WORK/bob" expect 1 "Not logged in" whoami
  printf '%s\n' "$PASSWORD" | bob login "$URL" --user bob >/dev/null 2>&1
  BOB=$(token_of bob)
  check "session file is private" "$(ls -l "$XDG_CONFIG_HOME/mattermost-helpers/config" | cut -c1-10)" "-rw-------"
  OUT=$(echo wrong | XDG_CONFIG_HOME="$WORK/none" run login "$URL" --user alice 2>&1) && fail "wrong password accepted"
  pass "wrong password refused"
  expect 0 "@alice on $URL" whoami

  team=$(call "$ALICE" POST /teams '{"name":"acme","display_name":"Acme Corp","type":"O"}' | jq -r .id)
  call "$ALICE" POST /teams '{"name":"other","display_name":"Other","type":"O"}' >/dev/null
  call "$ALICE" POST "/teams/$team/members" "{\"team_id\":\"$team\",\"user_id\":\"$bob_id\"}" >/dev/null
  channel() {
    local id
    id=$(call "$ALICE" POST /channels "{\"team_id\":\"$team\",\"name\":\"$1\",\"display_name\":\"$2\",\"type\":\"$3\"}" | jq -r .id)
    call "$ALICE" POST "/channels/$id/members" "{\"user_id\":\"$bob_id\"}" >/dev/null
    echo "$id"
  }
  dev=$(channel dev "Dev Talk" O)
  old=$(channel old "Old stuff" O)
  ops=$(channel ops "Ops" P)

  # Bob is an ordinary user: he does the everyday work.
  expect 0 "Acme Corp" teams
  XDG_CONFIG_HOME="$WORK/bob" expect 0 "acme/dev" channels --team "acme corp"
  expect 0 "Sent to acme/dev" send dev 'Quote " and \ backslash' -- --flag
  check "message is sent verbatim" "$(call "$ALICE" GET "/channels/$dev/posts" | jq -r '.order[0] as $i | .posts[$i].message')" 'Quote " and \ backslash --flag'
  printf 'line 1\nline 2\n' | run send "Dev Talk" >/dev/null
  check "message is read from stdin" "$(call "$ALICE" GET "/channels/$dev/posts" | jq -r '.order[0] as $i | .posts[$i].message')" $'line 1\nline 2'
  expect 0 "Sent to @bob" send @bob hello there
  expect 0 "Sent to @bob" send @bob again
  expect 1 "No channel" send nowhere hi
  dm=$(call "$BOB" GET /users/me/channels | jq -r '.[] | select(.type == "D") | .id')

  XDG_CONFIG_HOME="$WORK/bob" expect 0 "acme/dev" unread
  [[ "$OUT" == *"@alice"* ]] || fail "unread misses the direct message"
  XDG_CONFIG_HOME="$WORK/bob" expect 0 "Dry run" read-all --dry-run
  XDG_CONFIG_HOME="$WORK/bob" expect 0 "acme/dev" unread
  XDG_CONFIG_HOME="$WORK/bob" expect 0 "Marked" read-all --team acme
  XDG_CONFIG_HOME="$WORK/bob" expect 0 "@alice" unread
  [[ "$OUT" != *"acme/dev"* ]] || fail "read-all --team left the team unread"
  XDG_CONFIG_HOME="$WORK/bob" expect 0 "Marked" read-all
  XDG_CONFIG_HOME="$WORK/bob" expect 0 "Nothing unread" unread

  # An unread reply in a followed thread
  root=$(post "$BOB" "$dev" "root by bob")
  reply=$(post "$ALICE" "$dev" "reply by alice" "$root")
  XDG_CONFIG_HOME="$WORK/bob" expect 0 "acme" unread
  XDG_CONFIG_HOME="$WORK/bob" expect 0 "Marked" read-all
  XDG_CONFIG_HOME="$WORK/bob" expect 0 "Nothing unread" unread
  check "threads are read" "$(call "$BOB" GET "/users/me/teams/$team/threads?totalsOnly=true" | jq .total_unread_threads)" 0

  XDG_CONFIG_HOME="$WORK/bob" expect 0 "mute acme/dev" mute dev
  check "channel is muted" "$(call "$BOB" GET "/channels/$dev/members/me" | jq -r .notify_props.mark_unread)" mention
  post "$ALICE" "$dev" "while muted" >/dev/null
  XDG_CONFIG_HOME="$WORK/bob" expect 0 "Nothing unread" unread
  XDG_CONFIG_HOME="$WORK/bob" expect 0 "unmute acme/dev" unmute acme/dev
  XDG_CONFIG_HOME="$WORK/bob" expect 0 "acme/dev" unread

  XDG_CONFIG_HOME="$WORK/bob" expect 0 "set to dnd" status dnd --message "Deep work" --emoji :tomato:
  XDG_CONFIG_HOME="$WORK/bob" expect 0 "dnd  :tomato: Deep work" status
  XDG_CONFIG_HOME="$WORK/bob" expect 0 "cleared" status clear
  XDG_CONFIG_HOME="$WORK/bob" expect 0 "dnd" status
  [[ "$OUT" != *tomato* ]] || fail "custom status is still there"

  keep_online() {
    local pid
    XDG_CONFIG_HOME="$WORK/bob" "$TEST_BASH" "$ROOT/script.sh" keep-online 2>"$WORK/online.log" &
    pid=$!
    sleep 5
    kill "$pid"
    wait "$pid" || true
  }
  keep_online
  check "keep-online respects do not disturb" "$(bob status)" dnd
  bob status away >/dev/null
  keep_online
  check "keep-online sets the status back" "$(bob status)" online

  XDG_CONFIG_HOME="$WORK/bob" expect 0 "@alice in acme/dev" search backslash
  XDG_CONFIG_HOME="$WORK/bob" expect 0 "No message found" search zzzznothing

  echo "some notes" > "$WORK/notes.txt"
  file_id=$(curl -sS -H "Authorization: Bearer $BOB" -F "channel_id=$dev" -F "files=@$WORK/notes.txt" "$URL/api/v4/files" | jq -r '.file_infos[0].id')
  plain=$(call "$BOB" POST /posts "{\"channel_id\":\"$dev\",\"message\":\"with a file\",\"file_ids\":[\"$file_id\"]}" | jq -r .id)
  live_extras "$dev" "$plain"
  expect 0 "Attachment: notes.txt" export dev
  [[ "$OUT" == *"· reply"* && "$OUT" != *"joined"* ]] || fail "export: reply or system messages"
  expect 0 "Exported" export dev --format jsonl -o "$WORK/dev.jsonl"
  check "jsonl export has usernames" "$(jq -rs 'map(.username) | unique | join(",")' "$WORK/dev.jsonl")" "alice,bob"
  expect 1 "already exists" export dev -o "$WORK/dev.jsonl"
  for i in $(seq 230); do echo "$i"; done | xargs -P 8 -I{} curl -sS -o /dev/null -H "Authorization: Bearer $ALICE" \
    -H "Content-Type: application/json" -d "{\"channel_id\":\"$ops\",\"message\":\"n{}\"}" "$URL/api/v4/posts"
  # Messages 195 to 206 in the same millisecond, across the limit between two pages
  query_mm "WITH ranked AS (
      SELECT id, row_number() OVER (ORDER BY createat DESC) AS n, max(createat) OVER () - 1000 AS base
      FROM posts WHERE channelid = '$ops')
    UPDATE posts SET createat = base + CASE WHEN n < 195 THEN 195 - n WHEN n <= 206 THEN 0 ELSE 206 - n END
    FROM ranked WHERE posts.id = ranked.id"
  call "$ALICE" POST /caches/invalidate >/dev/null
  check "export reads every page" "$(run export ops --format jsonl 2>/dev/null | wc -l | tr -d ' ')" 230

  OUT=$(cd "$WORK" && run delete-messages --channel ops --dry-run)
  [[ "$OUT" == *"messages found:         230"* ]] || fail "delete-messages misses a message"
  pass "delete-messages scans every page"

  # Deleting: Bob's root with a reply from Alice must survive.
  cd "$WORK"
  XDG_CONFIG_HOME="$WORK/bob" expect 0 "Dry run" delete-messages --dry-run
  check "dry run deletes nothing" "$(exists "$plain")" yes
  XDG_CONFIG_HOME="$WORK/bob" expect 0 "Nothing to delete" delete-messages --before 2020-01-01 --yes
  post "$BOB" "$dm" "bob in dm" >/dev/null
  XDG_CONFIG_HOME="$WORK/bob" expect 0 "Deleted 1 message" delete-messages --channel @alice --yes
  check "--channel leaves the others" "$(exists "$plain")" yes
  XDG_CONFIG_HOME="$WORK/bob" expect 0 "Deleted 2 message" delete-messages --yes
  sleep 2
  check "attachment is gone for its author" "$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $BOB" "$URL/api/v4/files/$file_id")" 404
  check "attachment is gone for the others" "$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $ALICE" "$URL/api/v4/files/$file_id")" 404
  check "plain message is deleted" "$(exists "$plain")" no
  check "attachment is backed up" "$(cat mattermost-backup-*/files/*_notes.txt)" "some notes"
  check "thread root is kept" "$(exists "$root")" yes
  check "reply of someone else is kept" "$(exists "$reply")" yes
  check "backup has the message" "$(cat mattermost-backup-*/my-posts.jsonl | jq -r 'select(.message == "with a file") | .message' | sort -u)" "with a file"

  # Blanking: the root is emptied, the reply stays, others cannot read the old version.
  file_id=$(curl -sS -H "Authorization: Bearer $BOB" -F "channel_id=$dev" -F "files=@$WORK/notes.txt" "$URL/api/v4/files" | jq -r '.file_infos[0].id')
  blank=$(call "$BOB" POST /posts "{\"channel_id\":\"$dev\",\"message\":\"blank me\",\"file_ids\":[\"$file_id\"]}" | jq -r .id)
  post "$ALICE" "$dev" "reply to blank" "$blank" >/dev/null
  as_bob 0 "To blank:                    2" delete-messages --blank-threads --dry-run
  check "dry run blanks nothing" "$(call "$ALICE" GET "/posts/$blank" | jq -r .message)" "blank me"
  as_bob 0 "Blanked 2 message" delete-messages --blank-threads --yes
  sleep 2
  check "blanked message is empty" "$(call "$ALICE" GET "/posts/$blank" | jq -c '[.message, (.file_ids // [])]')" '["(message deleted)",[]]'
  check "its reply stays" "$(call "$ALICE" GET "/posts/$blank/thread" | jq -r '[.posts[].message] | any(. == "reply to blank")')" true
  check "its attachment is gone" "$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $ALICE" "$URL/api/v4/files/$file_id")" 404
  check "its history is closed to others" "$(call "$ALICE" GET "/posts/$blank/edit_history" | jq .status_code)" 403
  check "both attachments are backed up" "$(find . -path './mattermost-backup-*' -name '*_notes.txt' | wc -l | tr -d ' ')" 2
  as_bob 0 "Nothing to delete" delete-messages --blank-threads --yes
  XDG_CONFIG_HOME="$WORK/bob" expect 0 "Deleted 2 message" delete-messages --include-threads --yes
  check "--include-threads deletes the root" "$(exists "$root")" no
  XDG_CONFIG_HOME="$WORK/bob" expect 0 "Nothing to delete" delete-messages --yes
  cd "$ROOT"

  # Profiles
  XDG_CONFIG_HOME="$WORK/bob" expect 0 "nickname:  -> Bobby" user-edit me --nickname Bobby
  XDG_CONFIG_HOME="$WORK/bob" expect 0 "nickname: Bobby -> " user-edit me --nickname ""
  XDG_CONFIG_HOME="$WORK/bob" expect 1 "Cannot update" user-edit alice --nickname nope
  expect 0 "first_name:  -> Robert" user-edit @bob --first-name Robert --position "Head of \"Ops\"" --email robert@example.com
  check "admin edits a user" "$(call "$ALICE" GET "/users/$bob_id" | jq -r '[.first_name, .position, .email] | join("|")')" 'Robert|Head of "Ops"|robert@example.com'

  # Leaving
  in_container env PGPASSWORD=mostest_password psql -q -h localhost -U mmuser mattermost_test -c \
    "UPDATE channels SET createat = 1600000000000, lastpostat = 1600000000000 WHERE id IN ('$old', '$ops') OR name = 'town-square'" >/dev/null
  call "$ALICE" POST /caches/invalidate >/dev/null
  XDG_CONFIG_HOME="$WORK/bob" expect 0 "acme/old" leave-channels --inactive 365 --dry-run
  [[ "$OUT" != *acme/ops* && "$OUT" != *town-square* && "$OUT" != *acme/dev* ]] || fail "leave-channels lists too much"
  XDG_CONFIG_HOME="$WORK/bob" expect 0 "Left 1 channel" leave-channels --inactive 365 --yes
  XDG_CONFIG_HOME="$WORK/bob" expect 0 "Left 1 channel" leave-channels --inactive 365 --include-private --yes
  XDG_CONFIG_HOME="$WORK/bob" expect 1 "not in a team" leave-team nope --yes
  XDG_CONFIG_HOME="$WORK/bob" expect 0 "Left the team acme" leave-team acme --yes
  check "bob left the team" "$(call "$BOB" GET /users/me/teams | jq length)" 0

  live_server "$dev"

  expect 0 "Logged out" logout
  check "logout revokes the session" "$(call "$ALICE" GET /users/me | jq .status_code)" 401
  XDG_CONFIG_HOME="$WORK/tok" run login "$URL" --token <<< "$BOB" >/dev/null 2>&1
  XDG_CONFIG_HOME="$WORK/tok" expect 0 "@bob" whoami
  XDG_CONFIG_HOME="$WORK/tok" expect 0 "Logged out" logout
  check "a pasted token is not revoked" "$(call "$BOB" GET /users/me | jq -r .id)" "$bob_id"
}

# as_bob CODE PATTERN ARGS...
as_bob() { XDG_CONFIG_HOME="$WORK/bob" expect "$@"; }

# Called with a channel and a message of Bob holding notes.txt.
live_extras() {
  local dev="$1" plain="$2" id pid now
  # Attachments
  echo "odd name" > "$WORK/odd {a,b} [1];é.txt"
  expect 0 "Sent to acme/dev" send dev --file "$WORK/odd {a,b} [1];é.txt" --file "$WORK/notes.txt"
  as_bob 0 "Downloaded 3 new file(s) of 3" download-files dev -o "$WORK/files"
  check "odd file name survives" "$(cat "$WORK/files/"*"_odd {a,b} [1];é.txt")" "odd name"
  as_bob 0 "Downloaded 0 new file(s) of 1" download-files dev --mine -o "$WORK/files"

  # Expiring status
  now=$(date +%s)
  as_bob 0 "Custom status set" status dnd --message Focus --for 2h
  check "dnd has an end" "$(call "$BOB" GET /users/me/status | jq --argjson n "$now" '.dnd_end_time - $n | . > 7000 and . < 7300')" true
  check "custom status has an end" "$(call "$BOB" GET /users/me | jq --argjson n "$now" '.props.customStatus | fromjson | .expires_at | fromdate - $n | . > 7000 and . < 7300')" true
  bob status online >/dev/null
  bob status clear >/dev/null

  # Saved messages, reminders, scheduled messages
  id=$(call "$BOB" GET /users/me | jq -r .id)
  call "$BOB" PUT /users/me/preferences "[{\"user_id\":\"$id\",\"category\":\"flagged_post\",\"name\":\"$plain\",\"value\":\"true\"}]" >/dev/null
  as_bob 0 "$URL/acme/pl/$plain" saved
  as_bob 0 "Reminder set for" remind "$URL/acme/pl/$plain" --in 2h
  as_bob 1 "Cannot load this message" remind abcdefghijklmnopqrstuvwxyz --in 2h
  # The preview server has no license: only the refusal can be tested.
  as_bob 1 "requires a license" schedule dev later --in 2h

  # Digest
  post "$ALICE" "$dev" "ping @bob. look" >/dev/null
  as_bob 0 "(mention)" digest
  [[ "$OUT" == *"## acme/dev"* && "$OUT" == *"  > ping @bob. look"* && "$OUT" == *"## @alice"* ]] || fail "digest misses something"
  as_bob 0 "Digest saved" digest --since 7d -o "$WORK/digest.md"

  # Watch: a mention and a keyword, not the rest
  XDG_CONFIG_HOME="$WORK/bob" "$TEST_BASH" "$ROOT/script.sh" watch --keyword DEPLOY --no-notify >"$WORK/watch.log" 2>&1 &
  pid=$!
  sleep 8
  post "$ALICE" "$dev" "hey @bob" >/dev/null
  post "$ALICE" "$dev" "time to deploy" >/dev/null
  post "$ALICE" "$dev" "not for @bobby nor @bob.smith" >/dev/null
  post "$BOB" "$dev" "my own deploy" >/dev/null
  sleep 35
  kill "$pid"
  wait "$pid" || true
  check "watch reports what it should" "$(grep -c '@alice in Dev Talk' "$WORK/watch.log")" 2
  OUT=$(cat "$WORK/watch.log")
  [[ "$OUT" == *"hey @bob"* && "$OUT" == *"time to deploy"* ]] || fail "watch"

  # Joining
  for name in proj-a proj-b solo; do
    call "$ALICE" POST /channels "{\"team_id\":\"$(call "$ALICE" GET "/channels/$dev" | jq -r .team_id)\",\"name\":\"$name\",\"display_name\":\"$name\",\"type\":\"O\"}" >/dev/null
  done
  as_bob 0 "acme/proj-b" join 'proj-*' --dry-run
  as_bob 0 "Joined 2 channel" join 'proj-*' --yes
  as_bob 0 "Joined 1 channel" join acme/solo
  as_bob 1 "Nothing to join" join solo

  # Sessions
  printf '%s\n' "$PASSWORD" | XDG_CONFIG_HOME="$WORK/bob2" run login "$URL" --user bob >/dev/null 2>&1
  id=$(bob sessions --json | jq -r 'sort_by(.create_at) | last | .id')
  as_bob 0 "$id" sessions
  as_bob 0 "No session unused" sessions --inactive 30 --yes
  as_bob 0 "Revoked 1 session" sessions --revoke "$id"
  XDG_CONFIG_HOME="$WORK/bob2" expect 1 "Session expired" whoami
  printf '%s\n' "$PASSWORD" | XDG_CONFIG_HOME="$WORK/bob2" run login "$URL" --user bob >/dev/null 2>&1
  id=$(bob sessions --json | jq -r 'sort_by(.create_at) | last | .id')
  query_mm "UPDATE sessions SET lastactivityat = 1600000000000 WHERE id = '$id'"
  as_bob 0 "Dry run: 1 session" sessions --inactive 30 --dry-run
  as_bob 0 "Revoked 1 session" sessions --inactive 30 --yes
  XDG_CONFIG_HOME="$WORK/bob2" expect 1 "Session expired" whoami
  as_bob 0 "@bob" whoami
}

query_mm() { in_container env PGPASSWORD=mostest_password psql -qAt -h localhost -U mmuser mattermost_test -c "$1"; }

# The server commands run inside the container, as they would on a real server.
live_server() {
  local dev="$1" file_id gone shared gone_path shared_path
  in_container sh -c 'command -v jq curl >/dev/null || { apt-get update && apt-get install -y jq curl; }' >/dev/null 2>&1
  docker cp -q script.sh "$CONTAINER:/tmp/mmh"
  in_container mkdir -p /tmp/out

  upload() { curl -sS -H "Authorization: Bearer $ALICE" -F "channel_id=$dev" -F "files=@$1" "$URL/api/v4/files" | jq -r '.file_infos[0].id'; }
  query() { in_container env PGPASSWORD=mostest_password psql -qAt -h localhost -U mmuser mattermost_test -c "$1"; }
  echo gone > "$WORK/gone.txt"
  echo shared > "$WORK/shared.txt"
  file_id=$(upload "$WORK/gone.txt")
  gone=$(call "$ALICE" POST /posts "{\"channel_id\":\"$dev\",\"message\":\"purge me\",\"file_ids\":[\"$file_id\"]}" | jq -r .id)
  gone_path=$(query "SELECT path FROM fileinfo WHERE id = '$file_id'")
  file_id=$(upload "$WORK/shared.txt")
  shared=$(call "$ALICE" POST /posts "{\"channel_id\":\"$dev\",\"message\":\"purge me too\",\"file_ids\":[\"$file_id\"]}" | jq -r .id)
  shared_path=$(query "SELECT path FROM fileinfo WHERE id = '$file_id'")
  call "$ALICE" DELETE "/posts/$gone" >/dev/null
  call "$ALICE" DELETE "/posts/$shared" >/dev/null
  sleep 2
  query "UPDATE posts SET deleteat = 1600000000000 WHERE id IN ('$gone', '$shared');
    UPDATE fileinfo SET deleteat = 1600000000000 WHERE postid IN ('$gone', '$shared');
    CREATE TEMP TABLE copy AS SELECT * FROM fileinfo WHERE id = '$file_id';
    UPDATE copy SET id = 'copycopycopycopycopycopyco', deleteat = 0;
    INSERT INTO fileinfo SELECT * FROM copy;"

  # expect_server CODE PATTERN ARGS...
  expect_server() {
    local code="$1" pattern="$2" actual=0
    shift 2
    OUT=$(in_container bash /tmp/mmh "$1" --server-dir /mm/mattermost --data-dir /mm/mattermost-data --output /tmp/out "${@:2}" 2>&1) || actual=$?
    [[ "$actual" == "$code" && "$OUT" == *"$pattern"* ]] || fail "$* (exit $actual)"
    pass "$* -> $code"
  }
  expect_server 0 "Backup saved" server-backup --full
  in_container sh -c 'cd /tmp/out/mattermost-server-*[0-9] && pg_restore -l database.dump | grep -q "TABLE DATA public posts" && tar -tzf server.tar.gz | grep -q bin/mattermost && test -s config.json'
  OUT=$(in_container sh -c 'tar -tzf /tmp/out/mattermost-server-*/data.tar.gz')
  [[ "$OUT" == *"$gone_path"* ]] || fail "the backup misses an uploaded file"
  pass "the backup holds the database, files, config and server"

  expect_server 0 "Deleted posts to purge:  2" server-cleanup --older-than 30 --dry-run
  [[ "$OUT" == *"Files to set aside:      1 "* ]] || fail "shared file is counted"
  check "dry run purges nothing" "$(query "SELECT count(*) FROM posts WHERE id = '$gone'")" 1
  in_container mkdir -p /tmp/empty
  expect_server 1 "wrong directory" server-cleanup --older-than 30 --yes --data-dir /tmp/empty
  expect_server 0 "Moved 1 file(s)" server-cleanup --older-than 30 --yes
  check "deleted posts are purged" "$(query "SELECT count(*) FROM posts WHERE id IN ('$gone', '$shared')")" 0
  check "recently deleted posts stay" "$(query "SELECT count(*) > 0 FROM posts WHERE deleteat > 0")" t
  check "the purged file is set aside" "$(in_container sh -c "cat /tmp/out/mattermost-purged-*/'$gone_path'")" gone
  check "the shared file stays" "$(in_container cat "/mm/mattermost-data/$shared_path")" shared
}

if [[ "${1:-}" == live ]]; then
  live "${2:?usage: ./test.sh live CONTAINER}"
else
  offline
  simulated
fi
echo "$COUNT checks passed"
