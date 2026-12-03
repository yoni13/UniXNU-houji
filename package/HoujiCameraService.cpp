// SPDX-License-Identifier: BSD-2-Clause-Patent
// HoujiCameraFrames: the tele camera's RAW10 frames for a user client (camera-ios/houjicamd.m). Nothing runs until a client asks:
//   selector 0 start: allocates the two frame buffers once (16 MiB each, physically contiguous) and starts the stream
//                     (HoujiCamera.cpp, stage 4); out: width, height, line pitch in bytes, buffer bytes
//   selector 1 state: out: sequence of the latest frame, its buffer index, running, empty polls, capture stage, starts
//   selector 2 stop
//   clientMemoryForType 0 / 1: buffer 0 / 1, read only. Frames are 4080x3072 MIPI RAW10 (4 pixels in 5 bytes), GRBG, 5104 bytes a
//   line; the kernel cleans the finished buffer from the CPU caches before it publishes it.
// The service is published at boot with hcf=1 (registered late, as HoujiBattery is: its metaclasses are made when it is published).
#include <IOKit/IOService.h>
#include <IOKit/IOPlatformExpert.h>
#include <IOKit/IOUserClient.h>
#include <IOKit/IOBufferMemoryDescriptor.h>
#include <IOKit/IOLib.h>
#include <pexpert/pexpert.h>
#include <libkern/OSKextLib.h>
#include <mach/kmod.h>
#include <sys/proc.h>

extern "C" int houji_camera_stream_start(IOBufferMemoryDescriptor *buffers[2]);
extern "C" void houji_camera_stream_stop(void);
extern "C" void houji_camera_stream_state(uint64_t out[6]);

namespace {
constexpr uint64_t kWidth = 4080, kHeight = 3072, kPitch = 5104, kBufferBytes = 1ull << 24;
IOBufferMemoryDescriptor *gBuffers[2];
IOLock *gLock;
}

class HoujiCameraFrames : public IOService {
    OSDeclareDefaultStructors(HoujiCameraFrames);
 public:
    IOReturn newUserClient(task_t task, void *security, UInt32 type, OSDictionary *, IOUserClient **handler) APPLE_KEXT_OVERRIDE;
};
OSDefineMetaClassAndStructors(HoujiCameraFrames, IOService);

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
        const int error = houji_camera_stream_start(gBuffers);
        IOLockUnlock(gLock);
        if (error) return error == -16 ? kIOReturnBusy : kIOReturnError;
        started = true;
        args->scalarOutput[0] = kWidth; args->scalarOutput[1] = kHeight; args->scalarOutput[2] = kPitch; args->scalarOutput[3] = kBufferBytes;
        IOLog("HOUJI CAMERA FRAMES: stream started for pid %d\n", proc_selfpid());
        return kIOReturnSuccess;
    }
 public:
    bool start(IOService *provider) APPLE_KEXT_OVERRIDE {
        if (!OSDynamicCast(HoujiCameraFrames, provider) || !IOUserClient::start(provider)) return false;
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
        static IOExternalMethodDispatch methods[3] = {   // not const: __DATA, not the full __DATA_CONST (see HoujiCamera.cpp kCameras)
            {&HoujiCameraFramesClient::sStart, 0, 0, 4, 0},
            {&HoujiCameraFramesClient::sState, 0, 0, 6, 0},
            {&HoujiCameraFramesClient::sStop, 0, 0, 0, 0},
        };
        if (selector >= 3) return kIOReturnUnsupported;
        return IOUserClient::externalMethod(selector, args, &methods[selector], this, nullptr);
    }
    IOReturn clientMemoryForType(UInt32 type, IOOptionBits *options, IOMemoryDescriptor **memory) APPLE_KEXT_OVERRIDE {
        if (type > 1 || !gBuffers[type]) return kIOReturnBadArgument;
        gBuffers[type]->retain();
        *memory = gBuffers[type];
        *options = kIOMapReadOnly;
        return kIOReturnSuccess;
    }
};
OSDefineMetaClassAndStructors(HoujiCameraFramesClient, IOUserClient);

IOReturn HoujiCameraFrames::newUserClient(task_t task, void *security, UInt32 type, OSDictionary *, IOUserClient **handler) {
    HoujiCameraFramesClient *client = OSTypeAlloc(HoujiCameraFramesClient);
    if (!client || !client->initWithTask(task, security, type)) {OSSafeReleaseNULL(client); return kIOReturnNoMemory;}
    if (!client->attach(this)) {client->release(); return kIOReturnError;}
    if (!client->start(this)) {client->detach(this); client->release(); return kIOReturnError;}
    *handler = client;
    return kIOReturnSuccess;
}

extern "C" {volatile int32_t native_camera_frames_state;}   // 1 published; negative: the failing step

extern kmod_info_t g_kernel_kmod_info;
extern "C" void native_houji_camera_service_static_init(void) __asm__("__GLOBAL__sub_I_HoujiCameraService.cpp");

// LegacyDisplayProbe.cpp's late probe: the metaclasses, then the service on the platform. Inert until a client starts the stream.
extern "C" void houji_camera_frames_publish(void) {
    // Opt-in (hcf=1) while it is new: root578, the first boot with it published unconditionally, gave no console.
    unsigned enabled = 0;
    if (!PE_parse_boot_argn("hcf", &enabled, sizeof enabled) || enabled != 1) return;
    if (native_camera_frames_state) return;
    struct Report {~Report() {if (native_camera_frames_state != 1) IOLog("HOUJI CAMERA FRAMES: not published (%d)\n", (int)native_camera_frames_state);}} report;
    gLock = IOLockAlloc();
    if (!gLock) {native_camera_frames_state = -1; return;}
    void *handle = OSMetaClass::preModLoad(g_kernel_kmod_info.name);
    if (!handle) {native_camera_frames_state = -10; return;}
    native_houji_camera_service_static_init();
    if (OSMetaClass::postModLoad(handle)) {native_camera_frames_state = -11; return;}
    IOService *platform = IOService::getPlatform();
    HoujiCameraFrames *service = OSTypeAlloc(HoujiCameraFrames);
    if (!platform || !service || !service->init()) {OSSafeReleaseNULL(service); native_camera_frames_state = -2; return;}
    if (!service->attach(platform)) {service->release(); native_camera_frames_state = -3; return;}
    if (!service->start(platform)) {service->detach(platform); service->release(); native_camera_frames_state = -4; return;}
    service->registerService();
    service->release();
    native_camera_frames_state = 1;
    IOLog("HOUJI CAMERA FRAMES: service published\n");
}
