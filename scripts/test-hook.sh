#!/bin/sh
# Tests for hook.sh state transitions. Run: ./test-hook.sh
set -u
here=$(cd "$(dirname "$0")" && pwd)
hook="$here/hook.sh"
SESSION_DOTS_DIR=$(mktemp -d)
export SESSION_DOTS_DIR
trap 'rm -rf "$SESSION_DOTS_DIR"' EXIT
fail=0

ev() { printf '{"session_id":"%s","hook_event_name":"x","cwd":"/tmp"}' "$2" | "$hook" "$1"; }
count() { ls "$SESSION_DOTS_DIR" | wc -l | tr -d ' '; }
check() { # name expected actual
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected '$2', got '$3'"; fail=1; fi
}

ev idle a;          check 'Stop marks session idle'                1 "$(count)"
ev idle b;          check 'second idle session is counted'         2 "$(count)"
ev working a;       check 'prompt on one session keeps the other'  1 "$(count)"
check 'remaining idle session is b' b "$(ls "$SESSION_DOTS_DIR")"
ev idle b;          check 'repeated Stop is idempotent'            1 "$(count)"
ev end b;           check 'SessionEnd removes the session'         0 "$(count)"
ev working zzz;     check 'working on unknown session is a no-op'  0 "$(count)"

printf '{"session_id": "spaced-1", "x": 1}' | "$hook" idle
check 'session_id with spaces after colon is parsed' spaced-1 "$(ls "$SESSION_DOTS_DIR")"
"$hook" end < /dev/null; check 'missing session_id exits cleanly' 0 $?
printf '{"session_id":"../evil"}' | "$hook" idle
check 'path traversal in session_id is rejected' spaced-1 "$(ls "$SESSION_DOTS_DIR")"
printf '{"session_id":"real","tool_input":{"session_id":"from-a-tool"}}' | "$hook" idle
check 'a tool argument named session_id is ignored' 1 "$([ -e "$SESSION_DOTS_DIR/real" ] && [ ! -e "$SESSION_DOTS_DIR/from-a-tool" ] && echo 1 || echo 0)"
ev working real
check 'no temp files left behind' 0 "$(ls -A "$SESSION_DOTS_DIR" | grep -c '^\.')"
pid=$(cat "$SESSION_DOTS_DIR/spaced-1")
if [ "$pid" = 0 ]; then owner=claude; else owner=$(basename "$(ps -o comm= -p "$pid")"); fi
check 'recorded pid is 0 or an ancestor claude process' claude "$owner"

exit $fail
