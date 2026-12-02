# Wi-Fi scan and join on iOS 27

## Sheng reference

Sheng pins Ath12kWifi `5f7f5a8a`, whose `tools/build-supplicant.py --target ios` builds wpa_supplicant 2.12 plus the native `sheng` control backend. `build-wifi-userspace.py` ad-hoc signs it with the no-container entitlement, writes a key-free `ap_scan=1` configuration and an `org.unixnu.wifi.supplicant` launchd job, and stages firmware separately. UniXNU merges that job into the stock `System/Library/xpc/launchd.plist`, serializes it with Apple `plutil`, makes a detached 4 KiB-page signature, and adds both cache and executable CDHashes to the trust bundle. Before PID 1, sheng bind-mounts Data directories over `/System/Library/xpc` and `/usr/libexec`; launchd starts `/usr/libexec/unixnu-wpa_supplicant -Dsheng -ien0`. iOS selects the network and supplies credentials through its native control channel; `wifi-aj`/`join.txt` is testing-only and must not be shipped.

## Houji gap and minimal plan

Houji already has firmware, Ath12kWifi, `en0`, and Apple80211, but its GPU add-on only exposes the Metal extension (and inherited optional GPU paths). Merely putting a plist in Data cannot add an iOS 27 job: launchd reads its compiled cache. Apply `docs/wifi-join-ios27.patch`, build with `HOUJI_WIFI_LINK=1`, run the new Mac builder against the stock **24B156** launchd cache, then stage its four runtime files and append its two reported CDHashes. The kernel patch is drafted against the post-series `kern_exec.c`; it intentionally lives after sheng's patches. Boot with `wifi=5 wifi-userspace=1`; `wifi-userspace` is independent of `gpu-addon`. Choose and enter the network only in Settings.

The staging script reports the exact packed Data-seed delta. Before building, budget roughly 1–3 MiB for the signed supplicant, merged 0.8 MiB cache and compression, in addition to the already measured firmware seed delta (about 5.0 MiB). A 69.3 MB GPU image therefore has little margin under 77 MB; the final boot image size is authoritative.

## Apple80211 requests and risks

Settings needs power/state/capabilities, scan set requests 10/86, scan-done event 10, iterative scan-result get 11, and channel/country data. Join needs associate 20, result 21, auth type 2, SSID/BSSID/state, and association/link/SSID/BSSID events. `ENOENT` (2) for SSID/BSSID/channel/RSSI while disconnected is expected. `EOPNOTSUPP` (102) on a critical request above can suppress networks or joining; unrelated diagnostics may remain unsupported.

Risks are a 24B156 cache/parser mismatch, rejected detached signature or trust hash, xpcproxy path policy, control ABI drift, repeated launchd crashes, incomplete scan-result layout/events, and exceeding the bootloader limit.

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
  - The network is not joined again after a restart (root467-469, root471): the wireless daemon starts no scan of its own and lists
    the network under "Other Networks", although `SystemConfiguration/com.apple.wifi.plist` holds it in "List of known networks".
    `aks-sls=3` (root469) and `dpn=1` (`patches/xnu/houji-dp-ignore.patch`, data-protection classes ignored on this volume, which
    APFS refused for class A/B opens: "rejecting class open (class 2)" right after a join; root470/471: 0 such lines) did not change
    it. Join again from Settings after each boot.
    Data persists (`native-data=userdata`), but after a restart without a reset (root475, root481) `com.apple.wifi.plist` has an
    empty "List of known networks", and `/Library/Preferences/com.apple.wifi.known-networks.plist` (CoreWiFi's store, preferences
    domain `com.apple.wifi.known-networks`) is never made. The keychain works: AppleKeyStore wrap and unwrap (selectors 10, 11, the
    iOS 18 fix of fork 4396ebf, in AppleKeyStoreState) answer without errors, and `keychain-2.db` keeps 34 generic passwords
    (root480), none for Wi-Fi. The iOS 18 port never had a rejoin either (fork `docs/peripherals.md`: "the network password is not
    kept across reboots (keychain)").
    root481 (after root480's join): the known network is gone from `com.apple.wifi.plist` and `/Library/Preferences/
    com.apple.wifi.known-networks.plist` (CoreWiFi's known-network store) was never created. The keychain fix of the iOS 18 port
    (AKS selectors 10/11) is present here (`AppleKeyStoreState`, calls answered without errors); the iOS 18 port did not keep the
    password across restarts either (fork `docs/peripherals.md`).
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
  "Always On Display" row. The panel has no always-on mode driven by this port: the setting exists, the low-power display does not.
- **1-120 Hz / Limit Frame Rate:** `apt=1` adds `supports-apt` to disp0 (MobileGestalt SupportsPerseus, the adaptive refresh panel);
  Accessibility > Motion then has the "Limit Frame Rate" switch (root477, root480). Turning it on (root480) left home screen swipes
  at an 8 ms median swap interval (120 Hz), the same as off: the limit is not applied. `vrr=1` (`scripts/unixnu-gop-vrr.patch`)
  publishes a 1 s longest frame interval in `getRefreshAttributes`; no change in swap timing measured. The panel runs the boot
  firmware's fixed mode; no LTPO or refresh-rate control of the panel exists in this port.
- **Power key:** presses reach NativeHidInput (console `key power`, report 2 Consumer Power, results 0) but SpringBoard does not
  lock and backboardd asks the framebuffer for no power change. `hidb=1` (a separate Built-In, Authenticated Consumer Control
  device for the keys, `scripts/sheng-hid-buttons.patch`, root463/472) and a Data seed without `SBDontLockEver`
  (leanlc53, root480) do not change it. In iOS 18 the key locked through the same Consumer Power usage (fork SweetHID.cpp) with
  SpringBoard's no-lock preferences removed. Home (Menu) works; volume up shows no HUD (root480). Console `key power N` holds N ms.
