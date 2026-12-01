#!/bin/bash
# What a Settings launch starts: console ps (the kernel's process list, pid name ppid) before, 6 s after a cold launch and 30 s after
# going home, then a second cold launch. Snapshots saved as logs/N-procs-STAGE.txt for launchprocs.py. Usage: t-launch-procs.sh LOG [TAG]
L=$1; TAG=${2:-p}; N=$(basename $L .log); D=/mnt/6f99f95d-0b93-4a42-84ea-c848405a2812/unixnu-work/perf-test
c() { timeout 6 python3 $D/phone.py cmd "$1" >/dev/null 2>&1; }
snap() { local n=$(wc -l < $L); c 'ps 600'; sleep 4; tail -n +$n $L | grep -a 'HOUJI PS [0-9]' | sed 's/^ *[0-9.]* HOUJI PS //' | sort -n -u > logs/$N-procs-$TAG-$1.txt; echo "$1: $(wc -l < logs/$N-procs-$TAG-$1.txt) processes"; }
pref() { grep ' Preferences ppid' logs/$N-procs-$TAG-$1.txt | awk '{print $1}' | head -1; }
c home; sleep 3
snap base; p=$(pref base); [ -n "$p" ] && { c "killpid $p"; sleep 3; snap killed; }
c 'tap 740 2000'; sleep 6; snap open1
c home; sleep 30; snap home1
p=$(pref home1); [ -n "$p" ] && { c "killpid $p"; sleep 3; }
c 'tap 740 2000'; sleep 6; snap open2
c home; sleep 3
