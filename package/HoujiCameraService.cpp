// SPDX-License-Identifier: BSD-2-Clause-Patent
// HoujiCameraFrames (a plain IOService by that name, its IOUserClientClass HoujiCameraFramesClient): the tele camera's RAW10 frames for
// a user client (camera-ios/houjicamd.m, matched by name). Nothing runs until a client asks:
//   selector 0 start: allocates the two frame buffers once (16 MiB each, physically contiguous) and starts the stream
//                     (HoujiCamera.cpp, stage 4); out: width, height, line pitch in bytes, buffer bytes
//   selector 1 state: out: sequence of the latest frame, its buffer index, running, empty polls, capture stage, starts
//   selector 2 stop
//   clientMemoryForType 0 / 1: buffer 0 / 1, read only. Frames are 4080x3072 MIPI RAW10 (4 pixels in 5 bytes), GRBG, 5104 bytes a
//   line; the kernel cleans the finished buffer from the CPU caches before it publishes it.
// The service is published at boot with hcf=1 (registered late, as HoujiBattery is: its metaclasses are made when it is published).
#include <IOKit/IOService.h>
#include <IOKit/IOPlatformExpert.h>
#include <IOKit/IODeviceTreeSupport.h>
#include <IOKit/IOUserClient.h>
#include <IOKit/IOBufferMemoryDescriptor.h>
#include <IOKit/IOLib.h>
#include <pexpert/pexpert.h>
#include <libkern/OSKextLib.h>
#include <mach/kmod.h>
#include <sys/proc.h>

extern "C" int houji_camera_stream_start(IOBufferMemoryDescriptor *buffers[2]);
extern "C" int houji_camera_stream_start_cfg(IOBufferMemoryDescriptor *buffers[2], unsigned cell, unsigned width, unsigned height,
                                             uint64_t stride, unsigned i2cAddr, unsigned flags, unsigned settle);
extern "C" int houji_camera_load_table(unsigned cell, const void *data, unsigned count, bool clear);
extern "C" void houji_camera_stream_stop(void);
extern "C" void houji_camera_stream_state(uint64_t out[6]);

namespace {
constexpr uint64_t kWidth = 4080, kHeight = 3072, kPitch = 5104, kBufferBytes = 24ull << 20;
IOBufferMemoryDescriptor *gBuffers[2];
IOLock *gLock;
}

