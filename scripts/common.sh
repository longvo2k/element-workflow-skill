#!/usr/bin/env bash
# Shared helpers for the element-workflow scripts.
#
# Element is per person, not per project, so settings live in one place:
#   ~/.config/element-workflow/config.json   homeserver, user_id, device_id (no secrets)
#   macOS Keychain, service "element-workflow" the access token
# MATRIX_HOMESERVER / MATRIX_ACCESS_TOKEN in the environment override both.

set -euo pipefail

SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CFG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/element-workflow"
CFG="$CFG_DIR/config.json"
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/element-workflow"
KEYCHAIN_SERVICE="element-workflow"

die() { echo "error: $*" >&2; exit 1; }
warn() { echo "warning: $*" >&2; }
need() { command -v "$1" >/dev/null 2>&1 || die "'$1' is not installed. $2"; }

need jq "Install it with: brew install jq"
need curl ""

cfg_get() { [[ -f "$CFG" ]] && jq -r "$1 // empty" "$CFG" || true; }

homeserver() {
  local hs="${MATRIX_HOMESERVER:-$(cfg_get .homeserver)}"
  [[ -n "$hs" ]] || die "no homeserver set. Run: element.sh login --homeserver https://matrix.example.com"
  echo "${hs%/}"
}

my_user_id() { cfg_get .user_id; }

token() {
  if [[ -n "${MATRIX_ACCESS_TOKEN:-}" ]]; then echo "$MATRIX_ACCESS_TOKEN"; return; fi
  local uid; uid="$(my_user_id)"
  [[ -n "$uid" ]] || die "not logged in. Run: element.sh login"
  security find-generic-password -s "$KEYCHAIN_SERVICE" -a "$uid" -w 2>/dev/null \
    || die "no token in the Keychain for $uid. Run: element.sh login"
}

urlencode() { jq -rn --arg v "$1" '$v | @uri'; }

# New transaction id. Matrix drops a repeated (token, txn id) pair, so a
# send retried with the SAME id can never post twice.
txn_id() { echo "ew$(date +%s)$RANDOM$RANDOM"; }

