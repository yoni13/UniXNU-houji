#!/bin/bash
# Where a cold Settings launch's main thread spends its time: K cold launches; after each tap the new Preferences found by a fast
# console ps, then its main thread's user stacks (ustack PID 0 MS: a sample every 2 ms) for MS (default 2000) ms. Saved as
# logs/N-pust-K.txt for dsc-sym.py --ustack. Usage: t-launch-ustack.sh LOG [K] [MS]
L=$1; K=${2:-3}; MS=${3:-2000}; N=$(basename $L .log); D=/mnt/6f99f95d-0b93-4a42-84ea-c848405a2812/unixnu-work/perf-test
c() { timeout 6 python3 $D/phone.py cmd "$1" >/dev/null 2>&1; }
pid_after() { tail -n +$1 $L | grep -a 'HOUJI PS [0-9]* Preferences ppid' | sed 's/.*HOUJI PS \([0-9]*\) .*/\1/' | tail -1; }
c home; sleep 3
for k in $(seq 1 $K); do
  n=$(wc -l < $L); c 'ps 600'; sleep 3; p=$(pid_after $n)
  [ -n "$p" ] && { c "killpid $p"; sleep 3; }
  m=$(wc -l < $L); c 'tap 740 2000'; sleep 0.15; c 'ps 600'
  for i in $(seq 1 20); do q=$(pid_after $m); [ -n "$q" ] && [ "$q" != "$p" ] && break; sleep 0.1; done
  [ -z "$q" ] || [ "$q" = "$p" ] && { echo "launch $k: no new Preferences"; c home; sleep 3; continue; }
  u=$(wc -l < $L); c "ustack $q 0 $MS"
  timeout 60 tail -n +$u -f $L | grep -a -m1 -q 'HOUJI USTACK.*samples'; sleep 2
  tail -n +$u $L | grep -a 'HOUJI USTACK' | cut -c10- > logs/$N-pust-$k.txt
  echo "launch $k: Preferences $q, $(head -c 300 logs/$N-pust-$k.txt | grep -a -o '[0-9]* samples.*' | head -1)"
  c home; sleep 8
done
