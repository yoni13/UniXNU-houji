// SPDX-License-Identifier: BSD-2-Clause-Patent
// houjilog: streams the unified log (info and debug included) of the camera processes into /private/var/tmp/houjilog.log, since
// the seed keeps no log archive. Uses LoggingSupport's private live stream (diagnosticd), as `log stream` does; needs the
// com.apple.private.logging.stream entitlement. Stops writing at 1 MiB.
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <stdio.h>
#include <unistd.h>

int memorystatus_control(uint32_t command, int32_t pid, uint32_t flags, void *buffer, size_t size);

@interface NSObject (HoujiLogStream)
+ (id)liveLocalStore;
- (void)prepareWithCompletionHandler:(void (^)(id source, NSError *error))handler;
- (id)initWithLiveSource:(id)source;
- (void)setFilterPredicate:(NSPredicate *)predicate;
- (void)setEventHandler:(void (^)(id event))handler;
- (void)setDroppedEventHandler:(void (^)(id dropped))handler;
- (void)setFlags:(unsigned long long)flags;
- (void)activate;
- (NSString *)composedMessage;
- (NSString *)process;
- (int)processIdentifier;
- (NSString *)subsystem;
- (NSString *)category;
- (unsigned char)logType;
@end

static FILE *gLog, *gCamLog;
static size_t gBytes;

static void put(NSString *line) {
    if (!gLog || gBytes > (1u << 20)) return;
    const char *text = line.UTF8String;
    gBytes += fprintf(gLog, "%.3f %s\n", CFAbsoluteTimeGetCurrent(), text ? text : "?");
}

static void putCam(NSString *line) {
    if (!gCamLog) gCamLog = fopen("/private/var/tmp/houjilog-cam.log", "a");
    if (!gCamLog) return;
    const char *text = line.UTF8String;
    fprintf(gCamLog, "%.3f %s\n", CFAbsoluteTimeGetCurrent(), text ? text : "?");
    fflush(gCamLog);
}

