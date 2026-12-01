#!/bin/bash
# Reset boot on a new seed (data-reset=1): settles fresh Data, a minute idle; park in fastboot.
# POSTERS_KILL=1 adds houji_no_posters=1 (the 4 GiB-era poster killer). Off by default since 2026-12-01: on the 8 GiB layout it only
# made PosterBoard start the extensions again (root447/448: ~60 kills, MercuryPosterExtension started 16-18 times a boot).
cd /mnt/6f99f95d-0b93-4a42-84ea-c848405a2812/unixnu-work/ios27; W=$PWD; D=$W/../perf-test; N=${1:-root180}; L=logs/$N.log
pgrep -f '^python3 .*captur[e][.]py' | xargs -r kill
RAM_GIB=8 MAXVNODES=132096 COOL=${COOL:-120} UNIQUE_CHIP_ID=1 DATA=$W/data/data-24B156-gpu8-${SEED:-leanlc2}.dbr TRUST=$W/tmp/trust-24B156-gpu8-${SEED:-leanlc2}.bin SOAK=0 \
  MAXRUN=2400 timeout 2500 ./t-round.sh $N "${NOWIFI-wifi=5 wifi-userspace=1 }no-lc=1 houji_cpu_interactive=1 gpu-purge-age-s=60${POSTERS_KILL:+ houji_no_posters=1} native-data=userdata $EXTRA" > /tmp/opencode/$N.out 2>&1
grep -v FRAMEINFO /tmp/opencode/$N.out | grep 'intervals\|copy failures\|GUARD\|peak\|PACK\|NO CON' | cut -c1-200
grep -a 'overlay state\|GPU OPP' $L | head -2 | cut -c1-120
[ -e /dev/ttyACM0 ] || exit 0
MEASURE=1 timeout 200 ./t-round.sh $N 2>&1 | grep 'intervals\|GUARD\|copy failures' | sed 's/^/warm /' | cut -c1-200
[ -e /dev/ttyACM0 ] || exit 0
c() { timeout 6 python3 $D/phone.py cmd "$1" >/dev/null 2>&1; }
c home; sleep 60
n=$(wc -l < $L); c 'top 2000'; sleep 3; tail -n +$n $L | grep -a 'HOUJI TOP: [0-9]' | head -5 | cut -c10-100
grep -a -o 'hottest [0-9.]*' $L | tail -1
pgrep -f '^python3 .*captur[e][.]py' | xargs -r kill
timeout 6 python3 $D/phone.py cmd 'reboot bootloader' >/dev/null 2>&1
