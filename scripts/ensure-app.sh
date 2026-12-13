#!/bin/sh
# SessionStart hook: make sure the Session Dots app is built and running.
#
# Fast path (app built from the current source): one md5 and one pgrep.
# Otherwise the app is (re)built by build-app.sh in a detached session, so
# Claude Code's startup is never held up by the ~3 s Swift compile.
root=$(cd "$(dirname "$0")/.." && pwd)
data="${CLAUDE_PLUGIN_DATA:-$HOME/.claude/session-dots}"
app="$data/SessionDots.app"
cat > /dev/null  # drain the hook input

if [ "$(md5 -q "$root/SessionDots.swift")" = "$(cat "$data/source.md5" 2>/dev/null)" ] \
  && [ -x "$app/Contents/MacOS/session-dots" ]; then
  # -U: a copy run by another user does not count
  pgrep -xq -U "$(id -u)" session-dots || open -g "$app"
  exit 0
fi

# A systemMessage is shown to the user; a failing detached build otherwise isn't.
say() { printf '{"systemMessage":"Session Dots: %s"}\n' "$1"; }

# Checked first: without the tools, running swiftc pops up an install dialog.
if ! xcode-select -p > /dev/null 2>&1; then
  say "the app needs the Xcode Command Line Tools. Run xcode-select --install, then start a new session."
  exit 0
fi

mkdir -p "$data"
# A build killed midway leaves its lock behind; treat locks over 10 min as stale.
find "$data/build.lock" -maxdepth 0 -mmin +10 -exec rmdir {} \; 2>/dev/null
mkdir "$data/build.lock" 2> /dev/null || exit 0  # another session is building

[ -e "$data/build.failed" ] && say "the last build of the app failed, trying again. Details: $data/build.log"

# setsid: leave the hook's process group so the build survives the hook exiting.
perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV' \
  "$root/scripts/build-app.sh" "$root" "$data" > "$data/build.log" 2>&1 < /dev/null &
exit 0