# api METHOD PATH [JSON_BODY]
# PATH starts with /_matrix/... Prints the response body. On an HTTP error it
# prints the Matrix errcode/error and exits 1. Waits and retries on 429.
api() {
  local method="$1" path="$2" body="${3:-}" hs tok out code tries=0
  hs="$(homeserver)"; tok="$(token)"
  while :; do
    local args=(-sS -X "$method" -w $'\n%{http_code}')
    if [[ -n "$body" ]]; then args+=(-H "Content-Type: application/json" --data-binary "$body"); fi
    # Token goes in through a file descriptor, never on the command line (where `ps` would show it).
    out="$(curl "${args[@]}" --header @<(printf 'Authorization: Bearer %s' "$tok") "$hs$path")" || die "could not reach $hs"
    code="${out##*$'\n'}"; out="${out%$'\n'*}"
    if [[ "$code" == 429 && $tries -lt 3 ]]; then
      local ms; ms="$(jq -r '.retry_after_ms // 2000' <<<"$out" 2>/dev/null || echo 2000)"
      sleep "$(awk -v m="$ms" 'BEGIN { printf "%.1f", m / 1000 }')"
      tries=$((tries + 1)); continue
    fi
    break
  done
  if [[ "$code" -ge 400 ]]; then
    local msg; msg="$(jq -r '"\(.errcode // "error"): \(.error // "")"' <<<"$out" 2>/dev/null || echo "$out")"
    [[ "$code" == 401 ]] && msg="$msg (token expired or revoked: run element.sh login)"
    die "$method ${path%%\?*} -> HTTP $code $msg"
  fi
  printf '%s' "$out"
}

# Upload a file to the media repo, print its mxc:// URI.
upload_media() {
  local file="$1" mime="$2" hs tok name out code
  hs="$(homeserver)"; tok="$(token)"; name="$(basename "$file")"
  out="$(curl -sS -X POST -w $'\n%{http_code}' --header @<(printf 'Authorization: Bearer %s' "$tok") \
    -H "Content-Type: $mime" --data-binary @"$file" \
    "$hs/_matrix/media/v3/upload?filename=$(urlencode "$name")")" || die "upload failed"
  code="${out##*$'\n'}"; out="${out%$'\n'*}"
  [[ "$code" -lt 400 ]] || die "upload -> HTTP $code $(jq -r '.error // empty' <<<"$out" 2>/dev/null)"
  jq -r .content_uri <<<"$out"
}

# ---------- Rooms ----------

ROOMS_CACHE="$CACHE_DIR/rooms.json"
ROOMS_TTL=600  # seconds

# All joined rooms as a JSON array, from one /sync with a tight filter.
# Each: {id, name, alias, dm, encrypted, unread, mentions, last_ts}
fetch_rooms() {
  local filter sync me direct
  me="$(my_user_id)"
  filter='{"presence":{"types":[]},"account_data":{"types":["m.direct"]},
    "room":{"timeline":{"limit":1},"ephemeral":{"types":[]},"account_data":{"types":[]},
    "state":{"types":["m.room.name","m.room.canonical_alias","m.room.encryption"],"lazy_load_members":true}}}'
  sync="$(api GET "/_matrix/client/v3/sync?timeout=0&filter=$(urlencode "$(jq -c . <<<"$filter")")")"
  # Names for unnamed rooms (DMs) come from their "heroes"; look those up once.
  local heroes names='{}'
  heroes="$(jq -r '.rooms.join // {} | to_entries[]
      | select(([.value.state.events[]?, .value.timeline.events[]?] | map(select(.type == "m.room.name" and (.content.name // "") != "")) | length) == 0)
      | .value.summary["m.heroes"][]?' <<<"$sync" | sort -u)"
  if [[ -n "$heroes" ]]; then
    # Look the names up 8 at a time; one request each, so this is the slow part.
    local tmp hs tok; tmp="$(mktemp -d)"; hs="$(homeserver)"; tok="$(token)"
    export -f urlencode
    printf '%s\n' "$heroes" | HS="$hs" TOK="$tok" OUT="$tmp" xargs -P 8 -I{} bash -c '
      u="$1"; dn="$(curl -sS -m 15 --header @<(printf "Authorization: Bearer %s" "$TOK") \
        "$HS/_matrix/client/v3/profile/$(urlencode "$u")/displayname" 2>/dev/null | jq -r ".displayname // empty" 2>/dev/null)"
      jq -cn --arg u "$u" --arg d "${dn:-$u}" "{(\$u): \$d}" > "$OUT/$(printf %s "$u" | shasum | cut -c1-16)"
    ' _ {}
    names="$(cat "$tmp"/* 2>/dev/null | jq -s 'add // {}')"
    rm -rf "$tmp"
  fi
  jq --argjson names "$names" --arg me "$me" '
    (.account_data.events // [] | map(select(.type == "m.direct")) | .[0].content // {}) as $direct
    | ([$direct[]?[]?]) as $dm_ids
    | [ .rooms.join // {} | to_entries[] | .key as $id | .value as $r
        | ([$r.state.events[]?, $r.timeline.events[]?]) as $st
        | ($st | map(select(.type == "m.room.name")) | last | .content.name // "") as $nm
        | ($st | map(select(.type == "m.room.canonical_alias")) | last | .content.alias // "") as $al
        | {
            id: $id,
            name: (if $nm != "" then $nm
                   elif ($r.summary["m.heroes"] // []) | length > 0
                     then ($r.summary["m.heroes"] | map($names[.] // .) | join(", "))
                   elif $al != "" then $al else $id end),
            alias: $al,
            dm: ($dm_ids | index($id) != null),
            encrypted: ($st | any(.type == "m.room.encryption")),
            unread: ($r.unread_notifications.notification_count // 0),
            mentions: ($r.unread_notifications.highlight_count // 0),
            last_ts: ($r.timeline.events | last | .origin_server_ts // 0)
          } ]
    | sort_by(-.last_ts)' <<<"$sync"
}

# rooms_json [--fresh] -> cached room list
rooms_json() {
  mkdir -p "$CACHE_DIR"
  local age=999999
  [[ -f "$ROOMS_CACHE" ]] && age=$(( $(date +%s) - $(stat -f %m "$ROOMS_CACHE") ))
  if [[ "${1:-}" == "--fresh" || $age -gt $ROOMS_TTL ]]; then
    fetch_rooms > "$ROOMS_CACHE.tmp" && mv "$ROOMS_CACHE.tmp" "$ROOMS_CACHE"
  fi
  cat "$ROOMS_CACHE"
}

# resolve_room REF -> room id
# REF: !roomid, #alias:server, @user:server (their DM), or part of a room name.
resolve_room() {
  local ref="$1" rooms matches n
  case "$ref" in
    '!'*) echo "$ref"; return ;;
    '#'*) api GET "/_matrix/client/v3/directory/room/$(urlencode "$ref")" | jq -r .room_id; return ;;
    '@'*)
      local id
      id="$(api GET "/_matrix/client/v3/user/$(urlencode "$(my_user_id)")/account_data/m.direct" 2>/dev/null \
        | jq -r --arg u "$ref" '.[$u] // [] | .[0] // empty')"
      [[ -n "$id" ]] || die "no direct-message room with $ref yet. Start one in Element first."
      echo "$id"; return ;;
  esac
  rooms="$(rooms_json)"
  matches="$(jq -c --arg q "$ref" '[.[] | select(.name | ascii_downcase | contains($q | ascii_downcase))]' <<<"$rooms")"
  # An exact name match wins over partial ones.
  local exact; exact="$(jq -c --arg q "$ref" '[.[] | select((.name | ascii_downcase) == ($q | ascii_downcase))]' <<<"$matches")"
  [[ "$(jq length <<<"$exact")" -ge 1 ]] && matches="$exact"
  n="$(jq length <<<"$matches")"
  if [[ "$n" -eq 0 ]]; then die "no joined room matches \"$ref\" (rooms are cached for 10 min: try element.sh rooms --fresh)"; fi
  if [[ "$n" -gt 1 ]]; then
    echo "error: \"$ref\" matches $n rooms; use one of these ids:" >&2
    jq -r '.[] | "  \(.id)  \(.name)\(if .dm then "  (DM)" else "" end)"' <<<"$matches" >&2
    exit 1
  fi
  jq -r '.[0].id' <<<"$matches"
}

room_name() { rooms_json | jq -r --arg id "$1" '(.[] | select(.id == $id) | .name) // $id'; }

# True if the room has encryption turned on. Runs in a subshell: a 404 (no
# encryption event) makes `api` exit, which must not end the caller.
room_encrypted() {
  ( api GET "/_matrix/client/v3/rooms/$(urlencode "$1")/state/m.room.encryption" ) >/dev/null 2>&1
}

# ---------- Formatting ----------

# jq program: turn events (+ a {user_id: displayname} map in $names) into readable lines.
FORMAT_EVENTS='
  def who: ($names[.sender] // (.sender | sub("^@"; "") | sub(":.*$"; "")));
  def when: (.origin_server_ts / 1000 | localtime | strftime("%Y-%m-%d %H:%M"));
  def strip_reply_fallback: if test("^> ") then (split("\n\n") | .[1:] | join("\n\n")) else . end;
  def rel: (.content["m.relates_to"] // {});
  def tags:
    [ (if rel.rel_type == "m.thread" then "thread:\(rel.event_id)" else empty end),
      (if (rel["m.in_reply_to"].event_id // null) and (rel.is_falling_back != true)
         then "reply-to:\(rel["m.in_reply_to"].event_id)" else empty end) ]
    | if length > 0 then "  [" + join(" ") + "]" else "" end;
  def body:
    if .unsigned.redacted_because or (.content == {}) then "(deleted)"
    elif .type == "m.reaction" then "reacted \(rel.key) to \(rel.event_id)"
    elif .type == "m.room.message" then
      (if rel.rel_type == "m.replace" then "(edited \(rel.event_id)) " + (.content["m.new_content"].body // .content.body // "")
       else
         (.content.msgtype // "") as $t
         | if $t == "m.image" or $t == "m.file" or $t == "m.video" or $t == "m.audio"
             then "[\($t | sub("^m."; "")): \(.content.body // "file")] \(.content.url // "")"
           elif $t == "m.emote" then "* " + (.content.body // "")
           else (.content.body // "" | strip_reply_fallback) end
       end)
    elif .type == "m.room.member" then "\(.content.membership // "") \(.state_key // "")"
    else "(\(.type))" end;
  .[] | select(.type == "m.room.message" or ($all and (.type == "m.reaction" or .type == "m.room.member")))
  | "\(when)  \(who)  \(.event_id)\(tags)\n    \(body | gsub("\n"; "\n    "))"
'
