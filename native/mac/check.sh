#!/bin/sh
# Tests the Objective-C parts without showing a window: mac/check.sh [folder for the built programs]
cd "$(dirname "$0")" || exit 1
out=${1:-$(mktemp -d)}; mkdir -p "$out"; fail=0
build() { name=$1; shift; clang -std=c23 -fobjc-arc -Wall -Wextra -I. "$@" result.m -framework AppKit -framework WebKit -framework Security -o "$out/$name"; }
build branchline-shell-check shell_check.m shell.m || exit 1
build branchline-web-check -DBRANCHLINE_WEB_TEST web_check.m web.m shell.m || exit 1
rm -f "$out/port"; python3 -I check_server.py > "$out/port" & server=$!
# WebKit files its stores under the program's name.
trap 'kill $server; rm -rf "$HOME/Library/WebKit/branchline-web-check" "$HOME/Library/Caches/branchline-web-check" "$HOME/Library/HTTPStorages/branchline-web-check"' EXIT
while [ ! -s "$out/port" ]; do sleep 0.1; done
# Each part has its own window and stores, so they run side by side.
"$out/branchline-shell-check" "$out" 2> "$out/shell.err" & pids=$!
for part in browse close sign-in; do "$out/branchline-web-check" "$(cat "$out/port")" $part 2> "$out/web-$part.err" & pids="$pids $!"; done
for pid in $pids; do wait $pid || fail=1; done
exit $fail
