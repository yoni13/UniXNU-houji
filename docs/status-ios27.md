# houji iOS 27.2.1 (24B156): verified state

Every line is a hardware result on this phone, with the run that showed it. "Not verified" means exactly that.

## GPU-rendered UI

- The lock screen and home screen are drawn by the A750 and handed to the panel by the GPU (root75: 1000 of 1000 frames
  `gpu 1000/0 cpu 0/0`; the user saw and used the UI). Needs all of:
  - `HOUJI_RAM_GIB=4` (pack.sh): the kernel owns 4 GiB at 0x8C0000000 instead of 2 GiB. With 2 GiB, SpringBoard's code was paged
    out and in (76 600 page-ins in a stackshot, root68) and the lock screen never came through the GPU path.
  - `MAXVNODES=66560`: the iOS 27 profile sets no `kern.maxvnodes`; xnu's early sizing then gives 1024 (sane_size still 0), and the
    console logged "vnode jetsam : 1024 desired" thousands of times (18 065 in root72, 0 in root73).
  - `fb-gpu=1`: the GPU copies each frame to the scanout; the CPU copy read GPU-written frames as black and stalled (root73).
  - The 24B156 QuartzCore branches in `scripts/adrenometal-24B156.patch` (0x18434d078 and the IsVirtualDevice test 0x18434d0e4).
  - Shader priming is opt-in (`gpu-prime=1`); its filesystem walk competed with SpringBoard's page-ins (root68).
- 8 GiB did not boot (root71: no console; not diagnosed). 4 GiB boots (root72-root85).
- Frame rate: not measured yet. The console harness (t-fps.sh) could not wake the display reliably; the console key is now held 500 ms.
- With the default DVFS limits (60 %, throttle from 50 C) the big clusters ran at 0.84-0.9 GHz at full load; without the cooler the CPU
  DVFS sensor reached 68.7 C at 85 % (root76). DVFS is not tuned.

## Battery and charging (battery=1..6, opt-in)

- The ADSP boots from this phone's own `modem_a` partition (read-only GPT/FAT access): stage 13, GLINK up, PMIC_RTR_ADSP_APPS channel
  (root82, root83). The ADSP region is mapped as Device-GRE: plain memcpy/bzero there reset the SoC (root78-root80); aligned stores fixed
  it (root81).
- Battery readings from the ADSP: percent, voltage, temperature (0.01 C), present/external/charging (root82).
- `battery=5` publishes an IOPMPowerSource (root83).
- `battery=6` sets the fast-charge current as the iOS 16 kernel did (property 12, 1000 mA, 500 mA outside 10-40 C): the battery charged
  under the GPU UI (root84: 39 % -> 40 %, 3803 -> 3839 mV; the 40 C step-down to 500 mA was seen). Without it the battery drained
  (root83: 44 % -> 40 % in 7 minutes).

## Wi-Fi (wifi=1..5, opt-in)

- WCN7850 on PCIe, firmware running, Ath12kWifi core and `en0` up, the network stack opens it (root63; 64 MiB DMA window).
- `wifi-userspace=1` installs the supplicant and its launchd job. The merged launchd cache must start from this build's own
  `/System/Library/xpc/launchd.plist` (24B156: 732 jobs, 2 539 659 bytes, copied off the phone with `hex PATH START LENGTH`); a cache
  from another build made backboardd abort and launchd reboot (root86, root87). AMFI refuses the supplicant with a launch-constraint
  violation unless `no-lc=1` (root86); with both, the supplicant runs and opens the driver's control channel (root90).
