#!/bin/sh
# Claude Code hook: records per-session idle state for the Session Dots indicator.
# Usage: hook.sh idle|working|end   (hook JSON arrives on stdin)
#
# State model: one file per IDLE session in $SESSION_DOTS_DIR, named by
# session_id and containing the PID of the owning `claude` process (0 if it
# could not be found). No file means the session is working or gone.

dir="${SESSION_DOTS_DIR:-$HOME/.claude/session-dots/sessions}"
# The first "session_id" on the line is Claude Code's own: tool arguments, which
# come later, may have a field of the same name. Splitting the line there lets
# one sed find it.
id=$(sed -n '/"session_id"/{
s/"session_id"/\
&/
s/^.*\n//
s/^"session_id"[[:space:]]*:[[:space:]]*"\([A-Za-z0-9_-]*\)".*/\1/p
q
}')
[ -n "$id" ] || exit 0

case "$1" in
  idle)
    mkdir -p "$dir"
    # Walk up from the hook's parent to the `claude` process so the app can
    # detect sessions that die without firing SessionEnd.
    pid=$PPID
    found=0
    i=0
    while [ "$i" -lt 6 ] && [ "${pid:-0}" -gt 1 ]; do
      case "$(ps -o comm= -p "$pid" 2>/dev/null)" in
        claude|*/claude) found=1; break ;;
      esac
      pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
      i=$((i + 1))
    done
    [ "$found" = 1 ] || pid=0
    # Atomic rename: the app only ever sees complete files.
    printf '%s\n' "$pid" > "$dir/.$id.tmp" && mv -f "$dir/.$id.tmp" "$dir/$id"
    ;;
  working|end)
    # Runs after every tool call: keep it to a single unlink, no subprocess.
    [ -e "$dir/$id" ] && rm -f "$dir/$id"
    ;;
esac
exit 0
