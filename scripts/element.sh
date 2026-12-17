#!/usr/bin/env bash
# Element (Matrix) from the terminal.
#
# Setup
#   element.sh login [--homeserver URL]    Sign in through your browser (SSO); token goes to the Keychain
#   element.sh logout                      End this session and delete the token
#   element.sh whoami                      Who the token belongs to
#   element.sh doctor                      Check tools, login and the homeserver
#
# Read (ROOM = room name or part of it, !room-id, #alias:server, or @user:server for a DM)
#   element.sh rooms [--fresh] [--unread] [--dm] [TEXT]   Joined rooms, most recent first
#   element.sh unread                      Rooms with unread messages / mentions
#   element.sh read ROOM [-n N] [--unread] [--all] [--json]
#                                          Last N messages (default 20); --unread = as many as are unread
#   element.sh thread ROOM ROOT_EVENT_ID   A thread: root message and its replies
#   element.sh event ROOM EVENT_ID [--json]
#   element.sh search TEXT [--room ROOM] [-n N]
#   element.sh members ROOM
#   element.sh download MXC_URI [OUT_PATH]  Save a file or image from a message
#
# Write (always confirm with the user first)
#   element.sh send ROOM TEXT|--file F [--reply EVENT_ID] [--thread ROOT_ID] [--mention @user:server]...
#   element.sh edit ROOM EVENT_ID TEXT     Edit one of your own messages
#   element.sh react ROOM EVENT_ID EMOJI
#   element.sh delete ROOM EVENT_ID [REASON]   Remove (redact) a message
#   element.sh upload ROOM FILE [--thread ROOT_ID]   Send a file or image
#   element.sh mark-read ROOM              Mark everything in the room as read
#   element.sh join ROOM_ID|#alias    element.sh leave ROOM    element.sh invite ROOM @user:server
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 1; }
cmd="${1:-}"; [[ -n "$cmd" ]] || usage; shift

enc() { urlencode "$1"; }

# {user_id: displayname} for the senders in a /messages-style response (.state member events)
names_from_state() { jq '[.state[]? | select(.type == "m.room.member") | {(.state_key): (.content.displayname // .state_key)}] | add // {}'; }

refuse_if_encrypted() {
  if room_encrypted "$1"; then
    die "\"$(room_name "$1")\" is end-to-end encrypted; this skill can't read or send there. Use the Element app."
  fi
}

# Send any event content to a room; print the new event id.
send_event() {
  local room="$1" type="$2" content="$3"
  api PUT "/_matrix/client/v3/rooms/$(enc "$room")/send/$type/$(txn_id)" "$content" | jq -r .event_id
}

