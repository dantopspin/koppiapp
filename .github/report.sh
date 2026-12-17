#!/bin/sh
# Prints matching log lines, and repeats them as one annotation so they can be
# read from the commit's checks without opening the full log.
title=$1; log=$2; pattern=$3
found=$(grep -E "$pattern" "$log" | sed "s|$PWD/||g" | awk '!seen[$0]++' | head -200)
[ -n "$found" ] || found=$(tail -40 "$log")
printf '%s\n' "$found"
printf '%s' "$found" | head -c 60000 | python3 -c 'import sys; t = sys.stdin.buffer.read().decode("utf-8", "replace"); sys.stdout.write("::error title=" + sys.argv[1] + "::" + t.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A") + "\n")' "$title"
