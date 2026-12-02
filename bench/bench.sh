#!/bin/zsh
# Measures how much CPU Squeeze spends on each file you give it.
#
#   bench/bench.sh ~/Desktop/some.png ~/Movies/clip.mov …
#
# Files are copied first – your originals are never touched. For every file it prints
# wall time, total CPU time (Squeeze + every encoder it launched), how that CPU time
# split between efficiency and performance cores, and the size change.
set -euo pipefail
B=${0:A:h}
SQ=${SQUEEZE:-/Applications/Squeeze.app/Contents/MacOS/Squeeze}
[[ -x $SQ ]] || { echo "Squeeze not found at $SQ (set SQUEEZE=/path/to/binary)"; exit 1; }
(( $# )) || { echo "usage: bench/bench.sh <files…>"; exit 1; }

[[ -x $B/cpumeter ]] || swiftc -O -o $B/cpumeter $B/cpumeter.swift
OUT=$B/results; mkdir -p $OUT

printf "%-28s %8s %8s %8s %8s %10s %10s %7s\n" file wall_s cpu_s eff_s perf_s before after saved
for f in "$@"; do
  n=${f:t}; w=$(mktemp -d); cp -X "$f" "$w/$n"
  before=$(stat -f%z "$w/$n")
  read wall cpu se sp <<< "$($B/cpumeter $SQ optimise "$w/$n" --no-backup)"
  after=$(stat -f%z "$w/$n")
  printf "%-28s %8s %8s %8s %8s %10s %10s %6s%%\n" "${n:0:28}" $wall $cpu $se $sp \
    $before $after $(( (before - after) * 100 / before ))
  rm -rf "$w"
done
echo "\neff_s / perf_s are system-wide core time while the job ran, so they include other apps."
