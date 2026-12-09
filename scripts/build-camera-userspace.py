#!/usr/bin/env python3
"""Build and sign the camera userspace (houjicamd, houjicamtest, houjilog) and a launchd cache with their jobs.

Run this on macOS with Xcode. The iPhoneOS SDK ships CoreMediaIO without headers (the .tbd exports the CMIOExtension classes), so
the macOS SDK's CMIOExtension headers are copied with their API_UNAVAILABLE(ios, ...) markers removed. Outputs are local
installation material: do not commit them.
"""
import argparse
import hashlib
import importlib.util
import json
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
LABEL = "org.unixnu.houjicam"
TEST_LABEL = "org.unixnu.houjicamtest"
# cameracaptured names a daemon client by its launchd label (root580: "[org.unixnu.houjicamtest]"), and lets a non-standard client
# run only if that name is on CMCapture's allow-list (see test_info below). The merge (build-boot-runtime.py) adds only org.unixnu.*
# jobs; after it, the test client's job alone takes the factory tool's label, which no job of this image has (checked).
TEST_RUN_LABEL = "com.apple.fatool"
LOG_LABEL = "org.unixnu.houjilog"
PLUGIN_LABEL = "org.unixnu.houjicam.plugin"
XCODE = "/Applications/Xcode_26.6.app/Contents/Developer"


def run(*command, **kwargs):
    return subprocess.run([str(x) for x in command], check=True, **kwargs)


def cdhash(path):
    detail = subprocess.run(["codesign", "--display", "--verbose=4", str(path)],
                            check=True, capture_output=True, text=True).stderr
    match = re.search(r"^CDHash=([0-9a-f]{40})$", detail, re.M)
    if not match:
        raise SystemExit(f"no SHA-1 CDHash reported for {path}")
    return match.group(1)


def headers(work):
    source = Path(XCODE) / "Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk/System/Library/Frameworks/CoreMediaIO.framework/Headers"
    target = work / "include/CoreMediaIO"
    target.mkdir(parents=True)
    for header in sorted(source.glob("CMIOExtension*.h")):
        text = re.sub(r"API_UNAVAILABLE\([^)]*\)", "", header.read_text())
        (target / header.name).write_text(text)
    return work / "include"


def build(source, output, include, info, entitlements, identifier):
    env = {"DEVELOPER_DIR": XCODE, "PATH": "/usr/bin:/bin"}
    command = ["xcrun", "-sdk", "iphoneos", "clang", "-arch", "arm64", "-mios-version-min=17.0", "-fobjc-arc", "-O2",
               "-I", include, "-framework", "Foundation", "-framework", "CoreMedia", "-framework", "CoreVideo",
               "-framework", "CoreMediaIO", "-framework", "AVFoundation", "-framework", "Metal", "-framework", "CoreImage", "-framework", "OSLog", "-framework", "IOKit",
               "-o", output, source]
    if info:
        command += ["-sectcreate", "__TEXT", "__info_plist", info]
    run(*command, env=env)
    output.chmod(0o755)
    run("codesign", "--force", "--sign", "-", "--pagesize", "4096", "--identifier", identifier,
        "--entitlements", entitlements, output)
    run("codesign", "--verify", "--strict", output)
    return cdhash(output)