class HoujiCameraFramesClient : public IOUserClient {
    OSDeclareDefaultStructors(HoujiCameraFramesClient);
    bool started = false;
    static IOReturn sStart(OSObject *target, void *, IOExternalMethodArguments *args) {
        return static_cast<HoujiCameraFramesClient *>(target)->startStream(args);
    }
    static IOReturn sState(OSObject *, void *, IOExternalMethodArguments *args) {
        houji_camera_stream_state(args->scalarOutput);
        return kIOReturnSuccess;
    }
    static IOReturn sStop(OSObject *target, void *, IOExternalMethodArguments *) {
        houji_camera_stream_stop();
        static_cast<HoujiCameraFramesClient *>(target)->started = false;
        return kIOReturnSuccess;
    }
    static IOReturn sLoadTable(OSObject *, void *, IOExternalMethodArguments *args) {
        if (args->scalarInputCount < 2 || !args->structureInput || (args->structureInputSize % 8) != 0) return kIOReturnBadArgument;
        const unsigned cell = (unsigned)args->scalarInput[0];
        const bool clear = args->scalarInput[1] != 0;
        const unsigned count = (unsigned)(args->structureInputSize / 8);
        const int rc = houji_camera_load_table(cell, args->structureInput, count, clear);
        if (rc < 0) return kIOReturnError;
        if (args->scalarOutputCount >= 1) args->scalarOutput[0] = (uint64_t)rc;
        return kIOReturnSuccess;
    }
    IOReturn startStream(IOExternalMethodArguments *args) {
        IOLockLock(gLock);
        for (unsigned i = 0; i < 2; ++i) {
            if (gBuffers[i]) continue;
            IOBufferMemoryDescriptor *md = IOBufferMemoryDescriptor::inTaskWithPhysicalMask(kernel_task, (IOOptionBits)kIODirectionInOut |
                                                                                            (IOOptionBits)kIOMemoryPhysicallyContiguous, kBufferBytes,
                                                                                            0xfffffffffffff000ull);
            if (!md || md->prepare() != kIOReturnSuccess) {OSSafeReleaseNULL(md); IOLockUnlock(gLock); return kIOReturnNoMemory;}
            gBuffers[i] = md;   // kept for the next client: allocating 16 MiB contiguous again later may fail
        }
        unsigned cell = 3, w = (unsigned)kWidth, h = (unsigned)kHeight, addr = 0x2d, flags = 2, settle = 29;
        uint64_t stride = kPitch;
        if (args->scalarInputCount >= 7) {
            cell = (unsigned)args->scalarInput[0];
            w = (unsigned)args->scalarInput[1];
            h = (unsigned)args->scalarInput[2];
            stride = args->scalarInput[3];
            addr = (unsigned)args->scalarInput[4];
            flags = (unsigned)args->scalarInput[5];
            settle = (unsigned)args->scalarInput[6];
        }
        const int error = houji_camera_stream_start_cfg(gBuffers, cell, w, h, stride, addr, flags, settle);
        IOLockUnlock(gLock);
        if (error) return error == -16 ? kIOReturnBusy : kIOReturnError;
        started = true;
        args->scalarOutput[0] = w; args->scalarOutput[1] = h; args->scalarOutput[2] = stride; args->scalarOutput[3] = kBufferBytes;
        IOLog("HOUJI CAMERA FRAMES: stream started cell %u (%ux%u stride %llu) for pid %d\n", cell, w, h, (unsigned long long)stride, proc_selfpid());
        return kIOReturnSuccess;
    }
 public:
    bool start(IOService *provider) APPLE_KEXT_OVERRIDE {
        if (!provider || !IOUserClient::start(provider)) return false;
        setProperty("IOUserClientDefaultLocking", kOSBooleanTrue);   // one external method at a time
        return true;
    }
    IOReturn clientClose() APPLE_KEXT_OVERRIDE {
        if (started) houji_camera_stream_stop();
        started = false;
        terminate();
        return kIOReturnSuccess;
    }
    IOReturn externalMethod(uint32_t selector, IOExternalMethodArguments *args, IOExternalMethodDispatch *, OSObject *, void *) APPLE_KEXT_OVERRIDE {
        static IOExternalMethodDispatch methods[5] = {   // not const: __DATA, not the full __DATA_CONST (see HoujiCamera.cpp kCameras)
            {&HoujiCameraFramesClient::sStart, 0, 0, 4, 0},
            {&HoujiCameraFramesClient::sState, 0, 0, 6, 0},
            {&HoujiCameraFramesClient::sStop, 0, 0, 0, 0},
            {&HoujiCameraFramesClient::sLoadTable, 2, kIOUCVariableStructureSize, 1, 0},
            {&HoujiCameraFramesClient::sStart, 7, 0, 4, 0},
        };
        if (selector >= 5) return kIOReturnUnsupported;
        return IOUserClient::externalMethod(selector, args, &methods[selector], this, nullptr);
    }
    IOReturn clientMemoryForType(UInt32 type, IOOptionBits *options, IOMemoryDescriptor **memory) APPLE_KEXT_OVERRIDE {
        if (type > 1 || !gBuffers[type]) return kIOReturnBadArgument;
        gBuffers[type]->retain();
        *memory = gBuffers[type];
        *options = kIOMapReadOnly | kIOMapWriteCombineCache;
        return kIOReturnSuccess;
    }
};
OSDefineMetaClassAndStructors(HoujiCameraFramesClient, IOUserClient);

// Minimal IOKit service matching CMCapture's last camera driver entry (AppleH6CamIn -> /System/Library/MediaCapture/H6ISP.mediacapture)
// so cameracaptured loads our MediaCapture plugin. The plugin does not export H6ISPCaptureDeviceCreate, leaving houjicamd as the camera.
class AppleH6CamIn : public IOService {
    OSDeclareDefaultStructors(AppleH6CamIn);
};
OSDefineMetaClassAndStructors(AppleH6CamIn, IOService);

extern "C" {volatile int32_t native_camera_frames_state;}   // 1 published; negative: the failing step

extern kmod_info_t g_kernel_kmod_info;
extern "C" void native_houji_camera_service_static_init(void) __asm__("__GLOBAL__sub_I_HoujiCameraService.cpp");