int main(void) {
    @autoreleasepool {
        struct { int32_t active; uint32_t activeAttr; int32_t inactive; uint32_t inactiveAttr; } limits = {64, 1, 64, 1};
        memorystatus_control(7, getpid(), 0, &limits, sizeof limits);
        gLog = fopen("/private/var/tmp/houjilog.log", "a");
        // Buffered, flushed twice a second: a flush per line made the stream fall behind (diagnosticd then drops events).
        if (gLog) setvbuf(gLog, NULL, _IOFBF, 1 << 16);
        dispatch_source_t flush = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(flush, DISPATCH_TIME_NOW, NSEC_PER_SEC / 2, NSEC_PER_SEC / 10);
        dispatch_source_set_event_handler(flush, ^{ if (gLog) fflush(gLog); });
        dispatch_resume(flush);
        if (!dlopen("/System/Library/PrivateFrameworks/LoggingSupport.framework/LoggingSupport", RTLD_NOW)) {
            put([NSString stringWithFormat:@"dlopen LoggingSupport: %s", dlerror()]);
            return 1;
        }
        Class storeClass = NSClassFromString(@"OSLogEventLiveStore"), streamClass = NSClassFromString(@"OSLogEventLiveStream");
        if (!storeClass || !streamClass) { put(@"no OSLogEventLiveStore/OSLogEventLiveStream"); return 1; }
        // diagnosticd applies the filter, so cameracaptured's start-up chatter from other subsystems does not crowd out the stream.
        NSPredicate *predicate = [NSPredicate predicateWithFormat:
            @"eventType == logEvent AND ((process IN {'unixnu-houjicamd', 'unixnu-houjicamtest', 'ContinuityCaptureAgent'} AND "
            @"NOT subsystem IN {'com.apple.defaults', 'com.apple.CFBundle'}) OR "
            @"(process == 'Camera') OR "
            @"(process == 'cameracaptured' AND (subsystem BEGINSWITH 'com.apple.cameracapture' OR subsystem BEGINSWITH 'com.apple.cmio' "
            @"OR subsystem BEGINSWITH 'com.apple.CoreMediaIO' OR subsystem BEGINSWITH 'com.apple.coreimage' OR (subsystem BEGINSWITH 'com.apple.coremedia' AND NOT subsystem CONTAINS 'Memory'))))"];
        // A predicate in /private/var/db/houjilog.predicate (one NSPredicate format, from a debug seed; /private/var/tmp is emptied at
        // boot) replaces the camera one, and its events are all kept (info included).
        NSString *custom = [NSString stringWithContentsOfFile:@"/private/var/db/houjilog.predicate" encoding:NSUTF8StringEncoding error:nil];
        custom = [custom stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        const BOOL customized = custom.length > 0;
        if (customized) {
            @try { predicate = [NSPredicate predicateWithFormat:custom]; put([NSString stringWithFormat:@"predicate: %@", custom]); }
            @catch (NSException *e) { put([NSString stringWithFormat:@"custom predicate refused: %@", e.reason]); }
        }
        __block id stream = nil;
        [[storeClass liveLocalStore] prepareWithCompletionHandler:^(id source, NSError *error) {
            if (!source) { put([NSString stringWithFormat:@"prepare failed: %@", error]); exit(1); }
            stream = [[streamClass alloc] initWithLiveSource:source];
            @try { [stream setFilterPredicate:predicate]; }
            @catch (NSException *e) { put([NSString stringWithFormat:@"predicate refused: %@", e.reason]); }
            [stream setDroppedEventHandler:^(id dropped) { put([NSString stringWithFormat:@"(dropped events: %@)", dropped]); }];
            [stream setEventHandler:^(id event) {
                // cameracaptured: default, error and fault messages (logType 0, 0x10, 0x11), not info (1) or debug (2): those filled the
                // 1 MiB before its first crash, and the console fetches the file slowly while the service runs the phone hot. The test
                // client's CFPrefs and CFBundle debug lines are filtered out by the predicate (they made diagnosticd drop 756 events).
                NSString *message = [event composedMessage] ?: @"";
                if (customized) {
                    if (message.length > 400) message = [message substringToIndex:400];
                    put([NSString stringWithFormat:@"%@[%d] %u %@:%@ %@", [event process], [event processIdentifier], [event logType],
                         [event subsystem] ?: @"-", [event category] ?: @"-", message]);
                    return;
                }
                // Its info lines about the capture session and its graph are kept too (what a -16401 session failure comes from).
                // cmio lines (the extension stream's start and stop) at every level but debug.
                BOOL keepInfo = [[event subsystem] hasPrefix:@"com.apple.cmio"];
                for (NSString *word in @[@"Session", @"raph", @"err", @"tream", @"ource", @"tart"])
                    if ([message rangeOfString:word].location != NSNotFound) keepInfo = YES;
                if ([[event process] isEqualToString:@"Camera"] && ([event logType] == 1 || [event logType] == 2)) return;
                if ([[event process] isEqualToString:@"cameracaptured"] && ([event logType] == 2 || ([event logType] == 1 && !keepInfo))) return;
                if (message.length > 400) message = [message substringToIndex:400];
                NSString *formatted = [NSString stringWithFormat:@"%@[%d] %u %@:%@ %@", [event process], [event processIdentifier], [event logType],
                     [event subsystem] ?: @"-", [event category] ?: @"-", message];
                put(formatted);
                if ([[event process] isEqualToString:@"Camera"] ||
                    ([message rangeOfString:@"StillImage"].location != NSNotFound) ||
                    ([message rangeOfString:@"Photo"].location != NSNotFound) ||
                    ([message rangeOfString:@"Moment"].location != NSNotFound)) {
                    putCam(formatted);
                }
            }];
            // Info messages too, not debug: streaming debug made diagnosticd drop ~1650 events a boot (houji root593/594), among them
            // cameracaptured's default lines on why its session graph never ran.
            [stream setFlags:0x1];
            [stream activate];
            put(@"houjilog streaming");
        }];
        dispatch_main();
    }
}
