// SPDX-License-Identifier: BSD-2-Clause-Patent
// Copied from UniXNU/UniXNU-sheng 68800685763d755c368775b848dd703fb3f8a3ce package/LegacyDisplayProbe.cpp. houji: the sheng board
// drivers the late probe started are removed; each houji driver is called here when it is ported.
// Bounded offline original lifecycle instrument; no desktop claim.
#include <IOKit/IOPlatformExpert.h>
#include <IOKit/IODeviceMemory.h>
#include <IOKit/IODeviceTreeSupport.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOUserClient.h>
#include <libkern/c++/OSMetaClass.h>
#include <libkern/c++/OSSerialize.h>
#include <libkern/c++/OSData.h>
#include <libkern/c++/OSNumber.h>
#include <libkern/c++/OSDictionary.h>
#include <kern/task.h>
#include <kern/thread.h>
#include <kern/clock.h>
#include <sys/proc.h>
#include <pexpert/pexpert.h>
#include <mach/kmod.h>
#include <machine/machine_routines.h>
extern "C" kmod_info_t g_kernel_kmod_info;
extern "C" void native_legacy_display_static_init(void) __asm__("__GLOBAL__sub_I_NativeLegacyDisplay.cpp");
extern "C" IOService *native_legacy_display_allocate(void);
extern "C" void native_gop_presenter_static_init(void) __asm__("__GLOBAL__sub_I_NativeGOPPresenter.cpp");
extern "C" IOService *native_gop_presenter_create(void);
static IOService *pendingLegacyDisplay;
static IOService *activeGOPPresenter,*activeGOPNub;
// GPU hand-off presenter (fb-gpu=1, phase 4): lives beside the display driver, which offers it frames instead of copying them.
static IOService *gpuHandoffPresenter;
extern "C" bool native_gop_gpu_offer(IOService *,void *display,IOMemoryDescriptor *,uint64_t stride,uint32_t width,uint32_t height,uint32_t format);
extern "C" void native_gop_presenter_set_source(IOService *presenter,IOService *nub);
volatile uint32_t native_legacy_gpu_fallbacks,native_legacy_gpu_last_status;
static IOService *activeLegacyDisplay;
// Keep one diagnostic mapping alive until reboot, even after backend stop.
// The pulse is permanently closed before any system-frame copy.
static IOMemoryMap *diagnosticAnchorMapping;
extern "C" int boot_progress_pulse_anchor(uintptr_t,uint64_t,unsigned,unsigned,unsigned) __attribute__((weak_import));
static IORegistryEntry *unitScaleChosen;
static bool unitScaleAdded,unitRotationAdded;
static void finishUnitScalePolicy(bool keep) {
    if(unitScaleChosen && !keep) {
        if(unitScaleAdded)unitScaleChosen->removeProperty("display-scale");
        if(unitRotationAdded)unitScaleChosen->removeProperty("display-rotation");
    }
    OSSafeReleaseNULL(unitScaleChosen);unitScaleAdded=false;unitRotationAdded=false;
}
static bool publishOrMatchWord(IORegistryEntry *entry,const char *key,uint32_t value,bool &added) {
    OSObject *previous=entry->getProperty(key);
    if(previous) {
        OSData *data=OSDynamicCast(OSData,previous);uint32_t word=0;
        if(!data || data->getLength()!=sizeof(word))return false;
        memcpy(&word,data->getBytesNoCopy(),sizeof(word));return word==value;
    }
    OSData *data=OSData::withBytes(&value,sizeof(value));
    bool result=data && entry->setProperty(key,data);OSSafeReleaseNULL(data);added=result;return result;
}
extern "C" {
volatile uint32_t native_legacy_stage;
volatile int native_legacy_meta_status=-1;
volatile uint32_t native_legacy_init_result,native_legacy_start_result,native_legacy_probe_match;
volatile uint32_t native_legacy_parent_match,native_legacy_object_size,native_legacy_released;
volatile uint64_t native_legacy_object,native_legacy_nub,native_legacy_workloop;
volatile uint32_t native_legacy_guard_slot;
volatile uint64_t native_legacy_guard_object,native_legacy_guard_caller;
volatile int native_legacy_surface_status=-1;
volatile uint32_t native_legacy_surface_found;
volatile uint64_t native_legacy_video_base,native_legacy_video_bytes;
volatile uint64_t native_legacy_gop_map,native_legacy_gop_virtual,native_legacy_gop_physical,native_legacy_gop_bytes;
volatile uint32_t native_legacy_gop_width,native_legacy_gop_height;
volatile uint32_t native_legacy_registration_calls,native_legacy_properties_length;
volatile uint32_t native_legacy_dt_attached;
volatile int native_legacy_unit_scale_status=-1;
volatile uint32_t native_legacy_unit_scale_calls,native_legacy_chosen_scale,native_legacy_chosen_rotation;
volatile uint32_t native_legacy_pm_stage,native_legacy_pm_calls,native_legacy_pm_callbacks,native_legacy_pm_ordinal;
volatile int native_legacy_pm_status=-1;
volatile uint32_t native_legacy_swap_validation_calls,native_legacy_swap_validation_result,native_legacy_swap_validation_reason;
volatile uint64_t native_legacy_swap_request,native_legacy_swap_surface;
volatile uint32_t native_legacy_transfer_calls;
volatile int native_legacy_transfer_status=-1;
volatile uint64_t native_legacy_transfer_bytes,native_legacy_transfer_request;
volatile uint32_t native_legacy_retirement_calls,native_legacy_retired_generation,native_legacy_presented_generation,native_legacy_retired_frames;
volatile uint64_t native_legacy_retired_current,native_legacy_retired_pending;
char native_legacy_properties[4096];
volatile uint32_t native_legacy_client_calls,native_legacy_client_type;
volatile int native_legacy_client_pid,native_legacy_client_status=-1;
volatile uint64_t native_legacy_client_task,native_legacy_client_object;
char native_legacy_client_class[64];
extern kern_return_t OSKextLoadKextWithIdentifier(const char *);
extern int boot_progress_prepare_scanout(void) __attribute__((weak_import));
extern void boot_progress_cancel_scanout(void) __attribute__((weak_import));
extern void boot_progress_stage(const char *) __attribute__((weak_import));
volatile uint32_t native_legacy_prepare_calls,native_legacy_prepare_reason,native_legacy_prepare_attempts;
volatile uint32_t native_legacy_prepare_failures,native_legacy_prepare_retried,native_legacy_prepare_max_attempts;
volatile uint64_t native_legacy_prepare_wait_us;
static uint64_t probeNowUs(void) {uint64_t ns;absolutetime_to_nanoseconds(mach_absolute_time(),&ns);return ns/1000;}
static void houjiScreenFrame(bool blank);
bool native_legacy_prepare_scanout(void) {
    native_legacy_prepare_calls=native_legacy_prepare_calls+1;native_legacy_prepare_reason=0;native_legacy_prepare_attempts=0;
    houjiScreenFrame(false);
    if (!boot_progress_prepare_scanout) return true;
    if (ml_at_interrupt_context()) {native_legacy_prepare_reason=1;return false;}
    if (!ml_get_interrupts_enabled()) {native_legacy_prepare_reason=2;return false;}
    // Yield to any in-flight diagnostic writer; never spin on a preempted
    // holder or claim a frame that the console can still overwrite.
    const uint64_t began=probeNowUs();
    for (unsigned attempt=0;attempt<100;++attempt) {
        native_legacy_prepare_attempts=attempt+1;
        if (boot_progress_prepare_scanout()) {
            if(attempt) {
                native_legacy_prepare_retried=native_legacy_prepare_retried+1;native_legacy_prepare_wait_us=native_legacy_prepare_wait_us+(probeNowUs()-began);
                if(attempt+1>native_legacy_prepare_max_attempts)native_legacy_prepare_max_attempts=attempt+1;
            }
            return true;
        }
        IOSleep(1);
    }
    native_legacy_prepare_failures=native_legacy_prepare_failures+1;native_legacy_prepare_wait_us=native_legacy_prepare_wait_us+(probeNowUs()-began);
    native_legacy_prepare_reason=3;
    if(boot_progress_cancel_scanout)boot_progress_cancel_scanout();
    return false;
}
// Every exit of the display probes passes here. A probe that did not publish the display (stage 10) says where it stopped, once
// per exit: without the display the OS finds no framebuffer, and the stage is otherwise visible only in memory.
__attribute__((noinline)) void native_legacy_display_checkpoint(void) {
    __asm__ volatile("" ::: "memory");
    if(native_legacy_stage==10)return;
    IOLog("NativeLegacyDisplay: not published: stage %u meta %d init %u surface %d/%u probe %u start %u dt %u scale %d\n",
          native_legacy_stage,native_legacy_meta_status,native_legacy_init_result,native_legacy_surface_status,
          native_legacy_surface_found,native_legacy_probe_match,native_legacy_start_result,native_legacy_dt_attached,
          native_legacy_unit_scale_status);
}
__attribute__((noinline)) void native_legacy_gop_mapping_checkpoint(void) {__asm__ volatile("" ::: "memory");}
__attribute__((noinline)) void native_legacy_client_checkpoint(void) {__asm__ volatile("" ::: "memory");}
void native_legacy_pm_observed(unsigned stage,IOReturn status,unsigned long ordinal) {
    native_legacy_pm_stage=stage;native_legacy_pm_status=status;native_legacy_pm_ordinal=(uint32_t)ordinal;
    native_legacy_pm_calls=native_legacy_pm_calls+1;
    if(stage==3)native_legacy_pm_callbacks=native_legacy_pm_callbacks+1;
}
__attribute__((noinline)) void native_legacy_swap_validation_checkpoint(bool,unsigned,const void *,const void *) {__asm__ volatile("" ::: "memory");}
// Last rejected swap request, copied from the original request layout the validator reads (offsets
// qualified in NativeLegacyDisplay::validateSwap). Observation only; nothing here changes the verdict.
volatile uint32_t native_legacy_swap_accepted_count,native_legacy_swap_rejected_count,native_legacy_rej_reason;
volatile uint64_t native_legacy_rej_surfaces[4];
volatile uint32_t native_legacy_rej_state[3],native_legacy_rej_options[3],native_legacy_rej_size[2],native_legacy_rej_rects[2][4];
char native_legacy_rej_class[32];
volatile uint64_t native_legacy_rej_surface[7];   // width, height, format, planes, stride, allocation, descriptor bytes of the last rejected surface
void native_legacy_surface_rejected(uint64_t width,uint64_t height,uint32_t format,uint32_t planes,uint64_t stride,uint64_t allocation,uint64_t bytes) {
    native_legacy_rej_surface[0]=width;native_legacy_rej_surface[1]=height;native_legacy_rej_surface[2]=format;native_legacy_rej_surface[3]=planes;
    native_legacy_rej_surface[4]=stride;native_legacy_rej_surface[5]=allocation;native_legacy_rej_surface[6]=bytes;
}
// The display's request layout (rectangles, masks, options, dimensions, surfaces); the iPadOS 17 one when the display has none.
extern "C" const unsigned native_legacy_request_layout[6] __attribute__((weak_import));
static void recordRejectedSwap(unsigned reason,const void *request,const void *surface) {
    const unsigned char *bytes=reinterpret_cast<const unsigned char *>(request);
    if(!bytes)return;
    static const unsigned ios17[6]={17,81,792,804,816,2624};
    const unsigned *layout=&native_legacy_request_layout?native_legacy_request_layout:ios17;
    native_legacy_rej_reason=reason;
    uint64_t surfaces[4]={};memcpy(surfaces,bytes+layout[5],sizeof(surfaces));
    for(unsigned i=0;i<4;++i)native_legacy_rej_surfaces[i]=surfaces[i];
    for(unsigned i=0;i<3;++i){uint32_t a=0,b=0;memcpy(&a,bytes+layout[2]+4*i,4);memcpy(&b,bytes+layout[3]+4*i,4);
        native_legacy_rej_state[i]=a;native_legacy_rej_options[i]=b;}
    uint32_t w=0,h=0;memcpy(&w,bytes+layout[4],4);memcpy(&h,bytes+layout[4]+4,4);native_legacy_rej_size[0]=w;native_legacy_rej_size[1]=h;
    const unsigned rectOffsets[2]={layout[0],layout[1]};
    for(unsigned r=0;r<2;++r){uint32_t rect[4]={};memcpy(rect,bytes+rectOffsets[r],sizeof(rect));
        for(unsigned i=0;i<4;++i)native_legacy_rej_rects[r][i]=rect[i];}
    char name[32]={};
    if(surface){const OSObject *object=reinterpret_cast<const OSObject *>(surface);
        const OSMetaClass *meta=object->getMetaClass();const char *cls=meta?meta->getClassName():nullptr;
        if(cls)strlcpy(name,cls,sizeof(name));}
    memcpy(native_legacy_rej_class,name,sizeof(name));
}
// Content statistics of presented frames (copy = kind 0, blank fill = kind 1): the first 32 are kept, with the time
// in seconds since the first frame. A per-frame record shows the animation cadence and when the OS blanks the panel.
#define NATIVE_LEGACY_FRAMES 32
volatile uint32_t native_legacy_frame_count;
volatile uint32_t native_legacy_frame_kind[NATIVE_LEGACY_FRAMES];
volatile uint32_t native_legacy_frame_time[NATIVE_LEGACY_FRAMES];
volatile uint64_t native_legacy_frame_stats[NATIVE_LEGACY_FRAMES][5];
static uint64_t frameEpoch;
void native_legacy_frame_observed(unsigned kind,uint64_t count,uint64_t minx,uint64_t miny,uint64_t maxx,uint64_t maxy) {
    if(kind==1)houjiScreenFrame(true);
    uint32_t n=native_legacy_frame_count;
    uint64_t now,frequency;
    __asm__ volatile("isb\n\tmrs %0, cntpct_el0":"=r"(now));__asm__ volatile("mrs %0, cntfrq_el0":"=r"(frequency));
    if(!frameEpoch)frameEpoch=now;
    if(n<NATIVE_LEGACY_FRAMES) {
        native_legacy_frame_kind[n]=kind;
        native_legacy_frame_time[n]=frequency?(uint32_t)((now-frameEpoch)/frequency):0;
        native_legacy_frame_stats[n][0]=count;native_legacy_frame_stats[n][1]=minx;native_legacy_frame_stats[n][2]=miny;
        native_legacy_frame_stats[n][3]=maxx;native_legacy_frame_stats[n][4]=maxy;
    }
    native_legacy_frame_count=n+1;
    if(n<NATIVE_LEGACY_FRAMES)
        printf("sheng-fb: frame %u kind %u: %llu lit pixels in (%llu,%llu)-(%llu,%llu)\n",n,kind,count,minx,miny,maxx,maxy);
}
volatile uint32_t native_legacy_frame_colors[8][4];
volatile uint64_t native_legacy_frame_color_counts[8][4],native_legacy_frame_color_other[8];
// Called right after the matching native_legacy_frame_observed(); fills slot count-1 (or the blank slot).
void native_legacy_frame_colors_observed(const uint32_t *colors,const uint64_t *counts,uint64_t other) {
    uint32_t n=native_legacy_frame_count;
    if(!n || n>8)return;   // dominant colours are kept for the first eight frames only
    n-=1;
    for(unsigned i=0;i<4;++i){native_legacy_frame_colors[n][i]=colors[i];native_legacy_frame_color_counts[n][i]=counts[i];}
    native_legacy_frame_color_other[n]=other;
}
// The life of every accepted swap, from the kernel's side: validated (the client submitted it), offered to the GPU copy (or started on the CPU),
// and retired. Times are microseconds since boot; the last 128 are kept (about 1 s at 120 Hz).
struct SwapEvent {uint64_t submitted,offered,done;uint32_t number;};
static SwapEvent swapEvents[128];static uint32_t swapEventCount;
static uint64_t houjiCpuFrameCounter;
extern "C" uint64_t houji_cpu_frame_activity(void) {
    return __atomic_load_n(&houjiCpuFrameCounter,__ATOMIC_RELAXED);
}
// Timeline events for the console's tl (HoujiCpuIdle.c): 4 the vsync tick sent, 5/6/7 a swap submitted/offered to the copy/retired.
extern "C" void houji_tev(unsigned kind,uint32_t v);
extern "C" void native_legacy_swap_stage(unsigned stage) {
    const uint64_t now=probeNowUs();
    if(stage==0)houji_tev(5,swapEventCount+1);
    uint32_t total=swapEventCount;
    if(stage==0) {
        __atomic_fetch_add(&houjiCpuFrameCounter,1ULL,__ATOMIC_RELAXED);
        SwapEvent &e=swapEvents[total%128];e={now,0,0,total+1};swapEventCount=total+1;return;
    }
    uint32_t first=total>128?total-128:0;
    for(uint32_t i=first;i<total;++i) {
        SwapEvent &e=swapEvents[i%128];
        if(stage==1 && !e.offered && !e.done){e.offered=now;houji_tev(6,e.number);return;}
        if(stage==2 && !e.done){e.done=now;if(!e.offered)e.offered=now;houji_tev(7,e.number);return;}
    }
}
extern "C" unsigned native_legacy_swap_timeline(char *out,unsigned cap) {
    unsigned at=0;out[0]=0;
    uint32_t total=swapEventCount,first=total>128?total-128:0;
    for(uint32_t i=first;i<total && at+90<cap;++i) {
        const SwapEvent &e=swapEvents[i%128];
        uint64_t previous=i>first?swapEvents[(i-1)%128].submitted:e.submitted;
        at+=snprintf(out+at,cap-at,"W%u t=%llu.%03llus +%llums offer=%lldms done=%lldms\n",e.number,(unsigned long long)(e.submitted/1000000),
            (unsigned long long)((e.submitted/1000)%1000),(unsigned long long)((e.submitted-previous)/1000),
            e.offered?(long long)((e.offered-e.submitted)/1000):-1LL,e.done?(long long)((e.done-e.submitted)/1000):-1LL);
    }
    return at;
}
// The display refresh tick (NativeLegacyDisplay, vsync): vsync messages sent, arms, idle stops, late ticks, starts, refresh
// properties reported at that rate, and the rate.
static volatile uint64_t vsyncEvents[6];
static volatile unsigned vsyncHz;
// Each tick event while the diagnostic export holds a ring (BootDiagExport.c kernel.vsync.bin): (mach time << 3) | event, events as above
// (0 armed, 1 sent, 2 idle stop, 3 late, 4 started, 5 refresh reported). native_legacy_vsync_count counts every one.
extern "C" {uint64_t *native_legacy_vsync_ring;volatile uint32_t native_legacy_vsync_count;}
void native_legacy_vsync_observed(unsigned event,unsigned hz) {
    if(event==1)houji_tev(4,hz);
    if(event<6)vsyncEvents[event]=vsyncEvents[event]+1;
    vsyncHz=hz;
    if(uint64_t *ring=native_legacy_vsync_ring) {
        const uint32_t n=__atomic_fetch_add(&native_legacy_vsync_count,1u,__ATOMIC_RELAXED);
        ring[n&65535]=(mach_absolute_time()<<3)|(event&7);
    }
}
// What the compositor presents and where each frame goes (NativeLegacyDisplay.cpp native_legacy_formats).
extern "C" volatile uint32_t native_legacy_formats[10] __attribute__((weak_import));
// The scanout report: the prepare counters, the refresh tick (sent stays 0 while no client asks for vsync messages: the macOS render server
// paces itself with its own display timer at the published refresh interval), then the formats: swaps accepted as BGRA/compressed BGRA/half
// float, refused for their format with the last such format, and the frames' paths: fetched by the display pipes, copied by the GPU client
// (8-bit/half float), converted by the CPU (8-bit/half float).
extern "C" unsigned native_legacy_prepare_report(char *out,unsigned cap) {
    unsigned at=(unsigned)snprintf(out,cap,"prepare calls=%u failures=%u retried=%u max_attempts=%u waited_ms=%llu vsync hz=%u sent=%llu arms=%llu idle=%llu late=%llu start=%llu refresh=%llu",
        native_legacy_prepare_calls,native_legacy_prepare_failures,native_legacy_prepare_retried,native_legacy_prepare_max_attempts,
        (unsigned long long)(native_legacy_prepare_wait_us/1000),vsyncHz,(unsigned long long)vsyncEvents[1],(unsigned long long)vsyncEvents[0],
        (unsigned long long)vsyncEvents[2],(unsigned long long)vsyncEvents[3],(unsigned long long)vsyncEvents[4],(unsigned long long)vsyncEvents[5]);
    if(&native_legacy_formats && at<cap) {
        const volatile uint32_t *f=native_legacy_formats;
        at+=(unsigned)snprintf(out+at,cap-at," fmt %u/%u/%u no %u:%08x direct %u gpu %u/%u cpu %u/%u",f[0],f[1],f[2],f[3],f[4],f[5],f[6],f[7],f[8],f[9]);
    }
    return at;
}
void native_legacy_swap_validation_observed(bool accepted,unsigned reason,const void *request,const void *surface) {
    if(accepted)native_legacy_swap_stage(0);
    if(accepted)native_legacy_swap_accepted_count=native_legacy_swap_accepted_count+1;
    else {native_legacy_swap_rejected_count=native_legacy_swap_rejected_count+1;recordRejectedSwap(reason,request,surface);}
    native_legacy_swap_validation_calls=native_legacy_swap_validation_calls+1;
    native_legacy_swap_validation_result=accepted;native_legacy_swap_validation_reason=reason;
    native_legacy_swap_request=(uintptr_t)request;native_legacy_swap_surface=(uintptr_t)surface;
    native_legacy_swap_validation_checkpoint(accepted,reason,request,surface);
}
// Time of the pixel copy into the scanout buffer (counter ticks): swaps completed, last/maximum/sum, for the banner.
volatile uint64_t native_legacy_copy_n,native_legacy_copy_last,native_legacy_copy_max,native_legacy_copy_sum,native_legacy_copy_bytes_last,native_legacy_copy_bytes_sum;
void native_legacy_copy_timing_observed(uint64_t ticks,uint64_t bytes) {
    native_legacy_copy_bytes_last=bytes;native_legacy_copy_bytes_sum=native_legacy_copy_bytes_sum+bytes;
    native_legacy_copy_n=native_legacy_copy_n+1;native_legacy_copy_last=ticks;native_legacy_copy_sum=native_legacy_copy_sum+ticks;
    if(ticks>native_legacy_copy_max)native_legacy_copy_max=ticks;
    if(native_legacy_copy_n<=32) {
        uint64_t frequency;__asm__ volatile("mrs %0, cntfrq_el0":"=r"(frequency));
        printf("sheng-fb: copy %u: %llu bytes in %llu us\n",(unsigned)native_legacy_copy_n,bytes,frequency?ticks*1000000/frequency:0);
    }
}
// The time between consecutive delivered frames, in buckets <=20 ms (60 Hz pace), <=34 (30 Hz), <=100 (a visible stutter), <=500 and
// longer (idle or a stall): console "disp" prints them, "disp reset" clears them. Averages over a window count the pauses between
// gestures too (root111: 17 fps over 17 s of swipes, while frames.trace showed 62 fps inside each swipe).
// houji_frame_fast splits the first bucket for high refresh: <=9 ms (120 Hz pace, 8.3 ms plus jitter) and <=12 ms (90 Hz, 11.1 ms).
extern "C" {volatile uint64_t houji_frame_intervals[5];volatile uint64_t houji_frame_fast[2];volatile uint64_t houji_frame_last;}
static void houji_frame_interval(void) {
    const uint64_t now=mach_absolute_time(),last=houji_frame_last;houji_frame_last=now;
    if(!last || now<=last)return;
    uint64_t ns=0;absolutetime_to_nanoseconds(now-last,&ns);
    if(ns<=9000000ull)__atomic_add_fetch(&houji_frame_fast[0],1ULL,__ATOMIC_RELAXED);
    else if(ns<=12000000ull)__atomic_add_fetch(&houji_frame_fast[1],1ULL,__ATOMIC_RELAXED);
    const uint64_t ms=ns/1000000ull;
    const unsigned bucket=ms<=20?0:ms<=34?1:ms<=100?2:ms<=500?3:4;
    __atomic_add_fetch(&houji_frame_intervals[bucket],1ULL,__ATOMIC_RELAXED);
}
__attribute__((noinline)) void native_legacy_transfer_observed(IOReturn status,const void *request,uint64_t bytes) {
    native_legacy_transfer_calls=native_legacy_transfer_calls+1;
    if(status==kIOReturnSuccess)houji_frame_interval();
    if(status==kIOReturnSuccess)native_legacy_swap_stage(2);
    native_legacy_transfer_status=status;native_legacy_transfer_request=(uintptr_t)request;native_legacy_transfer_bytes=bytes;
    if(status!=kIOReturnSuccess && boot_progress_stage) {
        char message[120];snprintf(message,sizeof(message),"DISPLAY COPY FAILED status=%08x prepare=%u tries=%u",
          (unsigned)status,native_legacy_prepare_reason,native_legacy_prepare_attempts);
        boot_progress_stage(message);
    }
}
// houji gfr (off by default, gfr=1 on): the last frame copied again 150 ms and 1 s after it, while no newer frame came. The Always On flip
// book swaps each frame 7 ms after submitting its render (root712: backboardd "rendering update ... swapped surface"), where the display
// coprocessor would wait for the render; the GPU copy read the surface before the render landed, and the panel kept that black frame for
// the minute until the next one. A refresh is offered with houji_gpu_refresh_token as its display, which the completion ignores
// (scripts/unixnu-gop-refresh.patch); a real swap arriving meanwhile takes the CPU copy once.
// Off by default since the flip book draws its frames itself (adrenometal ...-flipbook-blit.patch): the refreshes did not fix Always On,
// and a frame arriving while one is in flight takes the 40-50 ms CPU copy, a hitch at the start of an animation.
extern "C" {char houji_gpu_refresh_token;volatile uint32_t houji_gpu_refresh_stats[3];}   // [0] refreshes accepted, [1] refused, [2] frames remembered
static IOLock *gOfferLock;
static IOMemoryDescriptor *gOfferMemory;
static uint64_t gOfferStride,gOfferAt;
static uint32_t gOfferWidth,gOfferHeight,gOfferFormat,gOfferRefreshes;
static void gpuRefreshThread(void *,wait_result_t) {
    for(;;) {
        IOSleep(50);
        IOMemoryDescriptor *memory=nullptr;uint64_t stride=0;uint32_t width=0,height=0,format=0;
        IOLockLock(gOfferLock);
        if(gOfferMemory) {
            uint64_t ns=0;absolutetime_to_nanoseconds(mach_absolute_time()-gOfferAt,&ns);
            if(ns>=(gOfferRefreshes?1000000000ull:150000000ull)) {
                memory=gOfferMemory;memory->retain();stride=gOfferStride;width=gOfferWidth;height=gOfferHeight;format=gOfferFormat;
                if(++gOfferRefreshes>=2){gOfferMemory->release();gOfferMemory=nullptr;}
            }
        }
        IOLockUnlock(gOfferLock);
        if(!memory)continue;
        const bool ok=gpuHandoffPresenter && native_gop_gpu_offer(gpuHandoffPresenter,&houji_gpu_refresh_token,memory,stride,width,height,format);
        houji_gpu_refresh_stats[ok?0:1]=houji_gpu_refresh_stats[ok?0:1]+1;
        memory->release();
    }
}
static void gpuRemember(IOMemoryDescriptor *memory,uint64_t stride,uint32_t width,uint32_t height,uint32_t format) {
    static int enabled=-1;
    if(enabled<0){unsigned v=0;PE_parse_boot_argn("gfr",&v,sizeof v);enabled=v==1;}
    if(!enabled)return;
    if(!gOfferLock) {
        static volatile uint32_t starting;
        if(!__sync_bool_compare_and_swap(&starting,0,1))return;
        IOLock *lock=IOLockAlloc();if(!lock)return;
        gOfferLock=lock;
        thread_t t=nullptr;if(kernel_thread_start(gpuRefreshThread,nullptr,&t)==KERN_SUCCESS)thread_deallocate(t);
    }
    memory->retain();
    IOLockLock(gOfferLock);
    IOMemoryDescriptor *old=gOfferMemory;
    gOfferMemory=memory;gOfferStride=stride;gOfferWidth=width;gOfferHeight=height;gOfferFormat=format;
    gOfferAt=mach_absolute_time();gOfferRefreshes=0;
    IOLockUnlock(gOfferLock);
    if(old)old->release();
    houji_gpu_refresh_stats[2]=houji_gpu_refresh_stats[2]+1;
}
bool native_legacy_gpu_offer(void *display,IOMemoryDescriptor *memory,uint64_t stride,uint32_t width,uint32_t height,uint32_t format) {
    const bool ok=gpuHandoffPresenter && native_gop_gpu_offer(gpuHandoffPresenter,display,memory,stride,width,height,format);
    if(ok && memory)gpuRemember(memory,stride,width,height,format);
    return ok;
}
void native_legacy_gpu_fallback_observed(int status) {
    native_legacy_gpu_last_status=(uint32_t)status;native_legacy_gpu_fallbacks=native_legacy_gpu_fallbacks+1;
}
__attribute__((noinline)) void native_legacy_retirement_observed(IOService *display) {
    const unsigned char *bytes=reinterpret_cast<const unsigned char *>(display);
    uint64_t current=0,pending=0;uint32_t completed=0,presented=0,frames=0;
    memcpy(&current,bytes+5472,8);memcpy(&pending,bytes+5480,8);
    memcpy(&completed,bytes+5820,4);memcpy(&presented,bytes+5824,4);memcpy(&frames,bytes+252,4);
    native_legacy_retired_current=current;native_legacy_retired_pending=pending;
    native_legacy_retired_generation=completed;native_legacy_presented_generation=presented;native_legacy_retired_frames=frames;
    native_legacy_retirement_calls=native_legacy_retirement_calls+1;
}
// The display object's properties as they are now (the registration copy above predates setDisplayRefreshProperties and the rest): for the
// UFS log. Returns the bytes written (NUL-terminated).
extern "C" unsigned native_legacy_properties_now(char *out,unsigned cap) {
    if(!out || !cap)return 0;
    out[0]=0;
    IOService *display=reinterpret_cast<IOService *>(native_legacy_object);
    if(!display)return 0;
    OSSerialize *xml=OSSerialize::withCapacity(8192);
    unsigned size=0;
    if(xml && display->serializeProperties(xml)) {
        size=xml->getLength();if(size>=cap)size=cap-1;
        memcpy(out,xml->text(),size);out[size]=0;
    }
    OSSafeReleaseNULL(xml);
    return size;
}
void native_legacy_registration_observed(IOService *display) {
    native_legacy_registration_calls=native_legacy_registration_calls+1;
    OSSerialize *xml=OSSerialize::withCapacity(2048);
    if(xml && display->serializeProperties(xml)) {
        unsigned size=xml->getLength();if(size>=sizeof(native_legacy_properties))size=sizeof(native_legacy_properties)-1;
        memcpy(native_legacy_properties,xml->text(),size);native_legacy_properties[size]=0;native_legacy_properties_length=size;
    }
    OSSafeReleaseNULL(xml);
}
void native_legacy_client_enter(task_t task,uint32_t type) {
    native_legacy_client_calls=native_legacy_client_calls+1;native_legacy_client_task=(uintptr_t)task;
    native_legacy_client_type=type;native_legacy_client_pid=task?proc_pid((proc_t)get_bsdtask_info(task)):0;
}
// Every framebuffer user client seen (object, pid), with what it does: the original client's vtable is copied and two entries (externalMethod, slot 168,
// and registerNotificationPort(port,type,refCon), slot 175) are pointed at wrappers that count and forward to the original function. The original code
// is not touched; only this object's vptr names the copy. XNU's ARM64 vptr points at slot 0 (the original code dispatches with ldr x8,[vptr,#slot*8]).
enum {kSeenClients=8,kSelectors=96,kRegEvents=8,kVtableSlots=256};
struct ClientStat {
    uintptr_t object;int pid;uint32_t calls,fails;uint32_t selector_calls[kSelectors],selector_fails[kSelectors],selector_status[kSelectors];
    unsigned regs;struct {uint32_t type;uint64_t port;uint32_t ref,status;} reg[kRegEvents];
    uint64_t sel6_first[3],sel6_last[3];uint32_t sel6_distinct;uint64_t sel6_seen[8][3];uint32_t sel6_calls[8],sel6_fails[8],sel6_status[8];
    uint32_t seq_count;struct {uint32_t a,b,c,status,done,presented;} seq[24];
    uintptr_t original_external,original_register;
};
static ClientStat seenClients[kSeenClients];static unsigned seenClientCount;
typedef IOReturn (*ExternalFn)(IOUserClient *,uint32_t,IOExternalMethodArguments *,IOExternalMethodDispatch *,OSObject *,void *);
typedef IOReturn (*RegisterFn)(IOUserClient *,mach_port_t,UInt32,UInt32);
static ClientStat *statFor(IOUserClient *client) {
    for(unsigned i=0;i<seenClientCount;++i)if(seenClients[i].object==(uintptr_t)client)return &seenClients[i];
    return nullptr;
}
static IOReturn wrappedExternal(IOUserClient *client,uint32_t selector,IOExternalMethodArguments *args,IOExternalMethodDispatch *dispatch,OSObject *target,void *ref) {
    ClientStat *stat=statFor(client);
    IOReturn status=stat?reinterpret_cast<ExternalFn>(stat->original_external)(client,selector,args,dispatch,target,ref):kIOReturnNotAttached;
    if(stat) {
        if(selector==6 && args && args->scalarInput && args->scalarInputCount>=3) {
            const uint64_t *in=args->scalarInput;
            if(!stat->sel6_distinct && !stat->sel6_first[0] && !stat->sel6_first[1])memcpy(stat->sel6_first,in,sizeof stat->sel6_first);
            memcpy(stat->sel6_last,in,sizeof stat->sel6_last);
            int at=-1;
            for(unsigned k=0;k<stat->sel6_distinct && k<8;++k)if(!memcmp(stat->sel6_seen[k],in,24))at=(int)k;
            if(at<0 && stat->sel6_distinct<8){at=(int)stat->sel6_distinct++;memcpy(stat->sel6_seen[at],in,24);}
            if(stat->seq_count<24){
                auto &e=stat->seq[stat->seq_count++];e.a=(uint32_t)in[0];e.b=(uint32_t)in[1];e.c=(uint32_t)in[2];e.status=(uint32_t)status;
                const unsigned char *object=reinterpret_cast<const unsigned char *>(native_legacy_object);
                e.done=e.presented=0;if(object){memcpy(&e.done,object+5820,4);memcpy(&e.presented,object+5824,4);}
            }
            if(at>=0){++stat->sel6_calls[at];if(status)++stat->sel6_fails[at];stat->sel6_status[at]=(uint32_t)status;}
        }
        ++stat->calls;if(status)++stat->fails;
        if(selector<kSelectors){++stat->selector_calls[selector];if(status)++stat->selector_fails[selector];stat->selector_status[selector]=(uint32_t)status;}
    }
    return status;
}
static IOReturn wrappedRegister(IOUserClient *client,mach_port_t port,UInt32 type,UInt32 refCon) {
    ClientStat *stat=statFor(client);
    IOReturn status=stat?reinterpret_cast<RegisterFn>(stat->original_register)(client,port,type,refCon):kIOReturnNotAttached;
    if(stat && stat->regs<kRegEvents){auto &e=stat->reg[stat->regs++];e.type=type;e.port=(uint64_t)(uintptr_t)port;e.ref=refCon;e.status=(uint32_t)status;}
    return status;
}
static void interpose(IOUserClient *client,int pid) {
#if __has_feature(ptrauth_calls)
    // The vtable pointer and its entries are signed: a copied vtable would not authenticate. Clients are not interposed.
    (void)client;(void)pid;return;
#endif
    if(seenClientCount>=kSeenClients)return;
    ClientStat &stat=seenClients[seenClientCount];
    memset(&stat,0,sizeof stat);
    uintptr_t *vtable=*reinterpret_cast<uintptr_t **>(client);
    uintptr_t *copy=static_cast<uintptr_t *>(IOMalloc(kVtableSlots*sizeof(uintptr_t)));
    if(!copy)return;
    memcpy(copy,vtable,kVtableSlots*sizeof(uintptr_t));
    stat.object=(uintptr_t)client;stat.pid=pid;stat.original_external=copy[168];stat.original_register=copy[175];
    copy[168]=(uintptr_t)&wrappedExternal;copy[175]=(uintptr_t)&wrappedRegister;
    ++seenClientCount;
    *reinterpret_cast<uintptr_t **>(client)=copy;
}
// The display object's state words the original wait selector tests (offsets 5832..5864, as dwords), for the log.
extern "C" unsigned native_legacy_state_words(char *out,unsigned cap) {
    out[0]=0;
    const unsigned char *object=reinterpret_cast<const unsigned char *>(native_legacy_object);
    if(!object)return 0;
    unsigned at=snprintf(out,cap,"d+5808:");
    for(unsigned o=5808;o<5872 && at+16<cap;o+=4){uint32_t v;memcpy(&v,object+o,4);at+=snprintf(out+at,cap-at," %x",v);}
    return at;
}
extern "C" unsigned native_legacy_clients_dump(char *out,unsigned cap) {
    unsigned at=0;out[0]=0;
    for(unsigned c=0;c<seenClientCount && at+120<cap;++c) {
        const ClientStat &s=seenClients[c];
        at+=snprintf(out+at,cap-at,"C%u pid=%d calls=%u fails=%u regs=%u",c,s.pid,s.calls,s.fails,s.regs);
        for(unsigned r=0;r<s.regs && r<kRegEvents && at+60<cap;++r)
            at+=snprintf(out+at,cap-at," reg(t%u,p%llx,r%x)=%x",s.reg[r].type,(unsigned long long)s.reg[r].port,s.reg[r].ref,s.reg[r].status);
        at+=snprintf(out+at,cap-at,"\n");
        for(unsigned k=0;k<s.sel6_distinct && k<8 && at+100<cap;++k)
            at+=snprintf(out+at,cap-at,"  sel6 args %llx %llx %llx: %u calls %u fails last %x\n",(unsigned long long)s.sel6_seen[k][0],(unsigned long long)s.sel6_seen[k][1],(unsigned long long)s.sel6_seen[k][2],s.sel6_calls[k],s.sel6_fails[k],s.sel6_status[k]);
        for(unsigned k=0;k<s.seq_count && at+90<cap;++k)
            at+=snprintf(out+at,cap-at,"  s6#%u %x %x %x -> %x [5820]=%x [5824]=%x\n",k,s.seq[k].a,s.seq[k].b,s.seq[k].c,s.seq[k].status,s.seq[k].done,s.seq[k].presented);
        unsigned n=0;
        for(unsigned sel=0;sel<kSelectors && at+40<cap;++sel) {
            if(!s.selector_calls[sel])continue;
            if(!n)at+=snprintf(out+at,cap-at,"  sel");
            at+=snprintf(out+at,cap-at," %u:%u/%u/%x",sel,s.selector_calls[sel],s.selector_fails[sel],s.selector_status[sel]);
            if(++n%6==0)at+=snprintf(out+at,cap-at,"\n  sel");
        }
        if(n)at+=snprintf(out+at,cap-at,"\n");
    }
    return at;
}
void native_legacy_client_observed(IOReturn status,IOUserClient *client) {
    if(client && !status)interpose(client,native_legacy_client_pid);
    native_legacy_client_status=status;native_legacy_client_object=(uintptr_t)client;
    if(client)strlcpy(native_legacy_client_class,client->getMetaClass()->getClassName(),sizeof(native_legacy_client_class));
    native_legacy_client_checkpoint();
}
__attribute__((noinline)) bool native_legacy_gop_mapping_observed(IOService *object,IOMemoryMap *mapping,uint32_t width,uint32_t height) {
    if((uintptr_t)object!=native_legacy_object)panic("NativeLegacyDisplay: wrong mapping owner");
    native_legacy_gop_map=(uintptr_t)mapping;native_legacy_gop_virtual=mapping->getVirtualAddress();
    native_legacy_gop_physical=mapping->getPhysicalAddress();native_legacy_gop_bytes=mapping->getLength();
    native_legacy_gop_width=width;native_legacy_gop_height=height;
    if(boot_progress_pulse_anchor && !diagnosticAnchorMapping) {
        PE_Video anchorVideo={};
        if(!PE_current_console(&anchorVideo) && anchorVideo.v_depth==32 &&
           anchorVideo.v_rowBytes<=65536 &&
           anchorVideo.v_width==width && anchorVideo.v_height==height &&
           anchorVideo.v_baseAddr==mapping->getPhysicalAddress() && !anchorVideo.v_rotate) {
            mapping->retain();
            if(boot_progress_pulse_anchor(mapping->getVirtualAddress(),mapping->getLength(),width,height,
                (unsigned)anchorVideo.v_rowBytes))diagnosticAnchorMapping=mapping;
            else mapping->release();
        }
    }
    native_legacy_gop_mapping_checkpoint();
    unsigned enabled=0;PE_parse_boot_argn("offline-legacy-unit-scale",&enabled,sizeof(enabled));
    if(!enabled)return true;
    // houji rs=2 (scripts/unixnu-gop-scale.patch): the compositor renders 800 x 1780 for the 1200 x 2670 panel, so the UI scale that keeps
    // 400 x 890 points is 2, not the line's 3.
    {unsigned rs=0;PE_parse_boot_argn("rs",&rs,sizeof(rs));if(rs==2 && enabled==3)enabled=2;}
    native_legacy_unit_scale_calls=native_legacy_unit_scale_calls+1;native_legacy_unit_scale_status=1;
    unsigned phase=0;PE_parse_boot_argn("offline-legacy-phase",&phase,sizeof(phase));
    PE_Video video={};
    // The value is the UI scale: logical points = actual scanout pixels / scale (1..3). It changes
    // only the published display-scale; the scanout copy still moves one actual pixel per pixel.
    if(enabled<1 || enabled>3 || phase!=4 || unitScaleChosen || PE_current_console(&video) ||
       video.v_width!=width || video.v_height!=height || video.v_rotate ||
       mapping->getPhysicalAddress()!=video.v_baseAddr)return false;
    // Explicit offline UI policy: `enabled` actual GOP scanout pixels per logical
    // point in each direction (1 = native pixels). This is not physical pixel density,
    // panel timing, an Apple device identity or a synthesized mode list.
    unitScaleChosen=IORegistryEntry::fromPath("/chosen",gIODTPlane);
    if(!unitScaleChosen || !publishOrMatchWord(unitScaleChosen,"display-scale",enabled,unitScaleAdded) ||
       !publishOrMatchWord(unitScaleChosen,"display-rotation",video.v_rotate,unitRotationAdded)) {
        finishUnitScalePolicy(false);return false;
    }
    OSData *scale=OSDynamicCast(OSData,unitScaleChosen->getProperty("display-scale"));
    OSData *rotation=OSDynamicCast(OSData,unitScaleChosen->getProperty("display-rotation"));
    uint32_t actualScale=0,actualRotation=0;
    if(!scale || !rotation || scale->getLength()!=4 || rotation->getLength()!=4) {
        finishUnitScalePolicy(false);return false;
    }
    memcpy(&actualScale,scale->getBytesNoCopy(),4);memcpy(&actualRotation,rotation->getBytesNoCopy(),4);
    native_legacy_chosen_scale=actualScale;native_legacy_chosen_rotation=actualRotation;
    native_legacy_unit_scale_status=actualScale==enabled && actualRotation==video.v_rotate?0:2;
    if(native_legacy_unit_scale_status){finishUnitScalePolicy(false);return false;}
    return true;
}
__attribute__((noreturn,noinline)) void native_legacy_backend_guard(unsigned slot,void *object,void *caller) {
    native_legacy_guard_slot=slot;native_legacy_guard_object=(uintptr_t)object;native_legacy_guard_caller=(uintptr_t)caller;
    panic("NativeLegacyDisplay: leaf=%u caller=%llx stage=%u PM=%u swap=%u/%u copy=%08x bytes=%llu retire=%u handoff=%u/%u",
      slot,(uint64_t)(uintptr_t)caller,native_legacy_stage,native_legacy_pm_stage,
      native_legacy_swap_validation_result,native_legacy_swap_validation_reason,
      (unsigned)native_legacy_transfer_status,native_legacy_transfer_bytes,native_legacy_retirement_calls,
      native_legacy_prepare_reason,native_legacy_prepare_attempts);
}
void native_legacy_display_probe(void);
void native_legacy_display_probe(void) {
    // The registration path and optional original-userclient inspection both
    // reach this boot-thread entry. Run class constructors only once; a second
    // postModLoad would attempt to register the same metaclasses again.
    if(native_legacy_stage)return;
    native_legacy_stage=1;void *handle=OSMetaClass::preModLoad(g_kernel_kmod_info.name);
    if(!handle){native_legacy_display_checkpoint();return;}
    native_legacy_display_static_init();native_gop_presenter_static_init();native_legacy_meta_status=OSMetaClass::postModLoad(handle);
    if(native_legacy_meta_status){native_legacy_display_checkpoint();return;}
    PE_Video video={};native_legacy_stage=2;
    if(PE_current_console(&video) || !video.v_baseAddr || !video.v_width || !video.v_height || video.v_depth!=32
        || video.v_rotate || video.v_width>16384 || video.v_height>16384 || video.v_rowBytes<video.v_width*4
        || video.v_rowBytes>UINT64_MAX/video.v_height){native_legacy_display_checkpoint();return;}
    IOService *display=native_legacy_display_allocate();native_legacy_object=(uintptr_t)display;
    if(!display){native_legacy_display_checkpoint();return;}
    native_legacy_object_size=display->getMetaClass()->getClassSize();
    native_legacy_parent_match=(display->metaCast("IOMobileFramebufferLegacy") && display->metaCast("IOMobileFramebuffer") && display->metaCast("IOService"));
    native_legacy_stage=3;native_legacy_init_result=display->init();
    unsigned phase=1;PE_parse_boot_argn("offline-legacy-phase",&phase,sizeof(phase));
    if(native_legacy_init_result && (phase==2 || phase==3 || phase==4)) {
        // IOSurface matches the real IOBSD resource, published by bsd_autoconf.
        // Retain this actual object until that normal lifecycle boundary.
        pendingLegacyDisplay=display;return;
    }
    native_legacy_stage=7;display->release();native_legacy_released=1;native_legacy_stage=8;
    native_legacy_display_checkpoint();
}
void native_legacy_display_late_probe(void);
extern void native_keystore_probe(void);
extern void native_hid_input_probe(void);
extern void houji_touch_start(void);
extern void houji_buttons_start(void);
extern void houji_camera_frames_publish(void);
extern "C" void sheng_gpu_pool_probe(void);
extern "C" void sheng_gpu_power_probe(void);
extern "C" void sheng_wifi_probe(void);
extern "C" void houji_battery_probe(void);
// IOKit's busy services while the registry is not quiet: the network configuration names interfaces only once IOKit is quiet (or after its
// 240 s limit), and the TimeSync clock manager waits for quiet too, so a service whose matching never ends holds up the network, TimeSync
// and everything waiting on them (macOS run28: en0 named after 240 s, WindowServer waiting on clocksyncd). Every 10 s for 10 minutes, while
// the root's busy count is not 0, the busy leaves (a busy service none of whose children is busy) are logged when the set changes: class,
// name, busy count, and whether the service's own matching has finished.
extern "C" int boot_kthread_report_nth(const char *prefix, unsigned nth, char *name, unsigned name_size, char *out, unsigned size);
// [0] the latest busy set, [1..3] matching threads that are not idle, for the diagnostic page (BootLog.c).
extern "C" {char native_iokit_busy_text[4][192];}
namespace {
// IOKit's matching threads, once, when the same busy set has stayed for two rounds: which thread holds a service's matching and where.
void reportConfigThreads() {
    unsigned kept = 1;
    for (unsigned n = 0, tries = 0; n < 16 && tries < 64; ++tries) {
        char name[64], where[400];
        // The kernel task's lock is only tried: a busy lock is taken again a little later.
        if (boot_kthread_report_nth("IOConfigThread", n, name, sizeof name, where, sizeof where)) {
            if (n >= 1 && tries > 8) break;
            IOSleep(5);
            continue;
        }
        IOLog("IOKit matching thread %u %s: %s\n", n, name, where);
        if (kept < 4) snprintf(native_iokit_busy_text[kept++], sizeof native_iokit_busy_text[0], "T%u %.40s %.140s", n, name, where);
        ++n;
    }
}
void busyReport(void *, wait_result_t) {
    char last[400] = "";
    unsigned same = 0;
    bool threadsShown = false;
    for (unsigned round = 1; round <= 60; ++round) {
        IOSleep(10000);
        IOService *root = IOService::getServiceRoot();
        const UInt32 busy = root ? root->getBusyState() : 0;
        char line[400];
        int at = snprintf(line, sizeof line, "IOKit busy %u:", (unsigned)busy);
        unsigned shown = 0;
        if (busy) {
            if (IORegistryIterator *it = IORegistryIterator::iterateOver(gIOServicePlane, kIORegistryIterateRecursively)) {
                while (OSObject *object = it->getNextObject()) {
                    IOService *service = OSDynamicCast(IOService, object);
                    if (!service || !service->getBusyState()) continue;
                    bool busyChild = false;
                    if (OSIterator *children = service->getChildIterator(gIOServicePlane)) {
                        while (OSObject *child = children->getNextObject()) {
                            IOService *c = OSDynamicCast(IOService, child);
                            if (c && c->getBusyState()) {busyChild = true; break;}
                        }
                        children->release();
                    }
                    if (busyChild) continue;
                    if (at < (int)sizeof line - 2)
                        at += snprintf(line + at, sizeof line - at, " %s(%s,%u,%c)", service->getName(), service->getMetaClass()->getClassName(),
                                       (unsigned)service->getBusyState(), (service->getState() & kIOServiceMatchedState) ? 'm' : '-');
                    if (++shown >= 8) break;
                }
                it->release();
            }
        }
        if (strcmp(line, last)) {
            IOLog("%s\n", line);
            strlcpy(last, line, sizeof last);
            snprintf(native_iokit_busy_text[0], sizeof native_iokit_busy_text[0], "%u s %.170s", round * 10, line);
            same = 0;
        } else if (busy && ++same == 2 && !threadsShown) {
            threadsShown = true;
            reportConfigThreads();
        }
        if (!busy && round > 3) break;
    }
    thread_terminate(current_thread());
}
}  // namespace

// houji: the scanout report (native_legacy_prepare_report: prepare calls, refresh tick, swap formats accepted/refused, GPU or CPU path)
// on the console every 10 s for 10 minutes, whenever it changed; sheng reads it through its diagnostic export.
static void displayReport(void *, wait_result_t) {
    static char last[400], now[400];
    for (unsigned t = 0; t < 60; ++t) {
        IOSleep(10000);
        native_legacy_prepare_report(now, sizeof now);
        if (strcmp(now, last)) {strlcpy(last, now, sizeof last); IOLog("HOUJI DISPLAY: %s\n", now);}
    }
}
// houji aod (on by default, aod=0 off) / apt (off by default, apt=1 on): the display capabilities MobileGestalt reads from the D93AP display node IODeviceTree:/arm-io/disp0:
// aod=1 "always-on-time" (DeviceSupportsAlwaysOnTime, which Display & Brightness tests for its Always On row) and "always-on-device"
// (DeviceSupportsAlwaysOnDisplay). Without the FrameInfo reports every lock crashed backboardd: QuartzCore's Always On flip book asserts
// display_iomfb()->frame_info_enabled() in CA::WindowServer::IOMFBFlipBook::swap_frame (windowserver-iomfb-flipbook.cpp:232; root708,
// 3 of 3 power-key locks), SpringBoard was restarted and the lock screen came back lit; aod=1 therefore turns them on (below); apt=1 "supports-apt" (SupportsPerseus: the adaptive refresh panel, ProMotion — off by default because
// APT down-throttles UI animations to 48/60 Hz on the GOP framebuffer: root702 apt=0 lifted launch <=9 ms frames from 2-14% to 64-67%).
extern "C" volatile int native_legacy_frameinfo_override;   // NativeLegacyDisplay.cpp: -1 follows fb-frameinfo
static void houjiDisplayNode() {
    unsigned aod=1,apt=0;
    PE_parse_boot_argn("aod",&aod,sizeof aod);PE_parse_boot_argn("apt",&apt,sizeof apt);
    // The flip book needs the FrameInfo keys and their reports (fb-frameinfo=2, NativeLegacyDisplay.cpp; level 1 advertises the keys but
    // sends nothing, and the render server then never drew past the boot logo, root710): with aod=1 that level unless fb-frameinfo is given.
    {unsigned fi=0;if(aod==1 && !PE_parse_boot_argn("fb-frameinfo",&fi,sizeof fi) && native_legacy_frameinfo_override<0)native_legacy_frameinfo_override=2;}
    if(aod!=1 && apt!=1)return;
    IORegistryEntry *armio=IORegistryEntry::fromPath("/arm-io",gIODTPlane);
    if(!armio){IOLog("HOUJI AOD: no /arm-io\n");return;}
    IORegistryEntry *node=IORegistryEntry::fromPath("/arm-io/disp0",gIODTPlane);
    bool made=false;
    if(!node) {
        node=new IORegistryEntry;
        if(node && node->init()) {
            node->setName("disp0");node->setName("disp0",gIODTPlane);
            if(OSData *n=OSData::withBytes("disp0",6)){node->setProperty("name",n);n->release();}
            made=node->attachToParent(armio,gIODTPlane);
        }
        if(!made){OSSafeReleaseNULL(node);armio->release();IOLog("HOUJI AOD: disp0 not attached\n");return;}
    }
    const uint32_t one=1;
    if(aod==1) {
        static const char *const keys[]={"always-on-time","always-on-device"};
        for(const char *key:keys)
            if(OSData *v=OSData::withBytes(&one,sizeof one)){node->setProperty(key,v);v->release();}
    }
    if(apt==1)if(OSData *v=OSData::withBytes(&one,sizeof one)){node->setProperty("supports-apt",v);v->release();}
    IOLog("HOUJI AOD: /arm-io/disp0 %s,%s%s\n",made?"made":"found",aod==1?" always-on-time always-on-device":"",apt==1?" supports-apt":"");
    node->release();armio->release();
}
// houji srgb (on by default, srgb=0 off; iOS 18 houji_srgb, fork fe50a5b): report an sRGB display (/product artwork-display-gamut, P3 in board.toml)
// before launchd, so MobileGestalt's HasExtendedColorDisplay is false and WebKit draws its layers in 8-bit BGRA surfaces instead of
// the two-plane RGB10A8 ones the Metal translator only shadows (Safari's page area stayed black). MobileGestalt caches its answers,
// so a data-reset boot needs the argument too.
static void houjiSrgbProduct() {
    unsigned srgb=1;PE_parse_boot_argn("srgb",&srgb,sizeof srgb);
    if(srgb!=1)return;
    IORegistryEntry *product=IORegistryEntry::fromPath("/product",gIODTPlane);
    if(!product){IOLog("HOUJI SRGB: no /product\n");return;}
    static const char gamut[]="sRGB";
    if(OSData *v=OSData::withBytes(gamut,sizeof gamut)){product->setProperty("artwork-display-gamut",v);v->release();}
    IOLog("HOUJI SRGB: /product artwork-display-gamut set to sRGB\n");
    product->release();
}
// houji scr (scr=1 by default, scr=0 off): the panel follows iOS's display power, as the iOS 16/18 port's HoujiScreen.cpp did (fork
// kernel/overlay/iokit/Kernel/houji-buttons/HoujiScreen.cpp). scr=1: iOS's requests reach the framebuffer's state setter
// (scripts/unixnu-gop-power.patch, NativeLegacyDisplay::applyStateRequest: the "requested" word, 0 off). scr=2: a blank swap (all layers
// off over black) turns the panel off and the next frame turns it on. Off: brightness 0, DCS display off (0x28) and with psl=1 sleep in
// (0x10); on: sleep out (0x11, 120 ms) when it slept, display on (0x29), then the brightness the panel reported before the first off
// (DCS 0x52). Commands go through DSI0's command DMA FIFO (one page at 0x0ae94000) with HoujiBacklightProtocol.h; no DSI register is
// read or written before the first command. Console: "screen off|on|state|mode N|LEVEL".
#include "HoujiBacklightProtocol.h"
// [0] stage (1 mapped, -1 map failed) [1] panel on [2] level [3] commands sent [4] failed [5] last cause (1 iOS, 2 blank, 4 console)
// [6] iOS state requests [7] level read from the panel [8] last requested word [9] last powered word [10] blank swaps [11] mode
extern "C" {volatile int32_t houji_screen_stats[12];}
namespace {
IOMemoryMap *gDsiMap;
volatile uint8_t *gDsi;
uint32_t dsiRead(void *,unsigned off) {
    const uint32_t v=*reinterpret_cast<volatile uint32_t *>(gDsi+off);
    __asm__ volatile("dmb oshld" ::: "memory");
    return v;
}
void dsiWrite(void *,unsigned off,uint32_t v) {
    __asm__ volatile("dmb oshst" ::: "memory");
    *reinterpret_cast<volatile uint32_t *>(gDsi+off)=v;
    __asm__ volatile("dsb osh" ::: "memory");
}
HoujiDsiCommand gDsiCmd;
unsigned gScreenLevel;
bool gScreenOn=true,gScreenSlept,gScreenSleepIn,gScreenByBlank;
uint32_t gScreenReq;   // 0 none; 1 off, 2 on; bits 8+: cause
uint32_t gLevelReq;    // 0 none; 0x80000000 | level
IOLock *gScreenLock;
volatile uint32_t gFrameSeq,gBlankSeq;
volatile int32_t *const sst=houji_screen_stats;
bool screenMap() {
    if(gDsi)return true;
    IODeviceMemory *m=IODeviceMemory::withRange(0x0ae94000ULL,0x1000);
    gDsiMap=m?m->map(kIOMapAnywhere|kIOMapInhibitCache):nullptr;
    OSSafeReleaseNULL(m);
    if(!gDsiMap){sst[0]=-1;return false;}
    gDsi=reinterpret_cast<volatile uint8_t *>(gDsiMap->getVirtualAddress());
    gDsiCmd.io={nullptr,dsiRead,dsiWrite};
    sst[0]=1;return true;
}
// one transfer, waited for with 1 ms sleeps (the protocol's 50 ms command limit)
bool screenSend(const uint32_t *words,unsigned count) {
    if(!screenMap())return false;
    gDsiCmd.failed=false;
    if(!gDsiCmd.begin(words,count,probeNowUs())){sst[4]=sst[4]+1;return false;}
    for(unsigned i=0;i<80;++i) {
        const int r=gDsiCmd.poll(probeNowUs());
        if(r){if(r<0){sst[4]=sst[4]+1;gDsiCmd.failed=false;}else sst[3]=sst[3]+1;return r>0;}
        IOSleep(1);
    }
    sst[4]=sst[4]+1;return false;
}
bool screenDcs(uint8_t command) {const uint32_t w=0x80050000u|command;return screenSend(&w,1);}
bool screenLevel(unsigned level) {
    const uint32_t words[2]={0xc0390003u,0xff000051u|((level&255)<<16)|((level>>8)<<8)};
    return screenSend(words,2);
}
bool screenReadLevel(unsigned *level) {
    if(!screenMap())return false;
    gDsiCmd.failed=false;
    if(!gDsiCmd.readBrightness(probeNowUs()))return false;
    int r=0;
    for(unsigned i=0;i<80 && !(r=gDsiCmd.poll(probeNowUs()));++i)IOSleep(1);
    if(r<=0){gDsiCmd.failed=false;return false;}
    for(unsigned i=0;i<50;++i) {
        const uint32_t control=dsiRead(nullptr,0x1d4);
        if(dsiRead(nullptr,0x110)&(1u<<24))return false;
        if((control>>16)>=4)return houjiBacklightReadback(control,dsiRead(nullptr,0x6c),level);
        IOSleep(1);
    }
    return false;
}
void screenOff(int cause) {
    if(!gScreenOn)return;
    if(!gScreenLevel) {
        unsigned level=0;
        if(screenReadLevel(&level) && level>=HBL_MIN && level<=HBL_MAX){gScreenLevel=level;sst[7]=(int32_t)level;}
    }
    if(gScreenLevel)screenLevel(0);
    const bool ok=screenDcs(0x28);
    if(ok && gScreenSleepIn){screenDcs(0x10);IOSleep(5);gScreenSlept=true;}
    gScreenOn=false;sst[1]=0;sst[5]=cause;
    IOLog("HOUJI SCREEN: off (%s)%s%s, level %u\n",cause==1?"iOS":cause==2?"blank":"console",ok?"":" FAILED",gScreenSlept?", asleep":"",gScreenLevel);
}
void screenOn(int cause) {
    if(gScreenOn)return;
    if(gScreenSlept){screenDcs(0x11);IOSleep(120);gScreenSlept=false;}
    const bool ok=screenDcs(0x29);
    IOSleep(1);
    if(gScreenLevel)screenLevel(gScreenLevel);
    gScreenOn=true;gScreenByBlank=false;sst[1]=1;sst[5]=cause;
    IOLog("HOUJI SCREEN: on (%s)%s, level %u\n",cause==1?"iOS":cause==2?"blank":"console",ok?"":" FAILED",gScreenLevel);
}
void screenThread(void *,wait_result_t) {
    for(;;) {
        IOLockLock(gScreenLock);
        if(!gScreenReq && !gLevelReq) {
            // while a blank swap holds the panel off, look for the next frame every 50 ms
            uint64_t deadline=0;clock_interval_to_deadline(gScreenByBlank?50:1000,kMillisecondScale,&deadline);
            IOLockSleepDeadline(gScreenLock,(void *)&gScreenReq,deadline,THREAD_UNINT);
        }
        const uint32_t req=gScreenReq,level=gLevelReq;gScreenReq=gLevelReq=0;
        IOLockUnlock(gScreenLock);
        if(level){gScreenLevel=level&0xffff;sst[2]=(int32_t)gScreenLevel;if(gScreenOn)screenLevel(gScreenLevel);}
        if((req&3)==1){screenOff((int)(req>>8));if((req>>8)==2)gScreenByBlank=true;}
        else if((req&3)==2)screenOn((int)(req>>8));
        else if(gScreenByBlank && !gScreenOn) {
            // a frame after the blank one, still there 50 ms later (a blank swap's own fill finishes within a few ms)
            const uint32_t seq=gFrameSeq;
            if(seq!=gBlankSeq){IOSleep(50);if(gFrameSeq!=gBlankSeq)screenOn(2);}
        }
    }
}
void screenPost(uint32_t req) {
    if(!gScreenLock)return;
    IOLockLock(gScreenLock);gScreenReq=req;IOLockWakeup(gScreenLock,(void *)&gScreenReq,false);IOLockUnlock(gScreenLock);
}
}  // namespace
static void houjiScreenStart() {
    unsigned mode=1;PE_parse_boot_argn("scr",&mode,sizeof mode);
    unsigned sleepIn=0;PE_parse_boot_argn("psl",&sleepIn,sizeof sleepIn);
    gScreenSleepIn=sleepIn==1;sst[11]=(int32_t)mode;sst[1]=1;
    if(!mode || gScreenLock || !(gScreenLock=IOLockAlloc()))return;
    thread_t t=nullptr;
    if(kernel_thread_start(screenThread,nullptr,&t)==KERN_SUCCESS)thread_deallocate(t);
    IOLog("HOUJI SCREEN: mode %u (%s), panel sleep %s\n",mode,mode==1?"iOS state":"blank swaps",gScreenSleepIn?"on":"off");
}
// From NativeLegacyDisplay::applyStateRequest (scripts/unixnu-gop-power.patch), before the original setter.
extern "C" void houji_display_state_request(uint32_t skipRequested,uint32_t requested,uint32_t skipPowered,uint32_t powered,bool notify) {
    const int32_t n=sst[6];sst[6]=n+1;
    if(!skipRequested)sst[8]=(int32_t)requested;
    if(!skipPowered)sst[9]=(int32_t)powered;
    if(n<64)IOLog("HOUJI SCREEN: state request %d: requested %u%s powered %u%s notify %d\n",n,requested,skipRequested?" (skip)":"",
                  powered,skipPowered?" (skip)":"",notify);
    if(sst[11]==1 && !skipRequested)screenPost(requested?(2u|0x100u):(1u|0x100u));
}
static void houjiScreenFrame(bool blank) {
    if(blank) {
        gBlankSeq=gFrameSeq;sst[10]=sst[10]+1;
        // not the render server's first frame after a start (frame 0 of every backboardd is a blank swap)
        if(sst[11]==2 && gFrameSeq>120)screenPost(1u|0x200u);
    } else gFrameSeq=gFrameSeq+1;
}
extern "C" void houji_screen_command(const char *what) {
    if(!strcmp(what,"state")) {
        const volatile int32_t *s=houji_screen_stats;
        IOLog("HOUJI SCREEN STATE: stage %d on %d level %d sent %d failed %d cause %d ios-requests %d panel-level %d requested %d powered %d blanks %d mode %d frames %u\n",
              s[0],s[1],s[2],s[3],s[4],s[5],s[6],s[7],s[8],s[9],s[10],s[11],gFrameSeq);
        IOLog("HOUJI SCREEN REFRESH: accepted %u refused %u remembered %u\n",houji_gpu_refresh_stats[0],houji_gpu_refresh_stats[1],houji_gpu_refresh_stats[2]);
        if(gDsi)IOLog("HOUJI SCREEN DSI: ctrl %08x status %08x cmd-mode %08x int %08x dma-ctrl %08x\n",dsiRead(nullptr,4),dsiRead(nullptr,8),
                      dsiRead(nullptr,0x15c),dsiRead(nullptr,0x110),dsiRead(nullptr,0x3c));
    }
    else if(!strncmp(what,"mode ",5)){sst[11]=what[5]-'0';IOLog("HOUJI SCREEN: mode %d\n",sst[11]);}
    else if(!strcmp(what,"off"))screenPost(1u|0x400u);
    else if(!strcmp(what,"on"))screenPost(2u|0x400u);
    else {
        unsigned v=0;for(const char *c=what;*c>='0' && *c<='9';++c)v=v*10+(unsigned)(*c-'0');
        if(v>=HBL_MIN && v<=HBL_MAX && gScreenLock){IOLockLock(gScreenLock);gLevelReq=0x80000000u|v;IOLockWakeup(gScreenLock,(void *)&gScreenReq,false);IOLockUnlock(gScreenLock);}
    }
}
static void houjiScreenLevel(unsigned level) {
    if(level<HBL_MIN)level=HBL_MIN;
    if(level>HBL_MAX)level=HBL_MAX;
    if(!gScreenLock)return;
    IOLockLock(gScreenLock);gLevelReq=0x80000000u|level;IOLockWakeup(gScreenLock,(void *)&gScreenReq,false);IOLockUnlock(gScreenLock);
}
// houji bl (on by default, bl=0 off; the iOS 16/18 port's HoujiBacklight, fork kernel/overlay/iokit/Kernel/houji-buttons/HoujiScreen.cpp): the brightness
// service CoreBrightness, BrightnessControl and SpringBoardFoundation look for. It keeps its own class: user space's
// io_object_conforms_to(..., "AppleARMBacklight") answers yes for it (patches/xnu/houji-backlight.patch), and backboardd's
// IODisplayParameters writes are let through by the NativeSandboxGrantProcess property (UniXNU zzwb-native-sandbox-grant-set-properties).
// Without any backlight the power key never locked (root461-483). This port has no panel command path, so levels are only recorded
// (console "bl") and, since the panel command path (scr), sent to the panel as DCS 0x51 levels (blp=0: recorded only).
extern "C" {volatile uint32_t houji_bl_stats[4];}   // [0] registered, [1] brightness writes, [2] last 0..65536 value, [3] refused writes
class HoujiBacklight : public IOService {
    OSDeclareDefaultStructors(HoujiBacklight)
public:
    // The panel's range in milli-nits (BrightnessMilliNits, as AppleARMBacklight publishes it): without it CoreBrightness read
    // MaxNits = MinNits = 0 (root714), and the Always On flip book's frames came out black. 2 to 600 nits: the panel's SDR range.
    static constexpr uint64_t kMinMilliNits=2000,kMaxMilliNits=600000;
    static uint64_t milliNits(unsigned fraction) {return kMinMilliNits+(uint64_t)fraction*(kMaxMilliNits-kMinMilliNits)/65536;}
    static OSDictionary *range(uint64_t lo,uint64_t hi,uint64_t value) {
        OSDictionary *d=OSDictionary::withCapacity(3);
        OSNumber *a=OSNumber::withNumber(lo,32),*b=OSNumber::withNumber(hi,32),*v=OSNumber::withNumber(value,32);
        if(d && a && b && v){d->setObject("min",a);d->setObject("max",b);d->setObject("value",v);}
        else OSSafeReleaseNULL(d);
        OSSafeReleaseNULL(a);OSSafeReleaseNULL(b);OSSafeReleaseNULL(v);
        return d;
    }
    void publish(unsigned fraction) {
        OSDictionary *p=OSDictionary::withCapacity(2),*b=range(0,65536,fraction),*n=range(kMinMilliNits,kMaxMilliNits,milliNits(fraction));
        if(p && b && n){p->setObject("brightness",b);p->setObject("BrightnessMilliNits",n);setProperty("IODisplayParameters",p);}
        OSSafeReleaseNULL(b);OSSafeReleaseNULL(n);OSSafeReleaseNULL(p);
    }
    static OSNumber *number(OSObject *o) {
        if(auto *n=OSDynamicCast(OSNumber,o))return n;
        if(auto *d=OSDynamicCast(OSDictionary,o))return OSDynamicCast(OSNumber,d->getObject("value"));
        return nullptr;
    }
    // CoreBrightness: {brightness: 0..65536 or BrightnessMilliNits (a number or {value}), FadePeriod and other display keys ignored}
    static bool values(OSObject *object,unsigned *fraction) {
        auto *d=OSDynamicCast(OSDictionary,object);
        if(!d || d->getCount()>16)return false;
        if(OSNumber *b=number(d->getObject("brightness"))) {
            if(b->unsigned64BitValue()>65536)return false;
            *fraction=b->unsigned32BitValue();return true;
        }
        if(OSNumber *m=number(d->getObject("BrightnessMilliNits"))) {
            uint64_t v=m->unsigned64BitValue();
            if(v<kMinMilliNits)v=kMinMilliNits;
            if(v>kMaxMilliNits)v=kMaxMilliNits;
            *fraction=(unsigned)((v-kMinMilliNits)*65536/(kMaxMilliNits-kMinMilliNits));return true;
        }
        return false;
    }
    IOReturn setProperties(OSObject *object) override {
        unsigned fraction=0;
        if(!values(object,&fraction)){houji_bl_stats[3]=houji_bl_stats[3]+1;return kIOReturnBadArgument;}
        houji_bl_stats[1]=houji_bl_stats[1]+1;houji_bl_stats[2]=fraction;
        publish(fraction);
        // the level to the panel (DCS 0x51 through the screen thread), linear in nits; blp=0 records it only
        static int forward=-1;
        if(forward<0){unsigned v=1;PE_parse_boot_argn("blp",&v,sizeof v);forward=v==1;}
        if(forward)houjiScreenLevel((unsigned)(milliNits(fraction)*HBL_MAX/kMaxMilliNits));
        return kIOReturnSuccess;
    }
};
OSDefineMetaClassAndStructors(HoujiBacklight,IOService)
static HoujiBacklight *gHoujiBacklight;
extern "C" bool (*houji_backlight_conforms_hook)(const OSObject *,const char *);   // patches/xnu/houji-backlight.patch
static bool houjiBacklightConforms(const OSObject *object,const char *name) {
    return object && object==gHoujiBacklight && !strcmp(name,"AppleARMBacklight");
}
static void houjiBacklightStart(IOService *provider) {
    unsigned enabled=1;PE_parse_boot_argn("bl",&enabled,sizeof enabled);
    if(enabled!=1 || gHoujiBacklight || !provider)return;
    auto *s=new HoujiBacklight;
    if(!s || !s->init() || !s->attach(provider) || !s->start(provider)) {
        if(s){s->detach(provider);s->release();}
        IOLog("HOUJI BACKLIGHT: not registered\n");return;
    }
    gHoujiBacklight=s;houji_bl_stats[0]=1;houji_bl_stats[2]=32768;houji_backlight_conforms_hook=houjiBacklightConforms;
    s->publish(32768);
    s->setProperty("backlight-control",true);
    s->setProperty("NativeSandboxGrantProcess","backboardd");
    s->registerService();
    s->release();
    IOLog("HOUJI BACKLIGHT: registered on %s\n",provider->getName());
}
void native_legacy_display_late_probe(void) {
    houjiDisplayNode();
    houjiSrgbProduct();
    houjiScreenStart();
    {thread_t thread = nullptr; if (kernel_thread_start(busyReport, nullptr, &thread) == KERN_SUCCESS) thread_deallocate(thread);}
    {thread_t thread = nullptr; if (kernel_thread_start(displayReport, nullptr, &thread) == KERN_SUCCESS) thread_deallocate(thread);}
    // First: AppleImage4's start already waits for an IOAESAccelerator, holding its expert lock (SoftwareAesProbe.cpp).
    native_keystore_probe();
    // houji: the HID input device (NativeHidInput, HidInputProbe.cpp; offline-hid-input=1), fed by HoujiTouchHid.c.
    native_hid_input_probe();
    houji_touch_start();   // HoujiTouch.cpp: the S3910 touch screen (houji_touch=1)
    houji_buttons_start(); // HoujiButtons.cpp: power and volume keys (houji_buttons=1)
    houji_camera_frames_publish();   // HoujiCameraService.cpp: the camera frames service, inert until a client starts it
    houji_battery_probe(); // cumulative opt-in battery=1..5; returns immediately without it
    // The Adreno 750 (GpuPowerProbe.cpp, sheng's staged bring-up with the houji board deltas): only with gpu-power=<1..9>.
    {unsigned gpu = 0; if (PE_parse_boot_argn("gpu-power", &gpu, sizeof gpu) && gpu) {sheng_gpu_pool_probe(); sheng_gpu_power_probe();}}
#if HOUJI_WIFI_LINK
    sheng_wifi_probe();   // WifiProbe.cpp: the WCN7850 on PCIe0, staged by wifi=<1..5>; returns at once without it
#endif
    IOService *display=pendingLegacyDisplay;if(!display){native_legacy_display_checkpoint();return;}pendingLegacyDisplay=nullptr;
    native_legacy_surface_status=OSKextLoadKextWithIdentifier("com.apple.iokit.IOSurface");
    // The IOSurface root service: iOS and iPadOS name it IOCoreSurfaceRoot; macOS leaves it unnamed, so its name is its class,
    // IOSurfaceRoot. IONameMatch takes either.
    OSDictionary *matching=OSDictionary::withCapacity(1);
    {
        const OSObject *names[]={OSString::withCString("IOCoreSurfaceRoot"),OSString::withCString("IOSurfaceRoot")};
        OSArray *list=names[0] && names[1]?OSArray::withObjects(names,2):nullptr;
        if(!matching || !list || !matching->setObject(gIONameMatchKey,list))OSSafeReleaseNULL(matching);
        OSSafeReleaseNULL(list);
        for(const OSObject *name:names)if(name)name->release();
    }
    IOService *surface=matching?IOService::waitForMatchingService(matching,5000000000ULL):nullptr;
    native_legacy_surface_found=surface!=nullptr;OSSafeReleaseNULL(surface);OSSafeReleaseNULL(matching);
    PE_Video video={};
    if(!native_legacy_surface_status && native_legacy_surface_found && !PE_current_console(&video)
        && video.v_baseAddr && video.v_width && video.v_height && video.v_depth==32
        && !video.v_rotate && video.v_width<=16384 && video.v_height<=16384
        && video.v_rowBytes>=video.v_width*4 && video.v_rowBytes<=UINT64_MAX/video.v_height) {
        native_legacy_video_base=video.v_baseAddr;native_legacy_video_bytes=video.v_rowBytes*video.v_height;
        // A real firmware framebuffer resource, with addresses and extent
        // obtained from the actual GOP handoff. It has no invented compatible,
        // display list, panel timing, GPU/fence completion or vendor registers.
        // A plain service: an IOPlatformDevice expects the platform expert as its provider (compareName calls it), not the resources.
        native_legacy_stage=4;IOService *nub=new IOService;
        native_legacy_nub=(uintptr_t)nub;bool nubAttached=false,nubStarted=false,attached=false,started=false;
        IORegistryEntry *displayTreeParent=nullptr;bool dtAttached=false;
        IOService *parent=IOService::getResourceService();
        IODeviceMemory *memory=IODeviceMemory::withRange(video.v_baseAddr,video.v_rowBytes*video.v_height);
        OSArray *ranges=OSArray::withCapacity(1);
        if(nub && memory && ranges && parent && nub->init()) {
            ranges->setObject(memory);nub->setDeviceMemory(ranges);nub->setName("NativeGOPFramebuffer");
#if defined(XNU_TARGET_OS_OSX) && XNU_TARGET_OS_OSX
            // macOS: the panel's density (12.4 inch, 3048 x 2032: 294 dots per inch), which the framebuffer reports as its dot pitch
            // and turns into the display's physical size. Without one WindowServer saw a 0 x 0 inch panel and made the unscaled
            // 3048 x 2032 mode the default (macOS run40); with it the default is the 2x mode, 1524 x 1016 points.
            {
                const uint32_t dotsPerInch=294;
                if(OSData *pitch=OSData::withBytes(&dotsPerInch,sizeof(dotsPerInch))){nub->setProperty("dot-pitch",pitch);pitch->release();}
            }
#endif
            nubAttached=nub->attach(parent);if(nubAttached)nubStarted=nub->start(parent);
            if(nubStarted) {
                unsigned phase=0;PE_parse_boot_argn("offline-legacy-phase",&phase,sizeof(phase));
                if(phase==4) {
                    // This is the actually implemented GOP display subsystem,
                    // attached to its real firmware framebuffer memory resource.
                    // No Apple/vendor compatible or panel timing is supplied.
                    displayTreeParent=IORegistryEntry::fromPath("/arm-io",gIODTPlane);
                    const char type[]="display-subsystem";OSData *data=OSData::withBytes(type,sizeof(type));
                    if(displayTreeParent && data && nub->setProperty("device_type",data)) {
                        nub->setName("gop-display",gIODTPlane);dtAttached=nub->attachToParent(displayTreeParent,gIODTPlane);
                    }
                    OSSafeReleaseNULL(data);native_legacy_dt_attached=dtAttached;
                }
                if(phase==3) {
                    IOService *presenter=native_gop_presenter_create();bool presenterAttached=false;
                    if(presenter && presenter->init() && (presenterAttached=presenter->attach(nub)) && presenter->start(nub)) {
                        // Explicit own transport service only. The incomplete
                        // original framebuffer backend is never published.
                        activeGOPPresenter=presenter;activeGOPNub=nub;nub=nullptr;nubAttached=false;nubStarted=false;
                    } else {if(presenterAttached)presenter->detach(nub);OSSafeReleaseNULL(presenter);}
                } else {
                    SInt32 score=0;native_legacy_probe_match=(phase!=4 || dtAttached) && display->probe(nub,&score)==display;
                    if(native_legacy_probe_match)attached=display->attach(nub);
                    if(attached){native_legacy_stage=5;started=display->start(nub);native_legacy_start_result=started;}
                    if(started && phase==4) {
                        activeLegacyDisplay=display;activeGOPNub=nub;native_legacy_stage=10;
                        houjiBacklightStart(display);
                        {
                            unsigned gpu=0;PE_parse_boot_argn("fb-gpu",&gpu,sizeof gpu);
                            if(gpu==1) {
                                IOService *handoff=native_gop_presenter_create();
                                // Not a child of the display subsystem's node: the original display code enumerates that node's children (int-075/077:
                                // SpringBoard found no display and crashed with the presenter attached there, registered or not).
                                IOService *home=IOService::getResourceService();
                                bool handoffAttached=false;
                                if(handoff && home)native_gop_presenter_set_source(handoff,nub);
                                if(handoff && home && handoff->init() && (handoffAttached=handoff->attach(home)) && handoff->start(home))gpuHandoffPresenter=handoff;
                                else {if(handoffAttached)handoff->detach(home);OSSafeReleaseNULL(handoff);}
                            }
                        }
                        finishUnitScalePolicy(true);
                        OSSafeReleaseNULL(displayTreeParent);
                        native_legacy_display_checkpoint();return;
                    }
                }
            }
        }
        native_legacy_stage=6;finishUnitScalePolicy(false);
        if(started)display->stop(nub);if(attached)display->detach(nub);
        if(dtAttached)nub->detachFromParent(displayTreeParent,gIODTPlane);
        if(nubStarted)nub->stop(parent);if(nubAttached)nub->detach(parent);
        OSSafeReleaseNULL(ranges);OSSafeReleaseNULL(memory);OSSafeReleaseNULL(nub);
        OSSafeReleaseNULL(displayTreeParent);
    }
    native_legacy_stage=7;display->release();native_legacy_released=1;native_legacy_stage=8;
    native_legacy_display_checkpoint();
}
}