def build_plugin(source, output, identifier):
    env = {"DEVELOPER_DIR": XCODE, "PATH": "/usr/bin:/bin"}
    command = ["xcrun", "-sdk", "iphoneos", "clang", "-arch", "arm64e", "-mios-version-min=17.0", "-fobjc-arc", "-O2",
               "-Wall", "-Wextra", "-fvisibility=hidden", "-dynamiclib", "-Wl,-no_warn_inits",
               "-install_name", "/System/Library/MediaCapture/H6ISP.mediacapture",
               "-framework", "Foundation", "-o", output, source]
    run(*command, env=env)
    exports = subprocess.run(["nm", "-gU", str(output)], check=True, capture_output=True, text=True).stdout
    if "CaptureDeviceCreate" in exports:
        raise SystemExit(f"plugin {output} must not export CaptureDeviceCreate")
    output.chmod(0o755)
    run("codesign", "--force", "--sign", "-", "--pagesize", "4096", "--identifier", identifier, output)
    run("codesign", "--verify", "--strict", output)
    return cdhash(output)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--launchd-cache", type=Path, required=True,
                        help="the launchd cache the seed uses now (it is extended, not replaced)")
    args = parser.parse_args()
    out = args.output.resolve()
    shutil.rmtree(out, ignore_errors=True)
    for name in ("bin", "daemons", "mediacapture", "xpc", "work"):
        (out / name).mkdir(parents=True, exist_ok=True)
    include = headers(out / "work")
    camera = ROOT / "camera-ios"
    info = out / "work/Info.plist"
    info.write_bytes(plistlib.dumps({
        "CFBundleIdentifier": LABEL, "CFBundleExecutable": "unixnu-houjicamd", "CFBundleName": "Houji Camera",
        "CFBundleDisplayName": "Houji Camera", "CFBundleInfoDictionaryVersion": "6.0", "CFBundleVersion": "1",
        "CFBundleShortVersionString": "1.0", "CFBundleSupportedPlatforms": ["iPhoneOS"],
        "CMIOExtension": {"CMIOExtensionMachServiceName": LABEL}, "NSSystemExtensionUsageDescription": ""}))
    daemon_ent = out / "work/houjicamd.entitlements"
    daemon_ent.write_bytes(plistlib.dumps({
        "com.apple.private.cmio.extension.configuration": True,
        "com.apple.private.security.no-container": True,
        "com.apple.private.memorystatus": True,
        "com.apple.private.tcc.manager": True,
        "com.apple.private.tcc.manager.check-by-audit-token": ["kTCCServiceCamera"],
        "com.apple.security.exception.iokit-user-client-class": ["IOSurfaceRootUserClient", "HoujiCameraFramesClient"]}))
    test_ent = out / "work/houjicamtest.entitlements"
    test_ent.write_bytes(plistlib.dumps({
        "com.apple.private.security.no-container": True,
        "com.apple.private.tcc.allow": ["kTCCServiceCamera"],
        "com.apple.private.memorystatus": True,
        # A launchd daemon is no foreground app: without these AVCaptureSession.startRunning came back not running, with no runtime
        # error (root575). The selectors are in CMCapture/AVFoundation (dyld shared cache strings).
        "com.apple.private.avfoundation.capture.allow": True,
        "com.apple.private.avfoundation.capture.nonstandard-client.allow": True,
        # No allowed-media-types, as dockaccessoryd: with it (a dictionary keyed by AVMediaType constant names, facemetricsd's
        # {AVMediaTypeMetadataObject: [...]}) the session admits only those connections; root583's array ["vide"] admitted none
        # (FigCaptureSessionParsedConfiguration -12780, session -16401).
        "com.apple.private.avfoundation.background-camera-access": True,
        "com.apple.security.exception.iokit-user-client-class": ["IOSurfaceRootUserClient"]}))
    daemon_hash = build(camera / "houjicamd.m", out / "bin/unixnu-houjicamd", include, info, daemon_ent, LABEL)
    # cameracaptured lets a non-standard (daemon) capture client run unless its bundle identifier is on CMCapture's allow-list
    # (-[FigCaptureClientApplicationStateMonitorClient _setUpClientInfoWithAuditToken:], the set of internal daemons: fatool,
    # dockaccessoryd, nearbyd, CheckerBoard ...); otherwise client type 7, and the session is interrupted with
    # VideoDeviceNotAvailableInBackground (root577). The test client takes the factory tool's identifier, which this image does not
    # ship; a bring-up stand-in, not a fix for real apps.
    test_info = out / "work/houjicamtest-Info.plist"
    test_info.write_bytes(plistlib.dumps({
        "CFBundleIdentifier": "com.apple.fatool", "CFBundleExecutable": "unixnu-houjicamtest", "CFBundleName": "houjicamtest",
        "CFBundleInfoDictionaryVersion": "6.0", "CFBundleVersion": "1"}))
    # root581: with the job relabelled, cameracaptured still named the client org.unixnu.houjicamtest: its code-signing identifier.
    test_hash = build(camera / "houjicamtest.m", out / "bin/unixnu-houjicamtest", include, test_info, test_ent, TEST_RUN_LABEL)
    log_ent = out / "work/houjilog.entitlements"
    log_ent.write_bytes(plistlib.dumps({
        "com.apple.private.logging.stream": True, "com.apple.private.security.no-container": True,
        "com.apple.private.memorystatus": True}))
    log_hash = build(camera / "houjilog.m", out / "bin/unixnu-houjilog", include, None, log_ent, LOG_LABEL)
    plugin_hash = build_plugin(camera / "houjicamplg.m", out / "mediacapture/H6ISP.mediacapture", PLUGIN_LABEL)
    (out / f"daemons/{LABEL}.plist").write_bytes(plistlib.dumps({
        "Label": LABEL, "ProgramArguments": ["/usr/libexec/unixnu-houjicamd"], "MachServices": {LABEL: True},
        "LaunchEvents": {"com.apple.cmio.registerassistantservice.system-extensions.matching": {
            f"{LABEL}.extension.discovery": {"CMIOExtensionBundleIdentifier": LABEL}}},
        "UserName": "mobile", "POSIXSpawnType": "Interactive"}))
    (out / f"daemons/{TEST_LABEL}.plist").write_bytes(plistlib.dumps({
        "Label": TEST_LABEL, "ProgramArguments": ["/usr/libexec/unixnu-houjicamtest"], "RunAtLoad": False,
        "UserName": "mobile", "POSIXSpawnType": "Interactive",
        "StandardErrorPath": "/private/var/tmp/houjicamtest.err", "EnvironmentVariables": {"NMB_LOG_STDERR": "1"}}))
    (out / f"daemons/{LOG_LABEL}.plist").write_bytes(plistlib.dumps({
        "Label": LOG_LABEL, "ProgramArguments": ["/usr/libexec/unixnu-houjilog"], "RunAtLoad": True,
        "ProcessType": "Interactive", "Nice": -10, "StandardErrorPath": "/private/var/tmp/houjilog.err"}))
    builder = ROOT.parent / "UniXNU/scripts/build-boot-runtime.py"
    spec = importlib.util.spec_from_file_location("boot_runtime", builder)
    runtime = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(runtime)
    cache = out / "xpc/launchd.plist"
    cache_report = runtime.merge_launchd_cache(args.launchd_cache, out / "daemons", cache)
    # The capture server's stderr (an uncaught exception's "reason") into a file: the seed keeps no crash reports.
    merged = plistlib.loads(cache.read_bytes())
    jobs = [job for job in merged["LaunchDaemons"].values() if job.get("Label") == "com.apple.cameracaptured"]
    if len(jobs) != 1:
        raise SystemExit("expected one com.apple.cameracaptured job")
    jobs[0]["StandardErrorPath"] = jobs[0]["StandardOutPath"] = "/private/var/tmp/cameracaptured.err"
    # The Adreno Metal plugin's refusals (NBLOG) on that stderr too.
    jobs[0].setdefault("EnvironmentVariables", {})["NMB_LOG_STDERR"] = "1"
    daemons = merged["LaunchDaemons"]
    if any(job.get("Label") == TEST_RUN_LABEL for job in daemons.values()):
        raise SystemExit(f"{TEST_RUN_LABEL} is a job of this image: not taking its label")
    tests = [key for key, job in daemons.items() if job.get("Label") == TEST_LABEL]
    if len(tests) != 1:
        raise SystemExit(f"expected one {TEST_LABEL} job")
    daemons[tests[0]]["Label"] = TEST_RUN_LABEL
    cache.write_bytes(plistlib.dumps(merged, fmt=plistlib.FMT_BINARY))
    cache_report.update(runtime.sign_launchd_cache(cache))
    files = [p for p in out.rglob("*") if p.is_file() and p.name != "report.json" and "work" not in p.parts]
    report = {"daemon_cdhash": daemon_hash, "test_cdhash": test_hash, "log_cdhash": log_hash, "plugin_cdhash": plugin_hash,
              "launchd_cache_cdhash": cache_report["cdhash"],
              "cache": cache_report, "bytes": {str(p.relative_to(out)): p.stat().st_size for p in files},
              "sha256": {str(p.relative_to(out)): hashlib.sha256(p.read_bytes()).hexdigest() for p in files}}
    (out / "report.json").write_text(json.dumps(report, indent=2) + "\n")
    print(f"camera userspace: trust={daemon_hash},{test_hash},{log_hash},{plugin_hash},{cache_report['cdhash']}")


if __name__ == "__main__":
    main()