- Settings shows the Wi-Fi row only when the device tree has `/chosen unique-chip-id` (pack `UNIQUE_CHIP_ID=1`, a local random seed,
  not the phone's ECID): without it the driver has no stable address, `mac-address-wifi0` is not published and MobileGestalt reports
  no Wi-Fi (root90: no Wi-Fi, Bluetooth or Cellular rows). With it (root91): the Wi-Fi row, the switch on, and opening the page sends
  a scan (Apple80211 type 10) that returns the nearby networks within 1.5 s, listed in Settings. Join (root239, a WPA2 network at
  -36 dBm, password typed with console `type`): Settings sends the join (Apple80211 type 20, cipher 6, 32-byte key), the driver
  authenticates and associates (AssocResp status 0), and 6 s later the station leaves (deauthentication reason 3); a retry repeats
  it. The driver's worker counts 0 received data frames for the whole boot, so the 4-way handshake's EAPOL frames never reach the
  supplicant (it logs no WPA state): the receive data path is the gap, not the password.
  **Corrected 2026-12-02:** it was the password (console keys arrived late or not at all while the keyboard dock rebuilt in a loop).
  With `afq=1 kvb=1` a join from Settings completes: handshake, DHCP, traffic, Settings shows it joined (root466-470,
  wifi-join-ios27.md). Later the same day: Safari pages draw (`srgb`), the network and its password survive a restart once Data
  persists (one `data-reset=1` boot per seed) and one tap rejoins; automatic rejoin is still open (wifi-join-ios27.md).
- Console `type TEXT` (`sheng-hid-keyboard.patch` on ShengHidInput, the key queue in `HidInputProbe.cpp`): NativeHidInput sends the
  text as boot keyboard reports (report 1), one key every 25 ms tick. iOS then treats the device as a hardware keyboard (no on-screen
  keyboard). In root239 a 10-character burst arrived as 7 characters; one character per command (each waits for the next tick)
  arrives whole.

## Cameras (console `camera probe [N]`, on request only)

- `package/HoujiCamera.cpp`, the iOS 16/18 port's probe ported: Titan top GDSC, BOB2, per camera vio/vana/vdig through RPMh active
  TCS 2 (Wi-Fi, touch and CPU DVFS use 0, the ADSP 1), MCLK from camcc at 19.2 MHz, reset released, then a bit-banged I2C scan and
  the chip ID registers; each camera is powered down again after its scan. Read only.
- root497 (2026-12-02), all four answer as on iOS 18: cell 0 wide 0x10/0x21 OmniVision `56 50 46` (EEPROM-like 0x51, 0x59);
  cell 1 front 0x10/0x21 OV32B `56 32 42` (0x51, 0x59); cell 2 ultra-wide 0x3d S5KJN1 `38 e1` (0x50); cell 3 tele 0x2d S5KJN1
  `38 e1` (0x54).
- **Tele sensor streams** (console `camera stream 2`, root500): the Linux S5KJN1 driver's start sequence and 4080x3072 mode
  (`package/S5kjn1Tables.h`, GPL-2.0 data kept in its own file) with the colour-bar test pattern, MCLK at 24 MHz from camcc PLL2
  (Rivian EVO, L 50 = 960 MHz; RCG source 3, divide 10, M/N 1/4; `pll2On()`). All 318 writes acknowledged; the frame counter
  (0x0005) goes 255 before, then 2, 8, 23, 44 over 1.45 s: about 30 frames a second on the MIPI lanes. With the 19.2 MHz crystal
  MCLK (`camera stream 0`: EXTCLK set to 19.2 MHz; `camera stream 1`: also the PLL multipliers scaled) the mode register reads
  streaming but the counter stays 255 (root499): the sensor's PLL does not start. Nothing receives the lanes yet.
- **Receive path, `camera capture`** (stage 3, `captureTele` in `package/HoujiCamera.cpp`): CSIPHY 1 (the tele's
  `csiphy-sd-index`) -> CSID lite 0 -> VFE lite 0 RDI 0 write master into a 16 MiB contiguous buffer, the camera's apps-SMMU stream
  0x800 given a pass-through context; values from mainline camss for SM8650 and camcc-sm8650.c; 1401.6 Mbit/s a lane, settle count
  29. root561 (kernel eea7e4e): no fault and no hang; PLL0 locked, every RCG and branch came up, SMMU stream 0x800 routed (slot 103,
  bank 67), the sensor streamed (frame counter 35), but the CSID saw nothing: RX status, buffer done, byte counters 0, buffer all
  zero. That build enabled the PHY lanes with CTRL5 0x7f, without the clock lane (CLK_ENABLE is bit 7; data lanes are bit
  2 * position: 0xd5) and without the 209 us lane delays; ff2edfc fixes both and reports the CSID packet/ECC/CRC counters, the
  captured short and long packets and the PHY status registers. root562 (ff2edfc): **the CSID receives the frames**: 224 108
  packets, 0 ECC and 0 CRC errors, long packet header DT 0x2b word count 0x13ec (5100 bytes = 4080 RAW10 pixels), RDI 0 status
  0x00e11fd8 (SOF, EOF, epochs, RUP done; no error bit of the 880 masks), CSIPHY 1 version 0x40010000, CSID 0x30000004. The VFE lite
  write master wrote nothing (buffer zero, no buf done). root564 (f16042a, both streams 0x800 and 0x820 routed, banks 67 and 66):
  the same, and no SMMU global fault before or after, WM 0 enabled with the right address: the IFE lite issues no writes at all.
  2d6203c dumps its top, bus and WM registers around the capture. root566: the CSID RDI 0 status decodes (cam_ife_csid880.h
  path_irq_desc) as CAMIF SOF/EOF, INPUT SOF/SOL/EOL/EOF, FRAME_DROP SOF/SOL/EOL, epochs and RUP done. root568 (79c75ab: no
  drop/crop enables, nothing-dropped patterns) is unchanged. The IFE lite's top IRQ status 1 (0x20; vendor `cam_vfe_lite78x.h`,
  whose offsets are from the CSID lite base, so 0x1000 more than ours) goes 0 -> 0x4, **RDI 0 SOF, but no EOF**: the frames reach
  the IFE lite and the first one never ends; the write master writes nothing and no SMMU fault is recorded. The likeliest reading is
  that its first AXI writes do not complete (the CSID then drops the later frames). Mainline also votes the camera NoC path
  (`cam_hf_qtb`: MASTER_CAMNOC_HF to EBI1), which this code does not. 696ab34 turns on the IFE lite's diagnostics (diag sensor
  status, top debug with the RDI 0 state, bus and WM status) to locate the stall. root570 (9c26743): diag sensor status stays 0,
  top debug 0x60 0x7df -> 0x5de and the RDI 0 nibble of 0x68 5 -> 0, the bus IRQ mask keeps only bits 26-31 (0xdc000000) and its
  status stays 0, WM 0's address register still holds the start address: no byte moved. root572 (c8566f2, BCM MM1 enabled, the
  camera NoC port: mainline icc sm8650.c `bcm_mm1` has `qnm_camnoc_hf`): unchanged. Not yet tried: the CAMNOC's own setup (CPAS
  programs camnoc QoS/flush registers), the IFE lite's CDM/RUP path beyond the CSID's RUP/AUP, and the camera NoC's other votes.
  root573 (3adbc93, the CAMNOC Q-channel of the CPAS top, vendor `cpastop_v880_100.h` qchannel_ctrl 0x5c / status 0x60, CPAS top
  0xac13000 from the handset's `qcom,cam-cpas` node; ICP clock on as the errata asks): ctrl 1 but status 0, **QACCEPTN never
  asserted: the CAMNOC itself was not running**. The handset's cam-cpas clock list has more than mainline's: cpas_fast_ahb (fast AHB
  RCG 0x10018), camnoc_axi_nrt 0x13284, camnoc_dcd_xo 0x13290, camnoc_xo 0x13294, cpas_core_ahb 0x132d0, gcc_camera_sf_axi 0x2601c.
  **root574 (ad5f53a, those clocks): the Q-channel accepts (status 1), and the first frame is written to memory**: IFE lite top
  status RDI 0 SOF and EOF (0xc), CSID buf done for lite RDI 0, WM 0's address status advanced, 576 990 non-zero bytes in the first
  MiB, the first pixels 0x3ff (the colour bars' first bar is white), the last row white too; no SMMU fault, 0.65 s from RDI start to
  buf done (the sensor's first frame). 10cba07 samples each of the 8 bars on rows 0-3 for both line pitches.
  **root576: the frame is the S5KJN1 colour bars, exact**: with a 5104-byte line pitch (16-byte aligned) rows 0/2 and 1/3 agree; row
  0 even/odd columns are G and R, row 1 even/odd B and G (GRBG), each 0x3ff or 0 across the 8 bars as white, yellow, cyan, green,
  magenta, red, blue, black need. FRAME_INCR is now 0 (with the frame size, a second frame went 15.7 MB past the 16 MiB buffer).
- **Streaming and the frames service** (027b8af..cde084e): `camera capture`'s path alternates the write master between two 16 MiB
  buffers (address and register update after each buf done, the finished buffer cleaned from the caches and published), polled with
  1 ms sleeps. `package/HoujiCameraService.cpp`: a plain IOService named HoujiCameraFrames (IOUserClientClass
  HoujiCameraFramesClient: start, state, stop, the two buffers mapped read only), published by the late display probe with `hcf=1`
  (opt-in). houjicamd (d982495) opens it when its stream starts and converts the newest frame (16:9 crop, one GRBG quad an output
  pixel, BT.601) into its 1280x720 420v buffers, synthetic bars without it. root580/581/582: "HOUJI CAMERA FRAMES: service
  published"; no client has started the stream yet (the session does not run, below).
  - **Prelink budget**: the native __DATA_CONST (vtables, metaclasses, pointer tables) must end within its pages: with the stream code
    and two new classes it was 248 bytes over, the local prelink failed (`ValueError: Native __LASTDATA_CONST ... overlaps a retained
    segment`) and the chain packed a stale kernel anyway (root578: hung at the bootloader's "exiting boot services"; root579: 55 MB
    image refused). Fixed by the plain IOService (one vtable less) and a mutable dispatch table: 0x578 bytes left. Chains now stop
    when mac.sh fails, prelink included.
  - **The phone's bootloader then refused every image** ("Failed to load/authenticate boot image: Load Error"), root577's known good
    one too, and recovery did not start, across bootloader restarts, a power cycle and a cable change. With the user's explicit
    go-ahead, the stock OS3.0.303.0.WNCTWXM `vendor_boot`, `dtbo` and `boot` (private/stock-boot) were flashed to slot a; root577
    booted at once. Likely the corrupt root578 kernel wrote over vendor_boot/dtbo (not proven).
- **iOS client admission**: cameracaptured interrupts a daemon's session with VideoDeviceNotAvailableInBackground (reason 1, root577)
  unless the client is on CMCapture's allow-list (`-[FigCaptureClientApplicationStateMonitorClient _setUpClientInfoWithAuditToken:]`:
  a non-standard client whose identifier is in the set built at 0x1b0953608 (fatool, dockaccessoryd, nearbyd, CheckerBoard ...) is
  client type 6, else 7 = background). The identifier is the **code-signing identifier** (an Info.plist identifier and a launchd
  label did not change it, root580/581). Test stand-in only: houjicamtest is signed and labelled `com.apple.fatool` (a factory tool
  this image does not ship; build-camera-userspace.py checks no job has the label). root582: no interruption any more; the session
  fails to start with AVFoundation -11800 / OSStatus -16401, not yet traced.
  - root583 (houjicamtest: input-priority preset with the device's 1280x720 420v format, stabilisation off): the -16401 is
    `FigCaptureSessionParsedConfiguration.m:1445` err -12780 in `-[FigCaptureSessionParsedConfiguration
    _parseConfiguration:clientSetsUserInitiatedCaptureRequestTime:restrictions:]`: a connection whose media type is not in the
    restrictions' `allowedConnectionMediaTypes`. A non-standard client gets restrictions only with the
    `...nonstandard-client.allowed-media-types` entitlement, a dictionary keyed by AVMediaType constant names (facemetricsd:
    {AVMediaTypeMetadataObject: [AVMetadataObjectTypeTrackedFaces]}); dockaccessoryd has none. houjicamtest's array ["vide"] admitted
    no connection; without the entitlement (root584) **the session runs** (`AVCaptureSessionDidStartRunningNotification`, running 1).
  - root584-586: no frames; houjicamd is never asked to start its stream. cameracaptured builds the session's camera source pipeline
    only after its start-up prewarm (`FigCaptureCameraSourcePipeline` ~50 s after the session started, root585), and it restarts every
    ~30 s (the MPSImageAreaMax nil-source abort): within 180 s (root586) no instance got as far as starting the extension's stream.
    The abort is the blocker: `-[CIImageProcessorInput metalTexture]` is nil with no Core Image log, so neither of its logged cases
    (multi-plane surface, unsupported format); gpu71 (c94ca63) logs the input's region, surface and format when it is nil.
  - houjilog drops many events under load (825 "dropped" in root585): its filters keep cameracaptured's errors and the info lines
    about sessions, graphs, streams, sources and starts, and the cmio subsystem.
  - root587-589 (gpu71-73, diagnostics in the plugin): the nil input is a plain 132x256 `'2C0h'` IOSurface (Core Image's RGh, Metal
    RG16Float, whose format info passes) with no cached texture; the plugin's `newTextureWithDescriptor:iosurface:plane:` is never
    called (no surface refusal logged). `_CIMetalTextureCreateFromPaddedIOSurface` refuses it first: the surface's row is 544 bytes
    and the device answered 64 for `iosurfaceReadOnlyTextureAlignmentBytes` (16 for `iosurfaceTextureAlignmentBytes`, 2D limit
    16384x16384). The plugin answered the read-only alignment with the linear alignment of RGBA16Float (64).
  - Fix (84f2d34, `adrenometal-zzzzzzzzzzzzzzzz-iosurface-alignment.patch`, gpu74): the read-only alignment is the IOSurface one
    (16). root590: no nil texture, no MPSImageAreaMax abort.
  - root590: cameracaptured still restarts every ~30 s, with nothing in its stderr. Each instance dies as the kernel logs
    `process cameracaptured[N] crossed memory high watermark (150 MB)`: the `InactiveHardMemoryLimit` of its entry in
    `com.apple.jetsamproperties.D93.plist` (ActiveSoft 4310 MB, priority 140). It counts as inactive while a session runs, so
    memorystatus kills it at 150 MB (a fatal limit prints no "exceeded mem limit" line, unlike lsd's non-fatal one). Its graph
    (~50 s after the session starts) is never reached. root591: houjicamtest logs its band, state, limits, dirty flags and
    footprint every 5 s, and raises the inactive limit of each instance (a test stand-in until the inactive state is explained).
  - root591: the console's `vm` counted 6 per-process-limit kills; cameracaptured held 169 MiB of GPU buffer objects. houjicamtest's
    priority-list read failed (EINVAL: memorystatus_control takes at most 64 KiB, MEMORYSTATUS_BUFFERSIZE_MAX).
  - root592-596: cameracaptured is dirty-tracked (memorystatus state 0x8): clean it is inactive (150 MB fatal), dirty (0x5) active
    (4310 MB soft); it toggles between the two. With its inactive limit raised it stayed up whole boots (footprint 280-420 MB, of
    which ~314 MiB GPU buffer objects).
  - Device discovery races cameracaptured's publication of houjicamd's device (2-20 s after it connects): a client that asked first
    saw no device for 120 s, in fresh or kept discovery sessions (root592, root595). houjicamtest re-executes itself after 30 s.
  - root594: a stackshot of cameracaptured during its silence shows every thread idle (nothing hung). houjilog streamed debug
    messages and diagnosticd dropped ~1650 events; with info only (b695a35) ~650.
  - root596: **the graph build fails**. ~40 s after StartRunning, `BWFigCaptureStream` sets `VideoOutputHandlers` on the CMIO
    extension stream with {PrimaryScaler, Depth}; `CMIOExtensionFigCaptureStreamSetProperty` returns -12780 for any of SecondaryScaler,
    Raw, HueMap, ProResRaw, StillImageIntermediateTap, StillImageQuadra, StillImageRaw, Depth, PointCloud. The source pipeline
    tears the graph down and the session goes back to Idle, so houjicamd's stream is never started. `csp_configureMultiStreamCameraNode`
    enables the depth output when the depth type is 1 or 2 and a flag from `_buildMultiStreamCameraSourcePipeline` is set; which
    configuration sets them is being traced.
  - **Root cause & fix of the -12780 Depth teardown (`5dd9fb6`, `4c3a40a`, `5b40838`, `9fd247a`):** `___FigCaptureIsRunningInVirtualization_block_invoke`
    reads `kern.hv_vmm_present` (`1` on houji because `vmm-present = 1` in `board.toml` is needed by `watchdogd`), so
    `_FigCaptureExternalCameraReplacesBuiltIn` remaps houjicamd's CMIOExtension device to built-in `Wide` (`deviceType = 2`,
    "Back Camera"). `-[BWMultiStreamCameraSourceNode _registerStreamOutputHandlers]` then hits an unconditional special case for
    `"Depth"` (bitmask `0x1ffe7ffc` on `_captureDeviceType`: all camera types except `External=15` and `Continuity=16`), adding
    `"Depth"` to `VideoOutputHandlers` even when absent from `SupportedOutputs`, which `_CMIOExtensionFigCaptureStreamSetProperty`
    unconditionally rejects with `-12780`. Fixed with a minimal `arm64e` MediaCapture plugin (`camera-ios/houjicamplg.m`, installed
    as `/System/Library/MediaCapture/H6ISP.mediacapture` via a `hcf=1` union mount in `patches/xnu/houji-wifi-userspace.patch` and
    loaded when `package/HoujiCameraService.cpp` publishes `AppleH6CamIn`, without exporting `H6ISPCaptureDeviceCreate`). It hooks
    `-[BWFigCaptureStream setProperty:value:]` to strip `"Depth"` from `"VideoOutputHandlers"` when `"Depth"` is not in the active
    format's `SupportedOutputs` (`root601`: `rc=0`, graph starts).
  - **CMIOExtension TCC start-stream gate (`9a7de8c`, `a00de27`, `root603`):** After `authorizedToStartStreamForClient:` returned
    YES (`root601`/`root602`), `-[CMIOExtensionProvider startStreamForClientID:streamID:reply:]` called
    `-[CMIOExtensionClient authorizationStatusForMediaType:'vide']` (`TCCAccessPreflightWithAuditToken`), which stalled because
    `houjicamd` lacked `com.apple.private.tcc.manager` / `com.apple.private.tcc.manager.check-by-audit-token`. Adding those
    entitlements unblocked `startStreamAndReturnError:` (`video auth status 3`). `root603` (seed `leanlc125`): end-to-end streaming
    verified — kernel streamed 130 S5KJN1 colour-bar frames (`0` ECC/CRC/SMMU errors, `0` empty polls), `houjicamd` converted 83
    kernel frames to 1280x720 `420v`, and `houjicamtest` received 80 frames (`samples 210 144 82 16`) with clean `stopRunning`.
  - **Live S5KJN1 scene & real jetsam fix (`5ab0d8a`, `root604`, seed `leanlc126`):** `houjicamplg` now holds an
    `os_transaction_create("org.unixnu.houjicam.active")` inside `cameracaptured` so XNU keeps it dirty (`ActiveSoftMemoryLimit`
    4310 MB instead of `InactiveHardMemoryLimit` 150 MB), and the `SET_MEMLIMIT_PROPERTIES` test stand-in was removed from
    `houjicamtest`. `package/HoujiCamera.cpp` switches the iOS live stream (`streamMd != nullptr`) from colour bars (`0x0600=2`) to
    live sensor output (`0x0600=0`, `0x0202=0x0c00`, `0x0204=0x0080` 4x gain), keeping colour bars for console probes. `root604`:
    `cameracaptured` stayed alive the entire boot (`inactive 150/1` untouched, `limit 4310 MB`, `dirty 0x5`, footprint 178–411 MB,
    peak 68.4 C); kernel streamed 74 live S5KJN1 frames (`0` ECC/CRC/SMMU errors, `0` empty polls); `houjicamd` delivered 54 live
    frames; `houjicamtest` received 60 frames (`frame 30: samples 31 33 34 30`, `frame 60: samples 32 33 34 30`, clean `stopRunning`).
  - **Native `Camera.app` & standard `AVFoundation` APIs (`430a741`, `root606`–`root625`, seeds `leanlc127`–`leanlc135`):**
    - `430a741` added `IODeviceTree:/arm-io/isp` (`camera-rear=1`, descriptive-only, gated by `hcf=1`) and `board.toml`
      `[adt.product.camera.u32]` (`video-cap=1`, `rear-max-video-fps-720p=30`) so `libMobileGestalt` reports rear/video camera
      capabilities and SpringBoard displays the native `Camera.app` icon (`root606`).
    - On first launch (`root607`, `crashlog=Camera`), `Camera.app` threw `Unsupported format ((null))` inside
      `-[AVCaptureFigVideoDevice _setActiveFormat:resetVideoZoomFactorAndMinMaxFrameDurations:sessionPreset:]`:
      `-[AVCaptureSession deviceFormatForSessionPreset:device:]` requests `'420f'` (`kCVPixelFormatType_420YpCbCr8BiPlanarFullRange`)
      for `AVCaptureSessionPresetHigh` and `AVCaptureSessionPresetPhoto`, and `deviceFormatForSessionPreset:sourceVideoFormat:` only
      falls back across pixel formats for `AVCaptureDeviceTypeExternal` (not `BuiltInWideAngleCamera`). Updating `camera-ios/houjicamd.m`
      to advertise both `1280x720 '420f'` (full-range BT.601) and `1280x720 '420v'` (video-range BT.601) fixed `Camera.app` launch and
      live viewfinder streaming (`root608`, `root611`, `root612`: live S5KJN1 viewfinder rendered in native `Camera.app`, green privacy
      dot lit, `VIDEO | PHOTO | PORTRAIT` modes).
    - **Standard Camera APIs (`root615`, `root620`, `camera-ios/houjicamtest.m`):** `AVCaptureSessionPresetPhoto` +
      `AVCaptureVideoDataOutput` (`1280x720 '420f'`, 37–49 live frames) + `AVCapturePhotoOutput` (`capturePhotoWithSettings:delegate:`)
      verified end-to-end: `photoOutput` reports `codecs=[jpeg]`, `fileTypes=[public.jpeg,public.tiff]`, `livePhotoSup=1`,
      `movieRecSup=1`, `maxDims=1280x720`, and delivered a `1280x720` JPEG (`37,935` bytes in `root615`, `37,675` bytes in `root620`,
      `error none`, ~160 ms).
    - **Native `Camera.app` shutter capture (`root613`–`root625`):** Because houji has no AppleAVE hardware HEVC encoder,
      `AVCapturePhotoOutput.availablePhotoCodecTypes` offers `[jpeg]` only; `Camera.app` defaulted to HEIC (`hvc1`) and threw in
      `-[AVCapturePhotoOutput beginMomentCaptureWithSettings:delegate:]`, and on first launch `CAMUserPreferences` ran its one-time
      SpatialOverCapture upgrade (`CAMUserPreferenceDidPerformSpatialOverCaptureHighEfficiencyUpgrade`) resetting encoding back to HEIC.
      Seeding `mobile/Library/Preferences/com.apple.camera.plist` with `CAMUserPreferenceCaptureEncodingBehavior = 1` (Most Compatible
      JPEG) and `CAMUserPreferenceDidPerformSpatialOverCaptureHighEfficiencyUpgrade = True` (`leanlc135`, `root625`, no API-violation
      pardon) allowed tapping the shutter button in native `Camera.app` without crashing, populating the photo thumbnail and keeping the
      live S5KJN1 viewfinder running.
    - **Production reliability, image quality & Wi-Fi + touch (`4bfc894`–`edc27ff`, `root627`–`root634`, seed `leanlc138`):**
      - Moved `kCameras` and console name tables to `__DATA,__data` (`942697b`) so the kernel links with `HOUJI_WIFI_LINK=1` within
        the `0x120000` `__DATA_CONST` prelink budget (`en0` WCN7850 Wi-Fi 7 up in 980 ms); defaulted `tp=1` (1 ms touch poll + frame
        drain) in `HoujiTouch.cpp` (`2ab0e45`).
      - Prevented `houjicamd` idle jetsam kills between sessions (`2ab0e45`: `com.apple.private.memorystatus`, 128 MB task limit,
        `os_transaction_create`, `houjicamtest` `RunAtLoad=False`).
      - Pre-allocated the two 16 MiB physically contiguous DMA frame buffers at boot in `HoujiCameraService.cpp` (`ef502a7`,
        `buffers 2/2`), fixing late `Camera.app` opens that previously failed with `kIOReturnNoMemory` (`0xe00002bd`) once RAM fragmented
        and fell back to synthetic colour bars (`root633`).
      - Added `kIOReturnBusy` retry on quick stream restarts, 16-column edge crop, black-level subtraction, auto-gain, Gray-World AWB,
        and 3-channel sRGB gamma LUTs in `houjicamd.m` (`4bfc894`, `edc27ff`), plus bumped S5KJN1 exposure/gain (`0x0202=0x0f00`,
        `0x0204=0x0100`). Verified in `root634` (`hcf=1` mounting `H6ISP.mediacapture`, `houji_l3=0`): late `Camera.app` open at
        `222 s` started in 3 s (450 frames, 0 empty polls), shutter capture populated the real photo thumbnail with neutral white
        balance and no edge artifacts, and closing + 25 s idle + reopening restarted the live stream in 2 s.
      - **Live viewfinder updates (`root635`–`root641`, seed `leanlc140`):** `Camera.app` preview previously froze on frame 1
        (`0 / 1,400,000` pixels changed over 5 s in `root634`/`root635`) even while kernel DMA (`rawSum`) and `houjicamd` (`ySum`)
        updated at 30 fps (`root636`): `BWImageQueueSinkNode` defaulted to `syncStrategy=3` (`_displayTimeSyncedWithFramePTS:`) +
        `fenceSupportEnabled=1`, which schedules `CAImageQueue` display times against hardware VSync timestamps not emitted by the
        GOP framebuffer. Hooking `setSyncStrategy:` → `0` (immediate) and `setFenceSupportEnabled:` → `NO` in `houjicamplg.m` fixed
        live updates (`root641`: `1,338,609 / 1,400,000` viewfinder pixels updated over 4 s, AE converged smoothly to sharp,
        neutral-WB live video).
      - **YUV `IOSurfaceUseCount` fix, motion-glitch fix, multi-camera & zoom switching (`a617d62`–`a32ff93`, `root657`–`root677`, `gpu75`, `leanlc167`):**
        - `scripts/adrenometal-zzzzzzzzzzzzzzzzz-yuv-no-usecount.patch` (`a617d62`, `gpu75`) skips `IOSurfaceIncrementUseCount` on
          multi-plane YUV textures in `-[NBTexture countUse]`, eliminating `CVPixelBufferPool` starvation (`0` drops across 660+
          continuous live frames in `root657`–`root658`).
        - Write-combined `IOSurface`s (`kIOSurfaceMapWriteCombineCache = 4 << 8`) + `dsb sy` + 4-thread `dispatch_apply(4, ...)`
          `1280×960` 4:3 demosaic (`6b61d63`, `2a9923c`, `root661`–`root677`) eliminated 64-byte CPU cache-line motion stripes and cut
          demosaic time to 3.6–14 ms/frame.
        - Generalized `package/HoujiCamera.cpp` and `package/HoujiCameraService.cpp` (`257d354`–`caf0c32`) for all 4 physical camera
          cells (`0..3`), dynamic CSIPHY/camcc clocks, runtime userspace sensor table loading (`selector 3`), `camera-front=1` on
          `/arm-io/isp`, and 24 MiB DMA buffers; defaulted `houji_l3=0` in `HoujiCpuDvfs.cpp` (`96372f5`).
        - **3 of 4 physical cameras verified live in native `Camera.app` (`root662`–`root677`, `leanlc167`):**
          - **Tele (`cell 3`, S5KJN1, CSIPHY 1, D-PHY):** live at `2×` (`4080×3072` RAW10, 0 ECC/CRC errors).
          - **Ultra-Wide (`cell 2`, S5KJN1, CSIPHY 2, D-PHY):** live at `1×` (`4080×3072` RAW10, 0 ECC/CRC errors, sharp full-desk FOV).
          - **Front (`cell 1`, OV32B40, CSIPHY 4, D-PHY):** live via Front/Back flip (`3264×2448` RAW10, BGGR, 180° flip, `Position=2` / `PortTypeFront`).
          - **Live zoom switching & Front/Back flip (`root677`):** `houjicamplg.m` hooks `BWFigVideoCaptureDevice` (`setZoomFactor:`,
            `rampToVideoZoomFactor:withRampType:rate:duration:commandID:`, `rampToVideoZoomFactor:withTuning:commandID:`) and
            `BWZoomCommandHandler`, publishing requested zoom via sandbox-safe `<notify.h>` (`org.unixnu.houjicam.zoom`). `Camera.app`
            switches `2× (cell 3) ↔ 1× (cell 2)` in **~102 ms** and Back ↔ Front (`cell 1`) in **~158 ms** with zero synthetic bars.
        - **Cell 0 (`wide`, OVX9000, CSIPHY 5, 3-trio C-PHY) — SOLVED (`59ce1eb`–`8377008`, `root678`–`root691`, `leanlc171`):**
          - Enabling **`EPD_MODE` (`BIT(8)` = `0x101`)** in `CSI2_RX_CFG1` (`0x204`) for C-PHY eliminated `ERROR_CPHY_EOT_RECEPTION`
            and `ERROR_UNBOUNDED_FRAME`, delivering `bufdone=1`, `ecc=0`, `crc=0`, and full `4096×3072` **MIPI RAW14 (`DT=0x2d`, `WC=7168`,
            24 MiB DMA buffers, `3.0 Gsps`, `settle=32`, `cdr=0x17`, RGGB)** frames (`root678`–`root679`: `nonzero=973573`, live `1×`
            in native `Camera.app` at `6.1 ms/frame`).
          - Eliminated the 2–5 frame VFE WM0 bus overflow (`vfe 0228=0x40000000`, `0264=1`) in `8377008` + `leanlc171` by mapping the
            DMA stream buffers `kIOMapReadOnly | kIOMapWriteCombineCache` (removing the 22 MiB/frame `dc civac` loop), adding WM0/RDI0
            bus-violation recovery in `streamLoop`, and raising OVX9000 `HTS` (`0x380c/0x380d` `900 → 1400`) to reduce active-frame burst
            bandwidth. Verified in `root691`: continuous 15+ s streaming (`153.493`–`168.508`, zero timeouts) with natural warm RGGB
            colors and razor-sharp 1× viewfinder (`screen691_back2x.png`).
          - **All 4 physical cameras on Xiaomi 14 (`houji`) are now hardware-verified:** Wide OVX9000 (`cell 0`, `1×`), Tele S5KJN1
            (`cell 3`, `2×`), Ultra-Wide S5KJN1 (`cell 2`, `0.6×`), and Front OV32B40 (`cell 1`, flip button).
- On the iOS side: CMCapture (mediaserverd) takes CoreMediaIO extension devices
  (`FigCaptureCMIOExtensionSessionDeviceDelegate`); providers are launchd daemons found through the launch event
  `com.apple.cmio.registerassistantservice.system-extensions.matching` (`CMIOExtensionBundleIdentifier`), as ContinuityCaptureAgent
  on this image is, with `CMIOExtensionMachServiceName` in its Info.plist and `com.apple.private.cmio.extension.configuration`.
- **iOS side, stage A1** (`camera-ios/houjicamd.m`, `camera-ios/houjicamtest.m`, `scripts/build-camera-userspace.py`, run on the
  Mac): houjicamd is a CMIOExtension provider (one device "Houji Camera", a 1280x720 420v stream of synthetic colour bars at 30 fps)
  started by launchd through that launch event; houjicamtest lists the capture devices and runs an AVCaptureSession on it. Both sit
  in `/usr/libexec` through the `wifi-userspace` mount (`ngpu/wifi-bin`), their jobs merged into the seed's launchd cache, their
  hashes in the trust cache (seed leanlc58). The capture server is cameracaptured (iOS 27 has no mediaserverd; its job excludes
  only HomePods); the board disables it (`PE_builtin_boot_args` disable-jobs), so camera boots pass `disable-jobs=x` to override.
  root501: cameracaptured found the provider and connected (`client connected: pid 61`), then crashed and restarted every ~6 s
  ("Process crashed: cameracaptured. Too many corpses"; no crash reports on this seed), each new instance connecting again;
  houjicamtest (camera access granted) saw only the configured "Back Camera" (built-in wide angle), never "Houji Camera". Next:
  why cameracaptured dies.
- root502 (leanlc59, USB transport, property requests logged): cameracaptured asks provider, device and stream properties (all
  answered), asks again about 5 s later and dies a second after: unrelated to the answers. root504 with `crashlog=cameracaptured`
  (`patches/xnu/houji-crash-log.patch`, opt-in: a named process's fatal exit as kernel lines; the seed writes no crash reports,
  the kernel's corpses run out on widget crashes first): SIGABRT from an uncaught exception (libc++abi `failed_throw`,
  `_objc_terminate`, `abort_message`) thrown in CMCapture's `FigCapturePreloadShadersInternal` block (`PrewarmThreadSafeSBPs`),
  the capture stack's Metal shader preloading at start; shared cache slide 0x175bc000 (the only one placing all 20 return
  addresses after a call). The preload mask is the CoreMedia preference `preload_shaders_mask` (domain com.apple.coremedia,
  default -1); seed leanlc61 sets it to 0 for mobile. root505 (leanlc61): cameracaptured still restarts every ~6 s; the crash
  log of that seed is not taken yet (the board's USB connector dropped root506 at boot).
- root507-510: the exception is `-[NBFunctionConstant required]: unrecognized selector` (the AdrenoMetal function constants
  answered only `-isRequired`); `scripts/adrenometal-zzzzzzzzz-fc-required.patch` (gpu52; the Mac's GPU build applies an explicit
  patch list, which now names it) ends it: no exception on root509/510. The mask preference does not gate the crashing part:
  `PrewarmThreadSafeSBPs` runs at the end of the preload block whatever the mask.
- **Unified log** (`camera-ios/houjilog.m`, seed leanlc66+): a root daemon streams the camera processes' os_log through
  LoggingSupport's live stream (diagnosticd; entitlement `com.apple.private.logging.stream`) into `/private/var/tmp/houjilog.log`,
  and Data's `preferences/Logging` (what `/Library/Preferences` links to) makes the cameracapture, coremedia and cmio subsystems
  public at debug level. Many events are still dropped while cameracaptured starts. `OS_ACTIVITY_DT_MODE` gave nothing (root512).
- What the log shows (root515/516): cameracaptured receives the CoreMediaIO device change, creates a FigCaptureDevice for houjicamd's
  device 6B6F7568-... (stream "Houji Camera", position back; "did not find front wide camera") and, there being no ISP camera,
  publishes it as the default built-in device: AVFoundation's single "Back Camera" (`built-in_video:0`, wide angle, Apple Inc.)
  with seven 420v formats from 192x144 to houjicamd's 1280x720, all 30 fps, is houjicamd's device. houjicamtest (now taking the
  first device when none is named "Houji Camera") opens it on root516, but the session does not run (`isRunning` 0, no frames, no
  runtime error): cameracaptured kept restarting (pids 61, 378, 434, 448 within about 3 minutes).
- root517 (`crashlog=cameracaptured`, Data resumed): SIGTRAP every ~20 s, `brk #1` in `CIKernelReflection::consolidate`
  (a libc++ bounds trap: the kernel string's reflection has more arguments than the Metal function's) under
  `+[CIKernel kernelWithString:fromMetalLibraryData:]`, `-[CIImage imageByApplyingFilter:...]`, `PrewarmThreadSafeSBPs`,
  `__FigCapturePreloadShadersInternal_block_invoke_2`; slide 0x1d240000 (13 of 15 return addresses after a call). Core Image
  reflects a -cikernel function through `-[MTLFunction arguments]` and `returnType` (Metal's `_MTLFunctionInternal` reads them
  from the metallib's public metadata); AdrenoMetal's NBFunction lacks both and its missing-selector fallback answers nil.
  Seed leanlc67 sets `CI_ENABLE_METAL_GPU=0` in cameracaptured's environment (Core Image reads it with getenv) as a first
  workaround; the real fix is the two selectors in the plugin. Not verified yet: the board's USB connector dropped root518.
- root518/519: with `CI_ENABLE_METAL_GPU=0` cameracaptured aborts instead (`Assertion failed: (self.coreImageLibrary), function
  -[UniLibrary initWithDevice:metalOnly:]`), so the variable is gone again. `scripts/adrenometal-zzzzzzzzzz-ci-reflection.patch`
  (gpu53/gpu54) gives NBFunction `-arguments` and `-returnType` from Metal's own function of the same library data (the base
  `_MTLDevice`'s `newLibraryWithData:error:`, whose library builder only parses the metallib); with `NMB_LOG_STDERR=1` it reports each
  answer and every selector the plugin lacks on stderr. houjicamtest (root523) shows NBFunction now answers as Metal does for
  Core Image's own kernels (ci_filters `_radialGradient`: 4 arguments, float4).
- The trap remains (root520-526): the function is `_pf_highKey` of `/System/Library/CoreImage/PortraitFilters.cifilter/
  portrait_filters.metallib`, a visible (stitchable) Core Image kernel, prewarmed by `+[BWCoreImageFilterRenderer
  prewarmPortraitFilterVersion:semanticStyleFilters:]` from `PrewarmThreadSafeSBPs`, gated on the MobileGestalt answer
  `DeviceSupportsPortraitLightEffectFilters`. Metal answers a visible function's `-arguments` only through the GPU vendor's compiler
  backend (`-[MTLCompiler reflectionWithFunction:...]`, a reflection-only function compile; `-[_MTLDevice compiler]` is nil here):
  Metal's own function object and the plugin's both answer 0 arguments (root529), and the metallib's per-function reflection buffer
  (RBUF, an `AIRR` flatbuffer) holds only the name. Without effect: `CI_USE_MTL_DAG_FOR_CIKL_SRC=0`,
  `CI_SKIP_PREWARMING_SDOF_RENDERING=1`. The parameters are in the kernel's AIR metadata (`!air.ci`), which metal2vulkan-air already
  decodes (`AirAbi::core_image_kernels`: role, type name and name per parameter); the bridge does not expose it yet.
- gpu55/gpu56 (`scripts/m2v-houji-ci.patch`, metal2vulkan's `Function::core_image_kernel` and the runtime's
  `Library::core_image_kernel`; the bridge's `nmb_library_core_image_kernel`; the frontend makes Metal's own `MTLBindingInternal`
  objects in the shape Metal states for ci_filters' kernels: type 18, read-only, index 0, an `MTLTypeInternal` of the data type or an
  `MTLStructTypeInternal` of a struct's name). PortraitFilters' kernels are `!air.visible` functions (metallib `TYPE` 4), so gpu55 found
  nothing; gpu56 reads their `air.visible_input`s. root534 (leanlc81): `_pf_highKey` answers 2 arguments (float4 `im`, float `str`),
  `_pf_kickLightKernel_pos` 11, and the reflection trap is gone; cameracaptured now ends on an uncaught exception instead
  (`-[__NSPlaceholderDictionary initWithObjects:forKeys:count:]: attempt to insert nil object from objects[0]`), whose stack is not
  taken yet (the USB connector dropped the phone after root534).
- root535-547, one fix at a time (each a short boot with the phone cooled; root538 reached 71.6 C with cameracaptured restarting):
  - the dictionary's nil was `CIPortraitLightingSide`'s output: its CIKL kernel source has 10 parameters, the stitchable function 11,
    the last a `coreimage::Destination` the AIR lowers to `float2`; gpu58 names a struct argument from its stitching helper
    (`metal::_stitching_traits_impl<coreimage::Destination>`), and the filter makes an image (root541);
  - Core Image then refused CCPortrait's kernels ("unsupported type for the parameter 'emulate_sRGB'"): a `coreimage::Sampler` is
    lowered to several parameters, so the inputs did not line up; gpu59 takes the MSL arguments from the stitching info (one per
    argument, its type demangled: `constant blurmap_refinement_shader_params&`, `coreimage::Sampler_h`, `half4`, ...) (root543);
  - cameracaptured then aborted in `+[CIMorphologyProcessor processWithInputs:...]`: `[MPSImageAreaMax apply...] source may not be
    nil` (root544, crash log). gpu60 drops heap options outside Metal's fields (Core Image asks `0x600200`) instead of refusing the
    heap; gpu61/62 send each stitched function module once and name a renamed function (`_pf_portraitSpotKernel_1`) by its library
    symbol in the DAG (`scripts/adrenometal-zzzzzzzzzzz-heap-options.patch`, `...-stitch-dedupe.patch`). The stitching errors are
    gone (root547); the MPS abort is not, and cameracaptured still restarts every ~30 s.
  - houjicamtest (root548/549): Core Image renders through the system device give zeros (a constant colour, CIColorControls, a blur,
    CIMorphologyMaximum, `render:toBitmap:`), and a `CIRenderTask` it waits for did not complete within a minute; root550 (no reset)
    reached 74 C and the guard parked it. Core Image's own GPU work not completing in a client is the next question.
  - root551 (cameracaptured left disabled by the board): the same four renders complete with the right pixels (128 102 77 255, grey
    107, the blur and the morphology 127 102 76 255). root552 (cameracaptured on): `gpuf` counts 3 GPU hangs by 162 s and 6 by 206 s,
    guilty pid 61, then 361 (cameracaptured instances), no SMMU faults. cameracaptured's start-up prewarm submits GPU work that hangs
    the Adreno; the hung command buffers fail, which is how the MPS source ends nil, and it also stalls other clients' work.
    `FigCapturePreloadShaders` is called unconditionally from cameracaptured's main, and what `PrewarmThreadSafeSBPs` prewarms comes
    from `CMCapture.framework/D93/CameraSetup.plist` (system volume). Which shader hangs is not identified yet.
  - Narrowing it (gpu63-gpu67, `adrenometal-zzzzzzzzzzzzz-hang-names.patch`, all only with `NMB_LOG_STDERR`): no command buffer
    *fails* on a hang (the kernel's recovery replays the ring; root553/554). The GPU job timeline (root557) shows the guilty job, pid
    61 at low priority, with no GPU time stamped and retired ~2.9 s later by the recovery. The event-wait report (gpu66/67) shows no
    wait that its event had not reached. root560 (gpu67, seed leanlc98; 4 hangs by 167 s, guilty pid 61, no SMMU faults): the one
    slow command buffer is **`MinFilter2HRadiusAboveLogCutoff`, 6513 ms**, and it is followed straight away by the
    `[MPSImageAreaMax apply...] source may not be nil` abort. That is MPSImage's morphology minimum for a wide radius
    (`MPSImage.framework/default.metallib`): `MinMaxFilterImpl` fills threadgroup memory in loops that step by `threads_per_threadgroup
    * 4` (a scalar `ushort` argument), with threadgroup barriers in uniform loops. Not yet known whether the translation stalls (for
    example a zero step) or runs correctly but far too slowly. The same boot also refused one compute pipeline for its threadgroup
    memory size (`Unsupported ThreadgroupMemorySize`); which one is not logged yet. Earlier boots' interleaved runs (root559) are void.
  - **Cause and fix of the hang** (gpu68 logs the MPS min/max filter dispatches; root563): MPS passed `stride_size` 0xffffff80 (-128)
    and set 0 bytes of threadgroup memory. It sizes that storage from the private `maxComputeThreadgroupMemory`, which the runtime
    leaves unanswered (Metal's 65536 is twice the public length on Apple's GPUs) and the plugin answered 0; 0 / 4 - 128 is the stride,
    and the outer loop, which subtracts it until nothing is left, never ended. `adrenometal-zzzzzzzzzzzzzz-tg-memory.patch` answers
    the public `maxThreadgroupMemoryLength` (32768) instead. root565 (gpu69, seed leanlc100, cameracaptured on): **0 GPU hangs** at 158
    s and 208 s (3-4 by then before), the filters get 8192 bytes and strides 0x380-0x780, peak 64 C. Still open: cameracaptured
    aborts once with `[MPSImageAreaMax apply...] source may not be nil` after the first (horizontal) pass of an area max, and
    `H13FastBayerProc::generateImbMapPerThreadgroup` is refused (33408 bytes of threadgroup memory, 32768 available); houjicamtest
    got 0 frames in 20 s.
  - root567 (gpu70, heap texture refusals on stderr): no heap texture refusal precedes the abort; one GPU hang, guilty 0, stalled
    pid 63 (backboardd); the guard parked the phone at 74 C after 233 s (the crash loop). root569 (`crashlog=cameracaptured`, slide
    0x1b2b0000, 24 of 24 frames after a call): SIGABRT under `+[CIMorphologyProcessor processWithInputs:arguments:output:error:]`
    in `CI::ProcessorNode::render` of a `-[CIRenderDestination _render:withContext:]` (render to bitmap). The processor passes
    `inputs[0].metalTexture` straight to `-[MPSImageAreaMax encodeToCommandBuffer:sourceTexture:destinationTexture:]`.
    `-[CIImageProcessorInput metalTexture]` is nil when its region is empty, when it has no IOSurface, when the surface has two or
    more planes (logged), or when Metal's pixel format info for the device says the format is unsupported (logged with the format's
    name, a Core Image error). Seed leanlc102 keeps those errors in houjilog (cameracaptured's errors and faults only).
  - root571 (leanlc102, cameracaptured on): **0 GPU hangs**, cameracaptured pid 61 stayed up the whole boot (~85 s logged), peak
    68 C. houjilog still dropped 756 events; no Core Image error was kept. cameracaptured's errors: `BWFigCaptureDeviceVendor
    _createDevice: Cannot create device without create function!` and `Failed to copy device with ID Default` (houjicamtest:
    session running 0, 0 frames), `FigM2MController` failing (no `AppleM2ScalerParavirtDriver`: no hardware scaler), so
    `affineGPUMetalV2` (BT2020), the NRF pyramid stage and CMIPost fail; `CMIStyleEngineProcessor: Unable to create a metal texture
    cache`; VIS/GVS err -12786; missing person-segmentation networks in /System/Library/ImagingNetworks.
- A launchd daemon without an entry in `com.apple.jetsamproperties.D93.plist` keeps 6 MB while inactive and the job's
  JetsamProperties are not taken; houjicamtest raises its own limit (`memorystatus_control` SET_MEMLIMIT_PROPERTIES, entitlement
  `com.apple.private.memorystatus`).
- **Native `Camera.app` continuous live viewfinder & shutter capture** (`a617d62`, `gpu75`, `leanlc151`, `root657`–`root658`):
  - **Root cause of viewfinder freeze (`root634`–`root656`):** after ~13 frames, `BWPixelBufferPool` (`cap=13`) returned `NULL` and
    `BWPixelTransferNode` emitted `PixelTransferFailure` forever (`0/1,400,000` viewfinder pixel diff across consecutive screenshots).
    `root656` showed 10/13 pool `IOSurface`s had `cameracaptured` local `useCount=0` while global `IOSurfaceIsInUse=1`. In
    `AdrenoMetal` (`NativeBridgeMetalFrontend.mm`), `-[NBTexture countUse]` called `IOSurfaceIncrementUseCount` in `backboardd`
    (`gCountsSurfaceUse = nativeIsRenderServer()`) for the entire lifetime of cached `NBTexture`s; because `QuartzCore` caches
    `MTLTexture`s for `CAImageQueue` YUV surfaces across frames and manages their use-count itself, all 13 surfaces stayed permanently
    in use.
  - **Fix (`scripts/adrenometal-zzzzzzzzzzzzzzzzz-yuv-no-usecount.patch`, `a617d62`, `gpu75`):** skip `IOSurfaceIncrementUseCount` in
    `-[NBTexture countUse]` for multi-plane surfaces (`IOSurfaceGetPlaneCount(_surface) >= 2`).
  - **Verified (`root657`–`root658`, `HOUJI_WIFI_LINK=1`, `tp=1`, `houji_l3=0`, `hcf=1`):** `BWImageQueueSinkNode renderSB` streamed
    continuously past 660 frames (~30 fps) with 0 `newPixelBuffer -> NULL`, 0 `emitDrop`, and 0 `emitErr`; 5 consecutive `fbshot.py`
    screenshots (`screen658_f1.png`–`f5.png`, 2 s apart) showed **96.43%–96.46%** viewfinder pixel change (`>4` in 51%–53% of pixels,
    `mean_abs` ~3.0) on every step `f1→f2`, `f2→f3`, `f3→f4`, and `f4→f5`, and tapping the shutter populated the bottom-left photo
    thumbnail while the live viewfinder continued streaming.
- **App-launch & frame-drop optimization** (`88e8366`, `57fddf9`, `a4760dd`, `root693`–`root703`, seed `leanlc171`):
  - **Root causes found:**
    1. `apt=1` (`supports-apt` on `/arm-io/disp0`, defaulted in `54009f9`) caused CoreAnimation/ProMotion APT to pace app-launch
       animations at **48.0 Hz (20.83 ms)** / **60 Hz** even when GPU swaps finished in 2–3 ms (`root697`–`root700`: cold Settings
       launch 41–55 fps, median 20–21 ms, only 2–14% `<=9 ms` frames; even `vrr=0` and `vsync-fixed=1` kept 48 Hz while `apt=1`).
    2. `t-wifi-hold.sh` omitted the verified GPU optimization args (`tt=1 hs=9 gp=0 tu-bk=64 m2v-lbox=1`) and passed `sko=4`, which
       inflated warm battery temperature (37–38 °C) to 41–42 °C skin and crushed all four CPU clusters to 1.25–1.61 GHz even at 52 °C die.
    3. Raw 20 ms TSENS micro-spikes thrashed `HoujiCpuDvfs` thermal `level 1 <-> 2` and tripped `gEmergency` (`cap = 0`, 364 MHz).
  - **Fixes (`a4760dd` + `scripts/t-wifi-hold.sh`):**
    - Default `apt=0` (`package/LegacyDisplayProbe.cpp`) and `gp=0` (`package/GpuPowerProbe.cpp`).
    - `package/HoujiCpuDvfs.cpp`: interactive burst cap lift (`2035 / 2630 / 3053 / 2630 MHz` when `touching || framing` and EMA die
      `< 70 °C`), 20 ms sample period, 800 ms touch window, 85%/65% touch/frame floors, burst-only `loadsum`, thermal-guarded L3 boost
      (`2035 MHz` when interactive and `< 68 °C`), and EMA-smoothed thermal level + emergency (`smooth >= 76 °C`).
    - `package/GpuPowerProbe.cpp`: GPU DCVS touch boost raised to `834 MHz` while GPU `< 72 °C` (`680 MHz` above).
    - `scripts/t-wifi-hold.sh`: removed `sko=4`, enabled `tt=1 hs=9 tu-bk=64 m2v-lbox=1` (993 bytes ≤ 1000-byte limit).
  - **Hardware verification (`root703`, `a4760dd`, `HOUJI_WIFI_LINK=1`, `leanlc171`, peak 73.1 °C, steady 56–66 °C, 0 GPU hangs, 0 faults):**
    - Cold Settings launch (`tap 1020 1950`, 3 rounds): **88–92 fps** (median **8–9 ms**), **`<=9 ms` 62–80%**, **`<=17 ms` 91–94%**,
      settle **891–1013 ms** on rounds 2–3 (vs `41–55 fps`, median `20–21 ms`, `<=9 ms` 2–14%, `<=17 ms` 16–40% in `root697`–`root700`).
    - Warm Settings launch (3 rounds): **69–74 fps**, `<=9 ms` **44–68%**, `<=17 ms` **72–76%** (vs `42–55 fps`, `<=9 ms` 0–19%).
    - Home Screen swipes: long hitches (`34–100 ms`) dropped **4.3×** (`135–141` → **32**).
    - Control Center open/close: **`<=20 ms` frames 558 / 620 (90.0%)** (vs 286 / 372 = 77% in `root694`).
- **Wi-Fi scans again** (seed `leanlc174`, `root709`): every boot from `root501` on had scans end at once in wifid
  (`Completed Apple80211ScanAsync on en0 (0x3) with 0 networks`; the driver got no scan request, type 10, at all; `MSIs` stayed at ~102).
  The camera userspace build (`~/b/camb/in/launchd.plist` on the Mac) had been given the lean launchd cache (`tmp/lean-cache4`, 691 jobs:
  42 jobs fewer, among them `locationd`, `searchd`, `wifianalyticsd`, which `app-launch-ios27.md` had decided to keep). The camera
  seeds now merge into the full Wi-Fi cache (`wifi-userspace/xpc/launchd.plist`, 733 jobs). `root709`: the driver's first scan
  returned 6 results. Joining after the data reset is not re-verified.
- **Power key and Always On** (`975ef76`, `05bf091`, `24cc5a8`, `9773dbe`, `1e96bf5`, `0992c35`; GPU userspace `gpu77`; `root708`–`root717`):
  - Every lock with `aod=1` crashed backboardd: QuartzCore's flip book asserts `display_iomfb()->frame_info_enabled()` in
    `CA::WindowServer::IOMFBFlipBook::swap_frame` (`windowserver-iomfb-flipbook.cpp:232`; `root708`, 3 of 3 locks, symbolicated with the
    shared-cache slide found from `__pthread_kill`'s words); SpringBoard was then restarted and the lock screen came back lit.
    `aod=1` now turns the FrameInfo reports on (`fb-frameinfo` level 2 unless given): no crash on any lock since (`root710`–`root717`).
    Level 1 (keys, no reports) left the render server on the boot logo (`root710`).
  - The flip book then ran (BacklightServices: `AlwaysOnLive` → `Flipbook`, one frame a minute) but every frame reached the panel black.
    Not the ambient sensor (BacklightServices: `alwaysOnResolvedEnabled = 1`, no suppression) and not a render/copy race (refresh copies of
    the last frame 150 ms and 1 s after it, `gfr`, `24cc5a8`, changed nothing; kept). The backlight now publishes
    `BrightnessMilliNits` 2-600 nits (CoreBrightness had read `MaxNits = MinNits = 0`, `9773dbe`), which also did not change it.
    The cause: `Using FlipBook, use_dcp_blitter=1` — each frame's copy-forward and composition were left to the display coprocessor's
    blitter. The AdrenoMetal plugin (`scripts/adrenometal-zzzzzzzzzzzzzzzzzz-flipbook-blit.patch`, on unless `dcpb=1`) makes
    `use_dcp_blitter()` answer NO and clears its cached byte (backboardd reads it before the plugin loads). `root717` (seed `leanlc179`):
    the locked framebuffer holds the dimmed Always On lock screen (1.40 M lit pixels, mean luminance 71 in the top 1200 rows), the clock
    advanced 8:28 → 8:29 on the minute frame, wake returned the lit lock screen, 0 GPU hangs or faults, 0 backboardd/SpringBoard exits.
  - The panel itself: `scr` (`LegacyDisplayProbe.cpp`, ported from the iOS 16/18 HoujiScreen.cpp) sends DCS display off/on (0x28/0x29) and
    brightness (0x51) through DSI0's command DMA FIFO. Console `screen off`/`screen on` sent 4 commands, 0 failed, and the panel answered a
    DCS 0x52 brightness read (level 307) (`root710`); that the panel goes dark is not yet confirmed by eye. With Always On, iOS never asks
    for the display off; with Always On switched off (`aod=0`, `root709`), a lock sends `request_power_change ... powerstate 0` and a
    blank swap — whether that reaches `applyStateRequest` with requested 0 (`scr=1`) is not verified. CoreBrightness has not written a
    brightness level to the backlight service yet (console `bl`: writes 0), so the panel keeps its boot level in Always On.
  - Not verified: power draw in Always On; the boot line's other features after these seeds beyond the checks above.
- **Power** (`63e3ae7`, seed `leanlc180`, `root718`–`root720`): `root718` (first boot of the seed) tripped the 74 C guard at 494 s;
  `root719` (console `top 5000` every 20 s) held all four clusters at load 1000 and 70-73 C. Causes: houjilog streaming the unified log
  (houjilog + diagnosticd 1.2-1.4 cores, all the time); background jobs the full launchd cache brought back (mediaanalysisd,
  PerfPowerServices, analytics, Apple Intelligence, Siri learning); and the governor's interactive lift — burst ceiling, 65 % frame floor,
  summed loads and the L3 boost — applied whenever frames were drawn, and the screen drew 80-120 frames a second with nobody touching
  it, so the lift never ended. `63e3ae7`: frames count as interaction only within 3 s of a touch (`houji_cpu_interact_ms`); 25 background
  jobs (`bgj=1` keeps them) and houjilog (`hlog=1`) disabled through the boot's launchd policy. `root720` (swipes between home pages every
  8 s): after the first two minutes 59-65 C (from 70-73 C), 60-215 frames per 10 s, no houjilog/diagnosticd or analytics in `top`.
  Still seen: cameracaptured 0.8-1.3 cores for the first ~2 minutes (its start-up; mostly waiting in the sampled thread), StocksWidget
  relaunched every ~40 s at ~0.9 core for some minutes (no crash line; stopped by itself).
- **cameracaptured at boot** (`board.toml` text fixup `06667ce`, `root720`–`root730`): launchd keeps cameracaptured alive from boot
  (KeepAlive on the CameraCapture feature flag), and its start-up preload ran CMCapture's `PrewarmThreadSafeSBPs` (whatever
  `preload_shaders_mask` says): Metal pipelines of the still-image processors for every mode in CameraSetup.plist (NRF denoise,
  RegPyrFusion, bilateral grid, software flash; `ustack` of its busiest thread, 0.8 of a core), about a core for two minutes on every boot.
  Its shader cache is in `/var/mobile/tmp/com.apple.cameracaptured/m2v`, which launchd's dirs_cleaner empties at boot; its sandbox
  refused `<cache>/com.apple.metal`, `<cache>/com.apple.metalfe/m2v` and `<cache>/m2v` (AdrenoMetal patch `...-cache-metalfe`, gpu78/79,
  kept: harmless for processes that may write there). A plugin patch of the function came too late (the prewarm opens the Metal
  device). The text fixup `dyld_shared_cache_arm64e.13+0x52a048` (pacibsp → ret) is applied before any process: `root730` shows no
  cameracaptured in 8 start-up `top` samples; Camera.app's viewfinder is live (60 % of pixels change between two screenshots 4 s apart)
  and a photo is taken (thumbnail). The plugin patch (`...-camera-prewarm`, gpu80) stays as a second guard.
- **Keyboard** (`root721`, `root722`, `root730`): Spotlight pulled down during the start-up load (cameracaptured, iconservicesagent,
  widgets compiling) showed its search field without a keyboard, also with `bgj=1`; a tap or a second open showed it. On `root730`
  (no cameracaptured prewarm) the keyboard came up on the first Spotlight open. One boot; not yet checked in other apps.
- **Keys not typing** (`edd735b`, `root731`–`root736`): a pressed key showed its bubble, which then stayed; nothing was typed, and later
  Spotlight opens left the keyboard empty. The app's main thread was at a full core (Notes 617 s of CPU, Spotlight the same, 400 MB):
  AssistantServices reported a dictation availability change hundreds of times a second (`_AFDictationLanguageForKeyboardLanguage...`
  logged ~500/s by Spotlight in `root731`), and each change rebuilt the keyboard dock (`UISystemKeyboardDockController
  updateDockItemsVisibility`) and rewrote the enabled dictation languages through kbd (`UIKeyboardInputModeController
  updateEnabledDictationLanguages`), so the key's release waited behind them. Dictation is already off (`com.apple.assistant.support`).
  The `board.toml` text fixup `dyld_shared_cache_arm64e.01+0x53096bc` makes UIKit's `-[UIDictationConnection
  dictationConnnectionDidChangeAvailability:]` return at once; skipping `beginAvailabilityMonitoring` instead did not stop it
  (`root733`). What flips the availability inside AssistantServices is not found. With the fixup (`root734`–`root736`): Notes types
  (q w e space → "We", autocorrected), Spotlight shows the keyboard and types on 5 of 5 opens, Notes and Spotlight are absent from `top`.
  The main HID device's keyboard collection: without it (`sheng-hid-nokeyboard.patch`, now only with `hkb=0`) the power key no longer
  locks (`root732`, `root734`); with it (default again) iOS lists a virtual hardware keyboard but the on-screen keyboard shows and types,
  and power locks to Always On and wakes (`root735`, `root736`).
- **Stutter** (`root724`–`root730`, console `swaps`/`disp`): Control Center opening is GPU-bound: each frame's copy to the GOP
  framebuffer waits behind its blur rendering (`offer` 25-104 ms, `done` up to 155 ms; a copy alone takes 3-7 ms, as in a Settings
  launch), about 20 fps (34-100 ms intervals) even at 62-64 C with the GPU touch boost (834 MHz for 1 s after a touch). Settings'
  launch gaps (100-950 ms) are inside the app with the copy immediate. Right after boot the burst lift is off above 70 C (smoothed) and
  the stock skin table caps the clusters at 1.25-1.6 GHz, which adds to both. `gfr` refresh copies are off by default (`61fe0ea`).

## Boot images

- This bootloader loads a fastboot image of 77.2 MB and refuses one of 91.0 MB; after one refusal it refuses every image until it
  restarts (`fastboot reboot bootloader`).