// LegacyDisplayProbe.cpp's late probe: the metaclasses, then the service on the platform. Inert until a client starts the stream.
extern "C" void houji_camera_frames_publish(void) {
    // Published by default (pass hcf=0 to disable).
    unsigned enabled = 1;
    PE_parse_boot_argn("hcf", &enabled, sizeof enabled);
    if (!enabled) return;
    if (native_camera_frames_state) return;
    struct Report {~Report() {if (native_camera_frames_state != 1) IOLog("HOUJI CAMERA FRAMES: not published (%d)\n", (int)native_camera_frames_state);}} report;
    gLock = IOLockAlloc();
    if (!gLock) {native_camera_frames_state = -1; return;}
    void *handle = OSMetaClass::preModLoad(g_kernel_kmod_info.name);
    if (!handle) {native_camera_frames_state = -10; return;}
    native_houji_camera_service_static_init();
    if (OSMetaClass::postModLoad(handle)) {native_camera_frames_state = -11; return;}
    IOService *platform = IOService::getPlatform();
    // A plain IOService named HoujiCameraFrames: IOService::newUserClient makes the client its IOUserClientClass names. A subclass of
    // its own would add a vtable to __DATA_CONST, which the prelinked collection holds to its pages (this kernel was 184 bytes over).
    IOService *service = OSTypeAlloc(IOService);
    if (!platform || !service || !service->init()) {OSSafeReleaseNULL(service); native_camera_frames_state = -2; return;}
    service->setName("HoujiCameraFrames");
    service->setProperty("IOUserClientClass", "HoujiCameraFramesClient");
    if (!service->attach(platform)) {service->release(); native_camera_frames_state = -3; return;}
    if (!service->start(platform)) {service->detach(platform); service->release(); native_camera_frames_state = -4; return;}
    service->registerService();
    service->release();
    AppleH6CamIn *camIn = OSTypeAlloc(AppleH6CamIn);
    if (camIn && camIn->init()) {
        camIn->setName("AppleH6CamIn");
        if (camIn->attach(platform) && camIn->start(platform)) {
            camIn->registerService();
            IOLog("HOUJI CAMERA FRAMES: AppleH6CamIn published\n");
        }
    }
    OSSafeReleaseNULL(camIn);
    // Descriptive-only /arm-io/isp node (no compatible) so MobileGestalt answers rear-facing-camera / still-camera
    // and SpringBoard shows the native Camera app on a data-reset=1 boot.
    if (IORegistryEntry *armio = IORegistryEntry::fromPath("/arm-io", gIODTPlane)) {
        IORegistryEntry *isp = IORegistryEntry::fromPath("/arm-io/isp", gIODTPlane);
        bool made = false;
        if (!isp) {
            isp = new IORegistryEntry;
            if (isp && isp->init()) {
                isp->setName("isp");
                isp->setName("isp", gIODTPlane);
                if (OSData *n = OSData::withBytes("isp", 4)) {isp->setProperty("name", n); n->release();}
                made = isp->attachToParent(armio, gIODTPlane);
            }
            if (!made) OSSafeReleaseNULL(isp);
        }
        if (isp) {
            const uint32_t one = 1;
            if (OSData *v = OSData::withBytes(&one, sizeof one)) {isp->setProperty("camera-rear", v); isp->setProperty("camera-front", v); v->release();}
            IOLog("HOUJI CAMERA FRAMES: /arm-io/isp %s, camera-rear=1 camera-front=1\n", made ? "made" : "found");
            isp->release();
        }
        armio->release();
    }
    // Pre-allocate the two 16 MiB physically contiguous frame buffers now at boot (before iOS fragments physical RAM,
    // which otherwise makes late Camera.app opens fail with kIOReturnNoMemory / 0xe00002bd).
    unsigned prealloc = 0;
    for (unsigned i = 0; i < 2; ++i) {
        if (gBuffers[i]) { ++prealloc; continue; }
        IOBufferMemoryDescriptor *md = IOBufferMemoryDescriptor::inTaskWithPhysicalMask(kernel_task, (IOOptionBits)kIODirectionInOut |
                                                                                        (IOOptionBits)kIOMemoryPhysicallyContiguous, kBufferBytes,
                                                                                        0xfffffffffffff000ull);
        if (md && md->prepare() == kIOReturnSuccess) { gBuffers[i] = md; ++prealloc; }
        else OSSafeReleaseNULL(md);
    }
    native_camera_frames_state = 1;
    IOLog("HOUJI CAMERA FRAMES: service published (buffers %u/2)\n", prealloc);
}
