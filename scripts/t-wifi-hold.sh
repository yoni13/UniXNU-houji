#!/bin/bash
# Interactive boot with Wi-Fi (wifi=5 wifi-userspace=1) on SEED (default leanlc46) and the reference GPU line, guarded for HOLD seconds
# (default 3000), for joining a network from Settings and testing the display and the keys by console. EXTRA adds arguments.
# Usage: [SEED=leanlcNN] [EXTRA="..."] [HOLD=s] t-wifi-hold.sh rootNNN
cd /mnt/6f99f95d-0b93-4a42-84ea-c848405a2812/unixnu-work/ios27; W=$PWD; N=${1:?rootNNN}
A="no-lc=1 houji_cpu_interactive=1 native-data=userdata gpu-opp=stock vsync=120 tt=1 hs=9 tu-bk=64 m2v-lbox=1 tu-bc=8 m2v-async=1 metal-flow=6 m2v-wake=1 tu-ac=1 wifi=5 wifi-userspace=1 lj=1 $EXTRA"
NOSLS=${NOSLS-1} NOUFP=1 HTC=1 TRIG=${TRIG:-66} NODIAG= COOL=0 RAM_GIB=8 MAXVNODES=132096 UNIQUE_CHIP_ID=1 SOAK=0 MAXRUN=$(( ${HOLD:-3000} + 600 )) INTERACTIVE=${HOLD:-3000} \
  DATA=$W/data/data-24B156-gpu8-${SEED:-leanlc46}.dbr TRUST=$W/tmp/trust-24B156-gpu8-${SEED:-leanlc46}.bin \
  timeout $(( ${HOLD:-3000} + 900 )) ./t-round.sh $N "$A"
echo "args $(grep -a '== kernel args:' tmp/pack-$N.out | sed 's/== kernel args: //' | tr -d '\n' | wc -c) bytes"
