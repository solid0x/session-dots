#!/bin/sh
# Tests what ensure-app.sh tells the user when the app can't be built.
# The compiler and everything that touches running apps are stand-ins.
set -u
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
stub() { printf '#!/bin/sh\n%s\n' "$2" > "$tmp/bin/$1"; chmod +x "$tmp/bin/$1"; }
stub pgrep 'exit 1'
stub pkill 'exit 0'
stub open 'exit 0'
export CLAUDE_PLUGIN_DATA="$tmp/data" PATH="$tmp/bin:$PATH"
fail=0

check() { # name expected-substring-or-empty actual
  case "$2" in
    '') [ -z "$3" ] ;;
    *) case "$3" in *"$2"*) true ;; *) false ;; esac ;;
  esac
  if [ $? -eq 0 ]; then echo "ok   $1"; else echo "FAIL $1: expected '$2', got '$3'"; fail=1; fi
}
start() { echo '{}' | "$here/ensure-app.sh"; }
settle() { # wait for the detached build to finish
  for _ in $(seq 100); do [ -d "$tmp/data/build.lock" ] || return 0; perl -e 'select(undef,undef,undef,0.1)'; done
}

stub xcode-select 'exit 2'
stub swiftc "touch '$tmp/compiler-ran'; exit 1"
out=$(start); settle
check 'no developer tools: says how to install them' 'xcode-select --install' "$out"
check 'no developer tools: compiler is not run' '' "$(ls "$tmp" | grep compiler-ran)"

stub xcode-select 'exit 0'
out=$(start); settle
check 'first build: silent' '' "$out"
out=$(start); settle
check 'after a failed build: says so and where to look' "$tmp/data/build.log" "$out"
check 'message is JSON Claude Code shows to the user' '{"systemMessage":' "$out"

stub swiftc 'while [ "$1" != -o ]; do shift; done; printf "#!/bin/sh\n" > "$2"; chmod +x "$2"'
start >/dev/null; settle
out=$(start); settle
check 'after a successful build: silent' '' "$out"

stub open "echo \"\$*\" > '$tmp/opened'"
start >/dev/null
check 'built but not running: relaunches the app' "-g $tmp/data/SessionDots.app" "$(cat "$tmp/opened" 2>/dev/null)"
exit $fail
