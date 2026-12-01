#!/bin/bash
# Keep a booted phone guarded while someone uses it by hand: the console captured (a new logs/NAME-hK.log each time capture.py's
# 2900 s ends), the hottest sensor read from it every 5 s, the phone to the bootloader at GUARD_C (default 74). Ends when the phone
# leaves USB or after HOLD_S seconds (default 4 h), then sends it to the bootloader. Usage: t-hold.sh NAME
N=$1; W=/mnt/6f99f95d-0b93-4a42-84ea-c848405a2812/unixnu-work; I=$W/ios27; D=$W/perf-test
c() { timeout 6 python3 $D/phone.py cmd "$1" >/dev/null 2>&1; }
end=$(( $(date +%s) + ${HOLD_S:-14400} )); k=0; L=$I/logs/$N.log
while [ $(date +%s) -lt $end ]; do
  [ -e /dev/ttyACM0 ] || { echo "$(date +%T) phone left USB"; exit 0; }
  if ! pgrep -f "capture.py [0-9]* $L" >/dev/null; then
    k=$((k + 1)); L=$I/logs/$N-h$k.log
    (timeout 3000 python3 $D/capture.py 2900 $L >/dev/null 2>&1 &); sleep 3; c temp
    echo "$(date +%T) capturing to $L"
  fi
  h=$(grep -a 'HOUJI THERMAL:' $L 2>/dev/null | grep -a -o 'hottest [0-9]*' | tail -1 | grep -o '[0-9]*')
  if [ -n "$h" ] && [ "$h" -ge ${GUARD_C:-74} ]; then echo "$(date +%T) GUARD $h C: phone to the bootloader"; c 'reboot bootloader'; exit 0; fi
  sleep 5
done
echo "$(date +%T) hold over: phone to the bootloader"; c 'reboot bootloader'