case "$cmd" in
  # ---------------- setup ----------------
  login)
    hs="${MATRIX_HOMESERVER:-$(cfg_get .homeserver)}"
    while [[ $# -gt 0 ]]; do case "$1" in --homeserver) hs="$2"; shift 2 ;; *) die "unknown option $1" ;; esac; done
    [[ -n "$hs" ]] || die "pass --homeserver https://matrix.example.com"
    hs="${hs%/}"
    need python3 ""
    flows="$(curl -sS "$hs/_matrix/client/v3/login")" || die "could not reach $hs"
    jq -e '.flows | any(.type == "m.login.sso")' <<<"$flows" >/dev/null \
      || die "$hs does not offer SSO login; set MATRIX_ACCESS_TOKEN instead (Element > Settings > Help & About > Access token)"
    port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
    url="$hs/_matrix/client/v3/login/sso/redirect?redirectUrl=$(enc "http://127.0.0.1:$port/callback")"
    echo "Opening your browser to sign in to $hs ..."
    echo "If it does not open, visit: $url"
    open "$url" 2>/dev/null || true
    login_token="$(python3 - "$port" <<'PY'
import sys, http.server, urllib.parse
port = int(sys.argv[1]); got = {}
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        q = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
        if "loginToken" not in q:
            self.send_response(404); self.end_headers(); return
        got["t"] = q["loginToken"][0]
        self.send_response(200); self.send_header("Content-Type", "text/html; charset=utf-8"); self.end_headers()
        self.wfile.write("<p>Signed in. You can close this tab and go back to the terminal.</p>".encode())
    def log_message(self, *a): pass
import time
srv = http.server.HTTPServer(("127.0.0.1", port), H); srv.timeout = 5
deadline = time.time() + 300  # give up after 5 minutes
while "t" not in got and time.time() < deadline:
    srv.handle_request()
if "t" not in got:
    sys.exit("timed out waiting for the browser sign-in")
print(got["t"])
PY
)" || die "sign-in did not finish"
    resp="$(curl -sS -X POST -H "Content-Type: application/json" "$hs/_matrix/client/v3/login" \
      --data-binary "$(jq -cn --arg t "$login_token" '{type: "m.login.token", token: $t, initial_device_display_name: "Claude Code (element-workflow)"}')")"
    access="$(jq -r '.access_token // empty' <<<"$resp")"
    [[ -n "$access" ]] || die "login failed: $(jq -r '.error // .' <<<"$resp")"
    uid="$(jq -r .user_id <<<"$resp")"; dev="$(jq -r .device_id <<<"$resp")"
    mkdir -p "$CFG_DIR"
    jq -n --arg hs "$hs" --arg u "$uid" --arg d "$dev" '{homeserver: $hs, user_id: $u, device_id: $d}' > "$CFG"
    security add-generic-password -U -s "$KEYCHAIN_SERVICE" -a "$uid" -w "$access" \
      -l "element-workflow ($uid)" >/dev/null
    rm -f "$ROOMS_CACHE"
    echo "Signed in as $uid (device $dev). Token stored in the macOS Keychain."
    ;;

  logout)
    uid="$(my_user_id)"
    api POST "/_matrix/client/v3/logout" '{}' >/dev/null || true
    [[ -n "$uid" ]] && security delete-generic-password -s "$KEYCHAIN_SERVICE" -a "$uid" >/dev/null 2>&1 || true
    rm -f "$ROOMS_CACHE"
    echo "Logged out${uid:+ $uid}; token removed from the Keychain."
    ;;

  whoami)
    api GET "/_matrix/client/v3/account/whoami" | jq -r '"\(.user_id)  device \(.device_id // "?")"'
    ;;

  doctor)
    pass() { echo "  ok    $*"; }; fail() { echo "  FAIL  $*"; bad=1; }; bad=0
    for t in jq curl python3 security; do command -v "$t" >/dev/null && pass "$t" || fail "$t not installed"; done
    hs="${MATRIX_HOMESERVER:-$(cfg_get .homeserver)}"
    [[ -n "$hs" ]] && pass "homeserver $hs" || fail "no homeserver (run: element.sh login --homeserver URL)"
    if [[ -n "$hs" ]] && curl -sSf -m 15 "${hs%/}/_matrix/client/versions" >/dev/null; then pass "homeserver reachable"; else fail "homeserver not reachable"; fi
    if me="$(api GET /_matrix/client/v3/account/whoami 2>&1)"; then pass "token works: $(jq -r .user_id <<<"$me")"; else fail "${me#error: }"; fi
    exit $bad
    ;;

  # ---------------- read ----------------
  rooms)
    fresh=""; unread=""; dm=""; q=""
    while [[ $# -gt 0 ]]; do case "$1" in
      --fresh) fresh=--fresh; shift ;; --unread) unread=1; shift ;; --dm) dm=1; shift ;; *) q="$1"; shift ;;
    esac; done
    rooms_json $fresh | jq -r --arg q "$q" --arg u "$unread" --arg dm "$dm" '
      .[] | select(($q == "") or (.name | ascii_downcase | contains($q | ascii_downcase)))
      | select(($u == "") or .unread > 0) | select(($dm == "") or .dm)
      | [ (if .last_ts > 0 then (.last_ts / 1000 | localtime | strftime("%m-%d %H:%M")) else "-" end),
          (if .unread > 0 then "\(.unread) new" + (if .mentions > 0 then " @\(.mentions)" else "" end) else "-" end),
          .name + (if .dm then " (DM)" else "" end) + (if .encrypted then " [encrypted]" else "" end),
          .id ] | @tsv' | column -t -s $'\t'
    ;;

  unread)
    rooms_json --fresh | jq -r '
      [.[] | select(.unread > 0)] | if length == 0 then "Nothing unread." else
      (sort_by(-.mentions, -.last_ts)[]
        | "\(.unread) new\(if .mentions > 0 then ", \(.mentions) mention(s)" else "" end)\t\(.name)\(if .dm then " (DM)" else "" end)\t\(.id)")
      end' | column -t -s $'\t'
    ;;

  read)
    [[ $# -ge 1 ]] || usage
    room="$(resolve_room "$1")"; shift
    n=20; all=false; json=""; only_unread=""
    while [[ $# -gt 0 ]]; do case "$1" in
      -n) n="$2"; shift 2 ;; --all) all=true; shift ;; --json) json=1; shift ;; --unread) only_unread=1; shift ;; *) die "unknown option $1" ;;
    esac; done
    refuse_if_encrypted "$room"
    if [[ -n "$only_unread" ]]; then
      n="$(rooms_json --fresh | jq -r --arg id "$room" '(.[] | select(.id == $id) | .unread) // 0')"
      [[ "$n" -gt 0 ]] || { echo "Nothing unread in $(room_name "$room")."; exit 0; }
      [[ "$n" -gt 100 ]] && { warn "$n unread; showing the latest 100"; n=100; }
    fi
    filter='{"lazy_load_members":true}'
    # Fetch more than asked, since reactions/state are dropped from the plain view.
    limit=$n; [[ "$all" == false ]] && limit=$(( n * 2 + 10 ))
    resp="$(api GET "/_matrix/client/v3/rooms/$(enc "$room")/messages?dir=b&limit=$limit&filter=$(enc "$filter")")"
    if [[ -n "$json" ]]; then jq '.chunk | reverse' <<<"$resp"; exit 0; fi
    names="$(names_from_state <<<"$resp")"
    echo "== $(room_name "$room")"
    jq -r --argjson names "$names" --argjson all "$all" --argjson n "$n" \
      "(.chunk | map(select(.type == \"m.room.message\" or \$all)) | .[:\$n] | reverse) | $FORMAT_EVENTS" <<<"$resp"
    ;;

  thread)
    [[ $# -ge 2 ]] || usage
    room="$(resolve_room "$1")"; root="$2"
    refuse_if_encrypted "$room"
    rootev="$(api GET "/_matrix/client/v3/rooms/$(enc "$room")/event/$(enc "$root")")"
    rel="$(api GET "/_matrix/client/v1/rooms/$(enc "$room")/relations/$(enc "$root")/m.thread?limit=100&dir=f")"
    members="$(api GET "/_matrix/client/v3/rooms/$(enc "$room")/joined_members" | jq '.joined | with_entries(.value = (.value.display_name // .key))')"
    echo "== thread in $(room_name "$room")"
    jq -r -s --argjson names "$members" --argjson all false "([.[0]] + .[1].chunk) | $FORMAT_EVENTS" <(echo "$rootev") <(echo "$rel")
    ;;

  event)
    [[ $# -ge 2 ]] || usage
    room="$(resolve_room "$1")"
    ev="$(api GET "/_matrix/client/v3/rooms/$(enc "$room")/event/$(enc "$2")")"
    if [[ "${3:-}" == "--json" ]]; then jq . <<<"$ev"; else
      jq -r --argjson names '{}' --argjson all true "[.] | $FORMAT_EVENTS" <<<"$ev"; fi
    ;;

  search)
    [[ $# -ge 1 ]] || usage
    term="$1"; shift; room=""; n=20
    while [[ $# -gt 0 ]]; do case "$1" in
      --room) room="$(resolve_room "$2")"; shift 2 ;; -n) n="$2"; shift 2 ;; *) die "unknown option $1" ;;
    esac; done
    body="$(jq -cn --arg t "$term" --arg r "$room" '{search_categories: {room_events: {
      search_term: $t, order_by: "recent",
      event_context: {before_limit: 0, after_limit: 0, include_profile: true},
      filter: (if $r != "" then {rooms: [$r]} else {} end)}}}')"
    resp="$(api POST "/_matrix/client/v3/search" "$body")"
    rooms="$(rooms_json)"
    jq -r --argjson rooms "$rooms" --argjson n "$n" '
      ($rooms | map({(.id): .name}) | add // {}) as $rn
      | .search_categories.room_events as $re
      | "\($re.count // 0) result(s); encrypted rooms are not searchable",
        ($re.results[:$n][]
          | (.context.profile_info // {}) as $p | .result
          | "\(.origin_server_ts / 1000 | localtime | strftime("%Y-%m-%d %H:%M"))  \($rn[.room_id] // .room_id)  \($p[.sender].displayname // .sender)  \(.event_id)\n    \(.content.body // "" | gsub("\n"; "\n    "))")' <<<"$resp"
    ;;

  members)
    [[ $# -ge 1 ]] || usage
    room="$(resolve_room "$1")"
    api GET "/_matrix/client/v3/rooms/$(enc "$room")/joined_members" \
      | jq -r '.joined | to_entries[] | "\(.value.display_name // "-")\t\(.key)"' | sort | column -t -s $'\t'
    ;;

  download)
    [[ $# -ge 1 ]] || usage
    mxc="$1"; [[ "$mxc" == mxc://* ]] || die "expected an mxc:// URI (shown after [image: ...] or [file: ...] in read)"
    path="${mxc#mxc://}"; out="${2:-.element-downloads/${path##*/}}"
    mkdir -p "$(dirname "$out")"
    hs="$(homeserver)"; tok="$(token)"
    code="$(curl -sS -L -o "$out" -w '%{http_code}' --header @<(printf 'Authorization: Bearer %s' "$tok") \
      "$hs/_matrix/client/v1/media/download/$path")"
    if [[ "$code" -ge 400 ]]; then
      code="$(curl -sS -L -o "$out" -w '%{http_code}' "$hs/_matrix/media/v3/download/$path")"
    fi
    [[ "$code" -lt 400 ]] || { rm -f "$out"; die "download failed (HTTP $code)"; }
    echo "Saved $out ($(wc -c <"$out" | tr -d ' ') bytes)"
    ;;

  # ---------------- write ----------------
  send)
    [[ $# -ge 2 ]] || usage
    room="$(resolve_room "$1")"; shift
    text=""; reply=""; thread=""; mentions=()
    while [[ $# -gt 0 ]]; do case "$1" in
      --file) text="$(cat "$2")"; shift 2 ;;
      --reply) reply="$2"; shift 2 ;;
      --thread) thread="$2"; shift 2 ;;
      --mention) mentions+=("$2"); shift 2 ;;
      *) text="$1"; shift ;;
    esac; done
    [[ -n "$text" ]] || die "nothing to send"
    refuse_if_encrypted "$room"
    # A reply to a message that sits in a thread stays in that thread.
    if [[ -n "$reply" && -z "$thread" ]]; then
      thread="$(api GET "/_matrix/client/v3/rooms/$(enc "$room")/event/$(enc "$reply")" \
        | jq -r 'if .content["m.relates_to"].rel_type == "m.thread" then .content["m.relates_to"].event_id else empty end')"
    fi
    m_json="$(printf '%s\n' "${mentions[@]+"${mentions[@]}"}" | jq -R . | jq -sc 'map(select(. != ""))')"
    content="$(jq -cn --arg b "$text" --arg r "$reply" --arg t "$thread" --argjson m "$m_json" '
      {msgtype: "m.text", body: $b}
      + (if ($m | length) > 0 then {"m.mentions": {user_ids: $m}} else {} end)
      + (if $t != "" then {"m.relates_to": {rel_type: "m.thread", event_id: $t,
            is_falling_back: ($r == ""), "m.in_reply_to": {event_id: (if $r != "" then $r else $t end)}}}
         elif $r != "" then {"m.relates_to": {"m.in_reply_to": {event_id: $r}}}
         else {} end)')"
    eid="$(send_event "$room" m.room.message "$content")"
    echo "Sent to $(room_name "$room"): $eid"
    ;;

  edit)
    [[ $# -ge 3 ]] || usage
    room="$(resolve_room "$1")"; eid="$2"; text="$3"
    orig="$(api GET "/_matrix/client/v3/rooms/$(enc "$room")/event/$(enc "$eid")")"
    [[ "$(jq -r .sender <<<"$orig")" == "$(my_user_id)" ]] || die "you can only edit your own messages"
    content="$(jq -cn --arg b "$text" --arg e "$eid" '{msgtype: "m.text", body: ("* " + $b),
      "m.new_content": {msgtype: "m.text", body: $b}, "m.relates_to": {rel_type: "m.replace", event_id: $e}}')"
    echo "Edited: $(send_event "$room" m.room.message "$content")"
    ;;

  react)
    [[ $# -ge 3 ]] || usage
    room="$(resolve_room "$1")"
    content="$(jq -cn --arg e "$2" --arg k "$3" '{"m.relates_to": {rel_type: "m.annotation", event_id: $e, key: $k}}')"
    echo "Reacted: $(send_event "$room" m.reaction "$content")"
    ;;

  delete)
    [[ $# -ge 2 ]] || usage
    room="$(resolve_room "$1")"; eid="$2"; reason="${3:-}"
    body="$(jq -cn --arg r "$reason" 'if $r != "" then {reason: $r} else {} end')"
    api PUT "/_matrix/client/v3/rooms/$(enc "$room")/redact/$(enc "$eid")/$(txn_id)" "$body" >/dev/null
    echo "Deleted $eid"
    ;;

  upload)
    [[ $# -ge 2 ]] || usage
    room="$(resolve_room "$1")"; file="$2"; shift 2; thread=""
    [[ "${1:-}" == "--thread" ]] && thread="$2"
    [[ -f "$file" ]] || die "no such file: $file"
    refuse_if_encrypted "$room"
    mime="$(file --mime-type -b "$file")"; size="$(wc -c <"$file" | tr -d ' ')"
    mxc="$(upload_media "$file" "$mime")"
    msgtype=m.file; case "$mime" in image/*) msgtype=m.image ;; video/*) msgtype=m.video ;; audio/*) msgtype=m.audio ;; esac
    content="$(jq -cn --arg t "$msgtype" --arg n "$(basename "$file")" --arg u "$mxc" --arg m "$mime" --argjson s "$size" --arg th "$thread" '
      {msgtype: $t, body: $n, url: $u, info: {mimetype: $m, size: $s}}
      + (if $th != "" then {"m.relates_to": {rel_type: "m.thread", event_id: $th, is_falling_back: true, "m.in_reply_to": {event_id: $th}}} else {} end)')"
    echo "Uploaded to $(room_name "$room"): $(send_event "$room" m.room.message "$content")"
    ;;

  mark-read)
    [[ $# -ge 1 ]] || usage
    room="$(resolve_room "$1")"
    last="$(api GET "/_matrix/client/v3/rooms/$(enc "$room")/messages?dir=b&limit=1" | jq -r '.chunk[0].event_id // empty')"
    [[ -n "$last" ]] || die "room has no messages"
    api POST "/_matrix/client/v3/rooms/$(enc "$room")/read_markers" \
      "$(jq -cn --arg e "$last" '{"m.fully_read": $e, "m.read": $e}')" >/dev/null
    rm -f "$ROOMS_CACHE"
    echo "Marked $(room_name "$room") as read."
    ;;

  join)
    [[ $# -ge 1 ]] || usage
    api POST "/_matrix/client/v3/join/$(enc "$1")" '{}' | jq -r '"Joined \(.room_id)"'; rm -f "$ROOMS_CACHE"
    ;;

  leave)
    [[ $# -ge 1 ]] || usage
    room="$(resolve_room "$1")"; name="$(room_name "$room")"
    api POST "/_matrix/client/v3/rooms/$(enc "$room")/leave" '{}' >/dev/null; rm -f "$ROOMS_CACHE"
    echo "Left $name"
    ;;

  invite)
    [[ $# -ge 2 ]] || usage
    room="$(resolve_room "$1")"
    api POST "/_matrix/client/v3/rooms/$(enc "$room")/invite" "$(jq -cn --arg u "$2" '{user_id: $u}')" >/dev/null
    echo "Invited $2 to $(room_name "$room")"
    ;;

  *) usage ;;
esac
