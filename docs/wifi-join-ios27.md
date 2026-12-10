# Wi-Fi scan and join on iOS 27

## Sheng reference

Sheng pins Ath12kWifi `5f7f5a8a`, whose `tools/build-supplicant.py --target ios` builds wpa_supplicant 2.12 plus the native `sheng` control backend. `build-wifi-userspace.py` ad-hoc signs it with the no-container entitlement, writes a key-free `ap_scan=1` configuration and an `org.unixnu.wifi.supplicant` launchd job, and stages firmware separately. UniXNU merges that job into the stock `System/Library/xpc/launchd.plist`, serializes it with Apple `plutil`, makes a detached 4 KiB-page signature, and adds both cache and executable CDHashes to the trust bundle. Before PID 1, sheng bind-mounts Data directories over `/System/Library/xpc` and `/usr/libexec`; launchd starts `/usr/libexec/unixnu-wpa_supplicant -Dsheng -ien0`. iOS selects the network and supplies credentials through its native control channel; `wifi-aj`/`join.txt` is testing-only and must not be shipped.

## Houji gap and minimal plan

Houji already has firmware, Ath12kWifi, `en0`, and Apple80211, but its GPU add-on only exposes the Metal extension (and inherited optional GPU paths). Merely putting a plist in Data cannot add an iOS 27 job: launchd reads its compiled cache. Apply `docs/wifi-join-ios27.patch`, build with `HOUJI_WIFI_LINK=1`, run the new Mac builder against the stock **24B156** launchd cache, then stage its four runtime files and append its two reported CDHashes. The kernel patch is drafted against the post-series `kern_exec.c`; it intentionally lives after sheng's patches. Boot with `wifi=5 wifi-userspace=1`; `wifi-userspace` is independent of `gpu-addon`. Choose and enter the network only in Settings.

The staging script reports the exact packed Data-seed delta. Before building, budget roughly 1–3 MiB for the signed supplicant, merged 0.8 MiB cache and compression, in addition to the already measured firmware seed delta (about 5.0 MiB). A 69.3 MB GPU image therefore has little margin under 77 MB; the final boot image size is authoritative.

## Apple80211 requests and risks

Settings needs power/state/capabilities, scan set requests 10/86, scan-done event 10, iterative scan-result get 11, and channel/country data. Join needs associate 20, result 21, auth type 2, SSID/BSSID/state, and association/link/SSID/BSSID events. `ENOENT` (2) for SSID/BSSID/channel/RSSI while disconnected is expected. `EOPNOTSUPP` (102) on a critical request above can suppress networks or joining; unrelated diagnostics may remain unsupported.

Risks are a 24B156 cache/parser mismatch, rejected detached signature or trust hash, xpcproxy path policy, control ABI drift, repeated launchd crashes, incomplete scan-result layout/events, and exceeding the bootloader limit.

## On by default (2026-12-02)

The boot line was at its 1000-byte limit, so the features below no longer need an argument: each is on unless set to 0.
`kvb` (kernel events up to a cluster), `srgb` (sRGB display, Safari pages draw), `bl` (backlight service: the power key locks),
`aod` (Always On row; with it the FrameInfo reports, see status-ios27.md) and `apt` (Limit Frame Rate row; off by default since a4760dd), `wsd` (scan-done for held-results scans, auto-join), `vrr` (1 s longest
frame interval). `afq=1` (the AdrenoMetal plugin patch) is still an argument. The experiments that changed nothing stay opt-in:
`hidb`, `dpn`, `wre`, `vfl`. The notes below keep the arguments as they were written for each test.

## Joining from Settings works (2026-12-02, root456-root471)

Network: a WPA2 access point on 5580 MHz (-37 dBm) and 2.4 GHz; password entered on the on-screen keyboard by console taps.

- **The receive path was never the gap.** With an unattended in-driver join (`join.txt` in the Data firmware directory,
  `wifi-aj=2`, root457, a test seed deleted afterwards) the station authenticated, associated, finished the 4-way handshake
  (state UP 15 s later, RSSI -47) and received frames. root239's deauthentication after 6 s was a wrong password: console `type`
  keys were arriving late and some not at all (next item).
- **The keyboard made every app with a text field spin.** Offline, Siri's `AFNetworkAvailability` flips between its path monitor
  and its live check (no DNS in the network information state); each flip reached UIKit's dictation controller, which rebuilt the
  keyboard dock on the main thread (`UISystemKeyboardDockController updateDockItemsVisibility`, glyph lookups by path). Preferences
  sat at 1013-1016 per mille with the join sheet's keyboard up (root459/461/463) and handled touches and keys seconds late or not
  at all. **`afq=1`** (plugin patch `scripts/adrenometal-zzzzzzzz-af-quiet.patch`, gpu51, seed leanlc52): in every process that opens
  a Metal device, `-[AFNetworkAvailability _notifyObservers]` and `-[UIDictationConnection dictationConnnectionDidChangeAvailability:]`
  return at once (24B156 only, original words checked). root465: Preferences no longer in `top` with the keyboard up; ten taps on
  the on-screen keyboard gave ten dots. Dictation and Siri are off on this phone, nothing else observes these.
