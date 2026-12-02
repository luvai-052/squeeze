#!/bin/zsh
# Measures what Squeeze costs while it is just sitting in the menu bar.
#
#   bench/idle.sh [seconds]      (default 300)
#
# Prints CPU time used during the window, the average CPU %, and memory footprint.
set -euo pipefail
secs=${1:-300}
pid=$(pgrep -x Squeeze) || { echo "Squeeze isn't running – open it first."; exit 1; }

cpu() { ps -o time= -p $pid | awk -F'[:.]' '{ if (NF==3) print $1*60+$2+$3/100; else print $1*3600+$2*60+$3+$4/100 }'; }
a=$(cpu); echo "Sampling Squeeze (pid $pid) for ${secs}s – leave the Mac alone…"
sleep $secs
b=$(cpu)
mem=$(footprint $pid 2>/dev/null | awk '/phys_footprint:/ {print $2, $3; exit}')
used=$(echo "$b - $a" | bc -l)
printf "CPU time used: %.2f s over %d s  (%.3f%% of one core)\n" $used $secs $(echo "$used * 100 / $secs" | bc -l)
echo "Memory footprint: ${mem:-$(ps -o rss= -p $pid | awk '{printf "%.0f MB", $1/1024}')}"
