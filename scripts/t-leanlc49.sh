#!/bin/bash
# leanlc49: leanlc46 + ngpu/xpc-fp: the stock 24B156 launchd cache less fairplayd.H2, fskitd and aonsensed (restart loops; CDHash 5d267769...), mounted by xfp=1.
# and Siri off). root225: Spotlight's AFNetworkAvailability flapped (the daemon's published "daemon.network.available" state against
# the process's own path monitor on a phone without a joined network), each flip a dictation availability change and a keyboard
# dock rebuild. Cache signed on the Mac: 642025cf...
set -euo pipefail
I=/mnt/6f99f95d-0b93-4a42-84ea-c848405a2812/unixnu-work/ios27; cd $I
rm -f data/data-24B156-gpu8-leanlc49.dbr tmp/trust-24B156-gpu8-leanlc49.bin
timeout 900 python3 UniXNU-houji/scripts/add-data-files.py --unixnu $I/UniXNU --seed $I/data/data-24B156-gpu48-wifi-quiet-ax.dbr \
  --output $I/data/data-24B156-gpu8-leanlc49.dbr "$I/tmp/seedfiles/disabled-lean4.plist:db/com.apple.xpc.launchd/disabled.plist" \
  "$I/tmp/lean-cache4/launchd.plist:ngpu/xpc/launchd.plist" "$I/tmp/lean-cache4/launchd.plist.sig:ngpu/xpc/launchd.plist.sig" \
  "$I/tmp/fp-cache2/launchd.plist:ngpu/xpc-fp/launchd.plist" "$I/tmp/fp-cache2/launchd.plist.sig:ngpu/xpc-fp/launchd.plist.sig" \
  "$I/tmp/seedfiles/com.apple.assistant.support.plist:mobile/Library/Preferences/com.apple.assistant.support.plist:501" | grep -c ADDED
read -r P Tu < <(python3 -c "import json;t=json.load(open('gpu-plugin/adreno-metal-plugin27/trust.json'));print(t['cdhash'],t['turnip_cdhash'])")
python3 UniXNU/scripts/trust-append-module.py tmp/trust-24B156.bin tmp/trust-24B156-gpu8-leanlc49.bin $P $Tu \
  8bbe3068cb6fa63aee74011a8c1d0457f6147886 414a733a1a0b10220bdd6dd67e5bdc9b0e8372fb 5d2677690d0f3f4b756951b60ce77a86fc322839
ls -la data/data-24B156-gpu8-leanlc49.dbr tmp/trust-24B156-gpu8-leanlc49.bin | awk '{print $5, $9}'