- **The join then completed in the driver** (root465): authenticate, associate, handshake, DHCP 192.168.0.33/24 from the access
  point, ARP with the gateway, thousands of IPv4 packets (866.7 Mbps link). Settings still said "Joining..." and then "Failed to
  join": the association-done event (event 9, a 540-byte record after the interface name) was refused by `kev_post_msg` with
  EMSGSIZE (40), so the wireless daemon never learnt the join had finished. **`kvb=1`** (`patches/xnu/houji-kev-cluster.patch`):
  kernel events up to a cluster go in a cluster mbuf. root466/467/470: `event 9 bytes 540 -> 0`, Settings shows the network
  joined (checkmark, "No Internet Connection" under it at first), the status bar Wi-Fi icon, traffic flows.
- **Online, mobileassetd looped** on AppleImage4 nonce proposals for secure assets (~4000 a second, each EAGAIN "crypto accelerator
  not yet available" logged four times, 77 % of a core, the console flooded so screenshots failed; root465). `board.toml`
  `[payload] text_fixups`: libimage4 `darwin_syscall_nonce_generate_proposal` returns ENOTSUP at once (kernel log:
  "text-fixup: dyld_shared_cache_arm64e.75+0x1cdf44c (8 bytes) applied"); root466 on: 0 AppleImage4 lines.
- **Not working yet:**
  - **Rejoin after a restart** (2026-12-02, root486-495; wifid's own log: `com.apple.wifi.plist` `LoggingFileEnabled` in the seed
    writes `/private/var/logs/wifimanager.log`, read with `fetch-file.py`). Three separate causes:
    1. **Data was not persistent.** Every boot since root377 logged "the persistent store holds no Data of this seed (header 3);
       kept, Data runs from the seed" (overlay state 7): each new seed needs one `data-reset=1` boot ("Install and boot", state 3)
       before `native-data=userdata` keeps changes (state 2). Without it the joined network, the keychain item and every setting
       were gone after each restart. With it (root490 join, root491 restart) wifid reads "Fetched 1 known networks from the plist".
       The join itself was fine all along: "Manually Joined", "Added yun10122 to list of known networks", the password stored
       (keychain change notification). `JOIN_EXTENDED_STATUS -3902` is recorded on every join and is not the failure.
    2. **Auto-join's scan never finished.** Auto-join asks for the held results (scan type 3) and waits for the scan-done event; the
       driver answered type 3 at once without the event (root491: the third scan, at 71 s, never completed, auto-join waited for
       good). `wsd=1` (WifiNet.cpp) answers from the held results and posts scan-done a second later: scans then keep cycling and
       auto-join receives candidates (root492: "network records count: 12 ... 39"). `wsd=2` runs a real scan instead (root494, no
       difference).
    3. **wifid thought setup was not completed** ("setup not completed, filtering out non-managed known networks to retain only the
       new one"; "auto-join failed with no network found" though the scans held yun10122 on 2.4 and 5 GHz). SetupAssistant's
       `BYSetupAssistantHasCompletedInitialRun` reads `SetupFinishedAllSteps` from `com.apple.purplebuddy` with the per-user
       preferences call; wifid runs as root, and the seed set the domain for mobile only (SpringBoard, as mobile, treats setup as
       done). Seed leanlc57 also writes it for root; with it (root496) wifid logs "Setup is completed".
    Result (root495 data-reset and join, root496 restart, all defaults on, `afq=1` only): Settings lists yun10122 under "Known
    Network" and one tap joins it without asking for the password (the keychain item survived). It is **not joined
    automatically yet**: auto-join scans, prepares 7-48 candidate records and still ends "auto-join failed with no network found";
    only Settings' own scans are ingested ("ingested 13 networks"), auto-join's never ("ingested 0 networks"). The matching runs in
    CoreWiFi, which logs to os_log only (not in wifimanager.log; this seed keeps no unified log), so its reason is not seen yet.
    Also tried, no effect: the `LinkUpEventAfter4way` WiFiManager feature flag off through a Data override (leanlc55,
    `/private/var/preferences/FeatureFlags/Domain/WiFiManager.plist`), `wre=1`, `dpn=1`, `aks-sls=3`. The iOS 18 port's keychain
    fix (AKS selectors 10/11) is present here and works.
  - Safari (root466/467): it reaches the network but the page area stays black. **Fixed with `srgb=1`** (root480, 2026-12-02):
    the iOS 18 fix (fork `fe50a5b`, `houji_srgb`) ported to `LegacyDisplayProbe.cpp`. board.toml reports a P3 display
    (`/product artwork-display-gamut`), so WebKit draws its layers in two-plane RGB10A8 surfaces the Metal translator only shadows;
    `srgb=1` sets the property to `sRGB` before launchd and WebKit uses 8-bit BGRA. Needs a data-reset boot with it (MobileGestalt
    cache; root479). Verified: google.com rendered (logo, search box, links) after a Settings join. Colors are then managed as sRGB.
  - Online, assetsubscriptiond, modelcatalogd, mobileassetd, mediaplaybackd and videocodecd take tens of percent of a core for
    minutes (asset downloads; not followed up).
- Boot line used: `t-wifi-hold.sh` (Wi-Fi, reference GPU line, no `tt/hs/gp/tp`) with `afq=1 kvb=1` (985-991 bytes with `dpn=1`/`aod=1`).

## Display and buttons (same boots)

- **Always-On Display:** MobileGestalt answers DeviceSupportsAlwaysOnTime / DeviceSupportsAlwaysOnDisplay from
  `IODeviceTree:/arm-io/disp0` properties `always-on-time`, `always-on-device` (libMobileGestalt, 24B156). `aod=1`
  (LegacyDisplayProbe.cpp) makes that node before launchd, named globally and with a `name` property like a firmware node
  (root462: the DT-plane name alone left the row hidden). After a data reset with it (root476) Display & Brightness shows an
  "Always On Display" row. With `bl=1` the phone locks and iOS shows its Always On view for a while (below); the panel has no
  low-power always-on mode driven by this port.
- **1-120 Hz / Limit Frame Rate:** `apt=1` adds `supports-apt` to the same node (MobileGestalt SupportsPerseus, found by hashing
  `MGCopyAnswer` keys against libMobileGestalt's obfuscated names); after a reset (root476, root479) Accessibility > Motion shows
  the "Limit Frame Rate" switch. `vrr=1` (`scripts/unixnu-gop-vrr.patch`, GopFramebuffer `getRefreshAttributes`) publishes a
  1 s longest frame interval, a 1 Hz to vsync range (root477/478: swipes still at an 8 ms median, no measured change). With the
  switch on (root480, without `vrr=1`; console `swaps`, 1 s after a home screen swipe) the median swap interval stayed 8-9 ms, the
  same as off: the render server does not cap at 60 Hz here. The panel keeps the boot firmware's fixed mode: no LTPO control.
- **Power key: works with `bl=1`** (root484, 2026-12-02). `bl=1` (LegacyDisplayProbe.cpp, `patches/xnu/houji-backlight.patch`) ports
  the iOS 16/18 port's HoujiBacklight: a service on the framebuffer with `IODisplayParameters` and `backlight-control` that user
  space's `io_object_conforms_to(..., "AppleARMBacklight")` accepts (CoreBrightness, BrightnessControl and SpringBoardFoundation
  name that class in 24B156). Without any backlight a press reached iOS but never locked (root461-483; neither `hidb=1` nor a seed
  without `SBDontLockEver` changed it). With it: a press (`key power`, 500 ms, or `key power 150`) locks, the next press wakes to
  the lock screen, a swipe unlocks; each lock asks the framebuffer for power state 1 (`request_power_change ... powerstate 1`).
  The panel itself stays lit: this port has no panel command path, so the backlight service only records levels (console `bl`);
  the Display & Brightness slider moves but sends it no write (CoreBrightness sets brightness another way here).
- **Volume:** the volume indicator (the slim bar at the left edge, rows 222-253 of the 150 x 334 screenshot) shows for `key up` and
  `key down` (root484, `bl=1`; two of four screenshots caught it, it is brief). root480's single screenshot without `bl=1` missed it,
  so whether volume needed `bl=1` is not known.
- **Always On Display after a lock:** right after the lock iOS draws its dimmed Always On view (wallpaper dimmed, clock, no
  buttons; root484); within about 30 s it returns to the fully lit lock screen ("Swipe up to open"), frames every 20 ms. The
  panel has no low-power or low-refresh mode driven by this port. Before `bl=1` (earlier notes below) the phone never locked.
- Earlier power key notes: presses reach NativeHidInput (console `key power`, report 2 Consumer Power, results 0) but SpringBoard does not
  lock and backboardd asks the framebuffer for no power change (without `bl=1`). `hidb=1` (a separate Built-In, Authenticated Consumer Control
  device for the keys, `scripts/sheng-hid-buttons.patch`, root463/472) and a Data seed without `SBDontLockEver`
  (leanlc53, root480) do not change it. In iOS 18 the key locked through the same Consumer Power usage (fork SweetHID.cpp) with
  SpringBoard's no-lock preferences removed. Home (Menu) works; volume up shows no HUD (root480). Console `key power N` holds N ms.
