#!/usr/bin/env bash
# Compile and test single source files: tools/check-one.sh path/stroker.zig [more.zig ...]
# (paths inside src/). At most three run at a time, over all agents.
cd "$(dirname "$0")/.." || exit 1
id="$$"; root="src/_check_$id.zig"; trap 'rm -f "$root"' EXIT
{ echo 'const std = @import("std");'; echo 'const refAll = @import("ref_all.zig").refAll;'; echo 'test {'; for f in "$@"; do echo "    refAll(@import(\"${f#src/}\"));"; done; echo '}'; } > "$root"
for f in "$@"; do zig fmt "src/${f#src/}" >/dev/null || exit 1; done
mkdir -p .zig-cache
while :; do for n in 1 2 3; do exec 9>".zig-cache/slot$n"; if flock -n 9; then timeout 170 zig build check-one -Droot="$root" 2>&1 | grep -vE '^(\+-|check-one|Build Summary|failed command)' | cut -c1-400 | head -${LINES_MAX:-60}; s=${PIPESTATUS[0]}; [ "$s" = 0 ] && echo "OK"; exit "$s"; fi; done; sleep 1; done
