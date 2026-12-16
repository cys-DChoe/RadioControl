// Radio Control 소리 엔진
//
// 앱별 볼륨 원리 (macOS 14.4+ 프로세스 탭, 드라이버 설치 없음):
//   볼륨을 100% 아래로 내린 앱만, 그 앱의 소리를 '탭'으로 받아(그동안 원래 소리는 macOS 가 꺼 줌: CATapMutedWhenTapped)
//   크기를 줄여서 지금 출력 장치로 다시 내보냄. 100% 로 돌리면 탭을 지워서 원래대로 돌아감.
//   탭은 이 앱 전용(private)이라 이 앱이 죽으면 macOS 가 같이 지우고, 그 앱 소리도 다시 나옴.
// 앱 묶기: 크롬·사파리처럼 소리를 도우미 프로세스가 내는 앱이 많음 → 그 프로세스를 띄운 '책임 앱'으로 묶음
#import "audio.h"
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <AudioToolbox/AudioServices.h>
#import <dlfcn.h>
#import <stdatomic.h>

void RCLog(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt); NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap]; va_end(ap);
    static NSDateFormatter *df; static dispatch_once_t once;
    dispatch_once(&once, ^{ df = [NSDateFormatter new]; df.dateFormat = @"MM-dd HH:mm:ss.SSS"; });
    fprintf(stderr, "%s %s\n", [df stringFromDate:NSDate.date].UTF8String, s.UTF8String);
}

@implementation RCApp @end
@implementation RCDevice @end

// ───────────── Core Audio 도우미 ─────────────
static AudioObjectPropertyAddress addr(AudioObjectPropertySelector sel, AudioObjectPropertyScope scope) {
    AudioObjectPropertyAddress a = { sel, scope, kAudioObjectPropertyElementMain };
    return a;
}
static NSData *prop_data(AudioObjectID obj, AudioObjectPropertySelector sel, AudioObjectPropertyScope scope) {
    AudioObjectPropertyAddress a = addr(sel, scope);
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(obj, &a, 0, NULL, &size) != noErr || !size) return nil;
    NSMutableData *d = [NSMutableData dataWithLength:size];
    if (AudioObjectGetPropertyData(obj, &a, 0, NULL, &size, d.mutableBytes) != noErr) return nil;
    d.length = size;
    return d;
}
static UInt32 prop_u32(AudioObjectID obj, AudioObjectPropertySelector sel, AudioObjectPropertyScope scope, UInt32 def) {
    AudioObjectPropertyAddress a = addr(sel, scope);
    UInt32 v = def, size = sizeof v;
    return AudioObjectGetPropertyData(obj, &a, 0, NULL, &size, &v) == noErr ? v : def;
}
static NSString *prop_str(AudioObjectID obj, AudioObjectPropertySelector sel) {
    AudioObjectPropertyAddress a = addr(sel, kAudioObjectPropertyScopeGlobal);
    CFStringRef s = NULL; UInt32 size = sizeof s;
    if (AudioObjectGetPropertyData(obj, &a, 0, NULL, &size, &s) != noErr || !s) return nil;
    return (__bridge_transfer NSString *)s;
}

// ───────────── 권한 (TCC, 공개 API 가 없어서 애플 예제처럼 TCC 함수를 직접 부름) ─────────────
static CFStringRef kSvc = CFSTR("kTCCServiceAudioCapture");
static void *tcc(void) {
    static void *h; static dispatch_once_t once;
    dispatch_once(&once, ^{ h = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW); });
    return h;
}
RCPermission rc_permission(void) {
    int (*pre)(CFStringRef, CFDictionaryRef) = tcc() ? dlsym(tcc(), "TCCAccessPreflight") : NULL;
    if (!pre) return RCPermissionUnknown;
    int r = pre(kSvc, NULL);
    return r == 0 ? RCPermissionGranted : r == 1 ? RCPermissionDenied : RCPermissionUnknown;
}
void rc_request_permission(void (^done)(BOOL)) {
    void (*req)(CFStringRef, CFDictionaryRef, void (^)(BOOL)) = tcc() ? dlsym(tcc(), "TCCAccessRequest") : NULL;
    if (!req) { done(NO); return; }
    req(kSvc, NULL, ^(BOOL granted) { dispatch_async(dispatch_get_main_queue(), ^{ done(granted); }); });
}

// ───────────── 앱 목록 ─────────────
static pid_t responsible_pid(pid_t pid) {
    static pid_t (*fn)(pid_t); static dispatch_once_t once;
    dispatch_once(&once, ^{ fn = dlsym(RTLD_DEFAULT, "responsibility_get_pid_responsible_for_pid"); });
    pid_t r = fn ? fn(pid) : pid;
    return r > 0 ? r : pid;
}
// 소리 프로세스 하나 → 그걸 띄운 일반 앱 (없으면 nil)
static NSRunningApplication *owner_app(pid_t pid) {
    NSRunningApplication *a = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    if (a.activationPolicy == NSApplicationActivationPolicyRegular && a.bundleIdentifier) return a;
    pid_t r = responsible_pid(pid);
    if (r != pid) {
        NSRunningApplication *b = [NSRunningApplication runningApplicationWithProcessIdentifier:r];
        if (b.bundleIdentifier && b.activationPolicy != NSApplicationActivationPolicyProhibited) return b;
    }
    return a.activationPolicy == NSApplicationActivationPolicyAccessory && a.bundleIdentifier ? a : nil;
}
typedef struct { AudioObjectID obj; pid_t pid; BOOL running; } Proc;
// 앱(bundle) → 그 앱의 소리 프로세스들
static NSDictionary<NSString *, NSMutableArray<NSValue *> *> *app_procs(NSMutableDictionary<NSString *, NSRunningApplication *> *apps) {
    NSMutableDictionary *out = [NSMutableDictionary new];
    NSData *d = prop_data(kAudioObjectSystemObject, kAudioHardwarePropertyProcessObjectList, kAudioObjectPropertyScopeGlobal);
    const AudioObjectID *ids = d.bytes;
    for (NSUInteger i = 0; i < d.length / sizeof(AudioObjectID); i++) {
        Proc p = { ids[i], 0, NO };
        p.pid = (pid_t)prop_u32(p.obj, kAudioProcessPropertyPID, kAudioObjectPropertyScopeGlobal, 0);
        if (p.pid <= 0 || p.pid == getpid()) continue;
        p.running = prop_u32(p.obj, kAudioProcessPropertyIsRunningOutput, kAudioObjectPropertyScopeGlobal, 0) != 0;
        NSRunningApplication *a = owner_app(p.pid);
        if (!a || [a.bundleIdentifier isEqualToString:NSBundle.mainBundle.bundleIdentifier]) continue;
        NSString *bid = a.bundleIdentifier;
        if (!out[bid]) out[bid] = [NSMutableArray new];
        [out[bid] addObject:[NSValue value:&p withObjCType:@encode(Proc)]];
        if (apps) apps[bid] = a;
    }
    return out;
}
NSArray<RCApp *> *rc_apps(void) {
    NSMutableDictionary<NSString *, NSRunningApplication *> *apps = [NSMutableDictionary new];
    NSDictionary *procs = app_procs(apps);
    NSMutableArray *list = [NSMutableArray new];
    for (NSString *bid in procs) {
        RCApp *r = [RCApp new]; NSRunningApplication *a = apps[bid];
        r.bundleID = bid; r.name = a.localizedName ?: bid; r.icon = a.icon;
        for (NSValue *v in procs[bid]) { Proc p; [v getValue:&p]; if (p.running) r.playing = YES; }
        // 제어 센터·Siri·전원 소리 같은 메뉴 막대/시스템 앱은 지금 소리를 낼 때만 보여 줌 (목록을 짧게)
        if (a.activationPolicy != NSApplicationActivationPolicyRegular && !r.playing) continue;
        [list addObject:r];
    }
    [list sortUsingComparator:^NSComparisonResult(RCApp *a, RCApp *b) {
        if (a.playing != b.playing) return a.playing ? NSOrderedAscending : NSOrderedDescending;
        return [a.name localizedCaseInsensitiveCompare:b.name];
    }];
    return list;
}

// ───────────── 탭 (앱 하나당 하나) ─────────────
@class RCGain;
@interface RCTap : NSObject {
@public
    RCGain *gain;           // 메인 스레드가 바꾸고 소리 스레드가 읽음
    float cur;              // 소리 스레드 전용 (갑자기 바꾸면 '틱' 소리가 나서 버퍼마다 조금씩 따라감)
    UInt32 tapChannels;     // 소리 스레드에서 읽음 (속성 대신 바로 읽게)
    _Atomic int shortIn, noIn;   // 문제 세기: 입력이 출력보다 짧았던 버퍼 수, 입력이 아예 없던 버퍼 수
}
@property (copy) NSString *bundleID;
@property (copy) NSArray<NSNumber *> *procs;
@property AudioObjectID tapID, aggID, outDev;
@property AudioDeviceIOProcID proc;
@property UInt32 tapCh;
@end
@implementation RCTap @end

// 탭 만들기·지우기는 시간이 걸려서(수십~수백 ms) 메인 스레드가 아니라 gCtl 줄에서만 함 → 메뉴·슬라이더가 안 멈춤.
// gTaps 는 gCtl 에서만 만짐. 볼륨 값은 앱마다 RCGain 하나에 담아서 메인(슬라이더)이 바로 쓰고 소리 스레드가 바로 읽음
static NSMutableDictionary<NSString *, RCTap *> *gTaps;
static dispatch_queue_t gCtl;
@interface RCGain : NSObject { @public _Atomic float v; } @end
@implementation RCGain @end
static NSMutableDictionary<NSString *, RCGain *> *gGains;

static inline float gain_value(RCGain *g) { return g ? atomic_load_explicit(&g->v, memory_order_relaxed) : 1.0f; }
static RCGain *gain_for(NSString *bid, float initial) {
    @synchronized (gGains) {
        RCGain *g = gGains[bid];
        if (!g) { g = [RCGain new]; atomic_store(&g->v, initial); gGains[bid] = g; }
        return g;
    }
}
static void (^gChanged)(void);
static dispatch_queue_t gIOQueue;

static NSString *volKey(NSString *bid) { return [@"vol." stringByAppendingString:bid]; }
float rc_app_volume(NSString *bid) {
    NSNumber *n = [NSUserDefaults.standardUserDefaults objectForKey:volKey(bid)];
    return n ? MIN(MAX(n.floatValue, 0), 1) : 1;
}

static void destroy_tap(RCTap *t, NSString *why) {
    if (t.aggID) {
        if (t.proc) { AudioDeviceStop(t.aggID, t.proc); AudioDeviceDestroyIOProcID(t.aggID, t.proc); }
        AudioHardwareDestroyAggregateDevice(t.aggID);
    }
    if (t.tapID) AudioHardwareDestroyProcessTap(t.tapID);
    t.aggID = 0; t.tapID = 0; t.proc = NULL;
    RCLog(@"탭 지움: %@ (%@)", t.bundleID, why);
}

static inline BOOL c0_once(UInt32 ch) { return ch == 0; }
// 소리 스레드: 탭으로 받은 소리 × 볼륨 → 출력 장치
static void render(RCTap *t, const AudioBufferList *in, AudioBufferList *out) {
    // 출력은 먼저 0 으로
    for (UInt32 b = 0; b < out->mNumberBuffers; b++) memset(out->mBuffers[b].mData, 0, out->mBuffers[b].mDataByteSize);
    // 입력 중 맨 뒤 버퍼들이 탭 (출력 장치에 입력이 있으면 그게 앞에 옴)
    UInt32 need = t->tapChannels ?: 2, got = 0; int first = (int)in->mNumberBuffers;
    while (first > 0 && got < need) { first--; got += in->mBuffers[first].mNumberChannels; }
    if (!got) { atomic_fetch_add_explicit(&t->noIn, 1, memory_order_relaxed); return; }
    const AudioBuffer *ib = &in->mBuffers[first];
    UInt32 inCh = ib->mNumberChannels ?: 1;
    UInt32 frames = ib->mDataByteSize / (sizeof(float) * inCh);
    const float *src = ib->mData;
    // 탭이 버퍼 여러 개(채널마다 하나)로 올 수도 있음
    const float *srcR = NULL;
    if (inCh == 1 && first + 1 < (int)in->mNumberBuffers) srcR = in->mBuffers[first + 1].mData;
    float target = gain_value(t->gain);
    // 한 버퍼(약 10ms)에 0.3 넘게는 안 바꿈: 탭을 막 만들었을 때(0 에서 시작) 소리가 '틱' 없이 30ms 동안 들어오게
    float g0 = t->cur, want = target;
    if (want - g0 > 0.3f) want = g0 + 0.3f; else if (g0 - want > 0.3f) want = g0 - 0.3f;
    float step = frames ? (want - g0) / frames : 0;
    // 출력 채널 0,1 에만 씀 (채널이 많은 오디오 장치도 앞 두 채널이 스피커)
    UInt32 ch = 0;
    for (UInt32 b = 0; b < out->mNumberBuffers && ch < 2; b++) {
        AudioBuffer *ob = &out->mBuffers[b];
        UInt32 oc = ob->mNumberChannels ?: 1;
        UInt32 of = ob->mDataByteSize / (sizeof(float) * oc);
        UInt32 n = MIN(frames, of);
        if (n < of && c0_once(ch)) atomic_fetch_add_explicit(&t->shortIn, 1, memory_order_relaxed);
        float *dst = ob->mData;
        for (UInt32 c = 0; c < oc && ch < 2; c++, ch++) {
            float g = g0;
            for (UInt32 f = 0; f < n; f++, g += step) {
                float l = src[f * inCh], r = inCh >= 2 ? src[f * inCh + 1] : (srcR ? srcR[f] : l);
                float s = (ch == 0) ? l : r;
                if (oc == 1 && out->mNumberBuffers == 1) s = (l + r) * 0.5f;   // 모노 장치
                dst[f * oc + c] = s * g;
            }
        }
    }
    t->cur = want;
}

static NSString *device_uid(AudioObjectID dev) { return prop_str(dev, kAudioDevicePropertyDeviceUID); }

static RCTap *make_tap(NSString *bid, NSArray<NSNumber *> *procs, float vol) {
    AudioObjectID out = rc_default_output();
    NSString *outUID = device_uid(out);
    if (!outUID) { RCLog(@"출력 장치를 못 찾음 → %@ 탭 안 만듦", bid); return nil; }
    RCTap *t = [RCTap new];
    t.bundleID = bid; t.procs = procs; t.outDev = out;
    t->gain = gain_for(bid, vol); t->cur = 0;   // 0 에서 시작해 30ms 동안 올라감 (켜지는 순간 '지직' 방지)

    CATapDescription *d = [[CATapDescription alloc] initStereoMixdownOfProcesses:procs];
    d.name = [NSString stringWithFormat:@"Radio Control · %@", bid];
    d.UUID = NSUUID.UUID;
    d.privateTap = YES;
    d.muteBehavior = CATapMutedWhenTapped;
    AudioObjectID tapID = 0;
    OSStatus err = AudioHardwareCreateProcessTap(d, &tapID);
    if (err || !tapID) { RCLog(@"탭 만들기 실패 %@ (%d)", bid, (int)err); return nil; }
    t.tapID = tapID;
    NSData *fmt = prop_data(tapID, kAudioTapPropertyFormat, kAudioObjectPropertyScopeGlobal);
    Float64 tapRate = 0;
    if (fmt.length >= sizeof(AudioStreamBasicDescription)) {
        const AudioStreamBasicDescription *f = fmt.bytes;
        t.tapCh = f->mChannelsPerFrame; t->tapChannels = f->mChannelsPerFrame; tapRate = f->mSampleRate;
    }

    NSDictionary *agg = @{
        @kAudioAggregateDeviceNameKey: @"Radio Control",
        @kAudioAggregateDeviceUIDKey: [@"RadioControl-" stringByAppendingString:NSUUID.UUID.UUIDString],
        @kAudioAggregateDeviceMainSubDeviceKey: outUID,
        @kAudioAggregateDeviceIsPrivateKey: @YES,
        @kAudioAggregateDeviceIsStackedKey: @NO,
        @kAudioAggregateDeviceTapAutoStartKey: @YES,
        @kAudioAggregateDeviceSubDeviceListKey: @[ @{ @kAudioSubDeviceUIDKey: outUID } ],
        @kAudioAggregateDeviceTapListKey: @[ @{ @kAudioSubTapUIDKey: d.UUID.UUIDString, @kAudioSubTapDriftCompensationKey: @YES } ],
    };
    AudioObjectID aggID = 0;
    err = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)agg, &aggID);
    if (err || !aggID) { RCLog(@"묶음 장치 만들기 실패 %@ (%d)", bid, (int)err); destroy_tap(t, @"실패"); return nil; }
    t.aggID = aggID;
    __unsafe_unretained RCTap *ut = t;   // t 는 gTaps 가 들고 있고, 지우기 전에 IOProc 를 먼저 멈춤
    AudioDeviceIOProcID proc = NULL;
    // 큐를 넘기면 소리 처리가 일반 스레드로 한 번 건너가서 늦어질 때 '지직'이 날 수 있음 → NULL: 오디오 실시간 스레드에서 바로
    err = AudioDeviceCreateIOProcIDWithBlock(&proc, aggID, NULL,
        ^(const AudioTimeStamp *now, const AudioBufferList *in, const AudioTimeStamp *inTime, AudioBufferList *outBufs, const AudioTimeStamp *outTime) {
            render(ut, in, outBufs);
        });
    if (err || !proc) { RCLog(@"소리 처리 등록 실패 %@ (%d)", bid, (int)err); destroy_tap(t, @"실패"); return nil; }
    t.proc = proc;
    err = AudioDeviceStart(aggID, proc);
    if (err) { RCLog(@"소리 처리 시작 실패 %@ (%d)", bid, (int)err); destroy_tap(t, @"실패"); return nil; }
    Float64 outRate = 0; { AudioObjectPropertyAddress a = addr(kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal); UInt32 sz = sizeof outRate; AudioObjectGetPropertyData(out, &a, 0, NULL, &sz, &outRate); }
    UInt32 bufFrames = prop_u32(aggID, kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal, 0);
    RCLog(@"탭 만듦: %@ 프로세스 %lu개, 볼륨 %.0f%%, 출력 %@ (탭 %u채널 %.0fHz, 출력 %.0fHz, 버퍼 %u)", bid, (unsigned long)procs.count, vol * 100,
          prop_str(out, kAudioObjectPropertyName), (unsigned)t.tapCh, tapRate, outRate, (unsigned)bufFrames);
    return t;
}

// 지금 상태에 맞게 탭을 만들고/바꾸고/지움
static void report_glitches(void);
static void reconcile(NSString *why) {
    if (!gTaps) return;
    BOOL allowed = rc_permission() == RCPermissionGranted;
    NSDictionary *procs = app_procs(nil);
    AudioObjectID out = rc_default_output();
    NSMutableSet *keep = [NSMutableSet new];
    for (NSString *bid in procs) {
        float v = rc_app_volume(bid);
        // 한 번 만든 탭은 100% 로 올려도 남겨 둠 (다시 내릴 때 바로 반응하게). 앱이 꺼지거나 출력 장치가 바뀌면 지움
        RCTap *had = gTaps[bid];
        if (!allowed || (v > 0.995f && !had)) continue;
        NSMutableArray *ids = [NSMutableArray new];
        for (NSValue *pv in procs[bid]) { Proc p; [pv getValue:&p]; [ids addObject:@(p.obj)]; }
        [ids sortUsingSelector:@selector(compare:)];
        RCTap *t = gTaps[bid];
        if (t && (![t.procs isEqualToArray:ids] || t.outDev != out)) {
            destroy_tap(t, why); [gTaps removeObjectForKey:bid]; t = nil;
            if (v > 0.995f) continue;                         // 100% 면 새로 안 만듦
        }
        if (!t) { t = make_tap(bid, ids, v); if (t) gTaps[bid] = t; }
        if (t) [keep addObject:bid];
    }
    for (NSString *bid in gTaps.allKeys) if (![keep containsObject:bid]) { destroy_tap(gTaps[bid], why); [gTaps removeObjectForKey:bid]; }
}

void rc_set_app_volume(NSString *bid, float v) {
    v = MIN(MAX(v, 0), 1);
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    if (v > 0.995f) [d removeObjectForKey:volKey(bid)]; else [d setFloat:v forKey:volKey(bid)];
    atomic_store(&gain_for(bid, v)->v, v);                // 소리에는 바로 반영 (탭이 있으면)
    // 탭이 필요해지거나(100% → 아래) 필요 없어질 때(→ 100%)만 뒤에서 맞춤. 끄는 동안 여러 번 와도 한 번만
    static BOOL queued;
    if (queued) return;
    queued = YES;
    dispatch_async(gCtl, ^{ dispatch_async(dispatch_get_main_queue(), ^{ queued = NO; }); reconcile(@"볼륨 바꿈"); });
}
void rc_reset_all(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    for (NSString *k in d.dictionaryRepresentation.allKeys) if ([k hasPrefix:@"vol."]) [d removeObjectForKey:k];
    @synchronized (gGains) { for (RCGain *g in gGains.allValues) atomic_store(&g->v, 1.0f); }
    dispatch_async(gCtl, ^{ reconcile(@"모두 100%"); });
}

// ───────────── 출력 장치·볼륨 ─────────────
AudioObjectID rc_default_output(void) {
    return prop_u32(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, 0);
}
NSArray<RCDevice *> *rc_output_devices(void) {
    NSMutableArray *list = [NSMutableArray new];
    NSData *d = prop_data(kAudioObjectSystemObject, kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal);
    const AudioObjectID *ids = d.bytes;
    for (NSUInteger i = 0; i < d.length / sizeof(AudioObjectID); i++) {
        NSData *streams = prop_data(ids[i], kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput);
        if (!streams.length) continue;
        NSString *uid = device_uid(ids[i]);
        if (!uid || [uid hasPrefix:@"BGMDevice"] || [uid hasPrefix:@"RadioControl-"]) continue;   // Background Music 가상 장치, 우리 묶음 장치는 숨김
        if (prop_u32(ids[i], kAudioDevicePropertyIsHidden, kAudioObjectPropertyScopeGlobal, 0)) continue;
        RCDevice *dev = [RCDevice new];
        dev.devID = ids[i]; dev.uid = uid; dev.name = prop_str(ids[i], kAudioObjectPropertyName) ?: uid;
        if ([dev.name hasPrefix:@"Microsoft Teams Audio"]) continue;   // Teams 가 깔아 둔 가상 장치는 숨김
        [list addObject:dev];
    }
    return list;
}
void rc_set_default_output(AudioObjectID dev) {
    AudioObjectPropertyAddress a = addr(kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal);
    OSStatus err = AudioObjectSetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, sizeof dev, &dev);
    RCLog(@"출력 장치 → %@ (%d)", prop_str(dev, kAudioObjectPropertyName), (int)err);
}
BOOL rc_output_volume(float *v) {
    AudioObjectID dev = rc_default_output();
    AudioObjectPropertyAddress a = addr(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput);
    Boolean settable = false;
    if (!dev || !AudioObjectHasProperty(dev, &a) || AudioObjectIsPropertySettable(dev, &a, &settable) != noErr || !settable) return NO;
    Float32 f = 0; UInt32 size = sizeof f;
    if (AudioObjectGetPropertyData(dev, &a, 0, NULL, &size, &f) != noErr) return NO;
    *v = f; return YES;
}
// osascript 를 뒤에서 돌림 (NSAppleScript 는 메인 스레드에서만 써야 해서, 메인을 안 막으려고 별도 프로세스로).
// 슬라이더를 끄는 동안 쌓이지 않게: 돌고 있는 동안 들어온 건 마지막 것만 다음에 돌림
static void run_script_latest(NSString *key, NSString *src) {
    static NSMutableDictionary *pending, *busy; static dispatch_queue_t q; static dispatch_once_t once;
    dispatch_once(&once, ^{ pending = [NSMutableDictionary new]; busy = [NSMutableDictionary new]; q = dispatch_queue_create("radiocontrol.script", DISPATCH_QUEUE_SERIAL); });
    @synchronized (pending) {
        pending[key] = src;
        if (busy[key]) return;
        busy[key] = @YES;
    }
    dispatch_async(q, ^{
        for (;;) {
            NSString *cur;
            @synchronized (pending) {
                cur = pending[key];
                if (!cur) { [busy removeObjectForKey:key]; return; }
                [pending removeObjectForKey:key];
            }
            NSTask *t = [NSTask new]; t.executableURL = [NSURL fileURLWithPath:@"/usr/bin/osascript"];
            t.arguments = @[ @"-e", cur ];
            t.standardOutput = NSFileHandle.fileHandleWithNullDevice; t.standardError = NSFileHandle.fileHandleWithNullDevice;
            if ([t launchAndReturnError:nil]) [t waitUntilExit];
        }
    });
}
// 출력 볼륨. 예전엔 슬라이더가 움직일 때마다 메인 스레드에서 장치 볼륨·음소거를 쓰고 osascript 까지 띄웠음 →
// 블루투스(에어팟)는 장치에 쓰는 데 시간이 걸려 UI 가 버벅이고, 줄줄이 늦게 도는 osascript 가 지난 값을 다시 써서 소리도 늦게 따라왔음.
// 지금: 장치 쓰기는 뒤 스레드에서 '마지막 값만'(밀린 값은 건너뜀), 음소거는 바뀔 때만, osascript 는 손 뗀 뒤 한 번(메뉴 막대 아이콘 맞추기용)
static float gOutPending = -1; static BOOL gOutBusy; static int gOutMuted = -1; static NSUInteger gOutSeq;
static void write_output(Float32 f) {
    AudioObjectID dev = rc_default_output();
    AudioObjectPropertyAddress a = addr(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput);
    AudioObjectSetPropertyData(dev, &a, 0, NULL, sizeof f, &f);
    int mute = f < 0.005f;
    if (mute != gOutMuted) {
        AudioObjectPropertyAddress m = addr(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput);
        UInt32 cur = prop_u32(dev, kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput, 0);
        if (AudioObjectHasProperty(dev, &m) && (int)cur != mute) { UInt32 mm = mute; AudioObjectSetPropertyData(dev, &m, 0, NULL, sizeof mm, &mm); }
        gOutMuted = mute;
    }
}
void rc_set_output_volume(float v) {
    static dispatch_queue_t q; static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("radiocontrol.vol", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0)); });
    Float32 f = MIN(MAX(v, 0), 1);
    @synchronized (q) {
        gOutPending = f;
        if (!gOutBusy) {
            gOutBusy = YES;
            dispatch_async(q, ^{
                for (;;) {
                    Float32 x;
                    @synchronized (q) { x = gOutPending; gOutPending = -1; if (x < 0) { gOutBusy = NO; return; } }
                    write_output(x);
                }
            });
        }
    }
    // 메뉴 막대 아이콘 맞추기: 마지막으로 움직이고 0.4초 동안 그대로면 한 번만
    NSUInteger seq = ++gOutSeq;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 400 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (seq != gOutSeq) return;
        float before = 0; rc_output_volume(&before);
        RCLog(@"출력 볼륨: 손 뗌 → 장치에 %.0f%% 씀, 지금 읽으면 %.1f%% → 메뉴 막대 맞추기(set volume %d)", f * 100, before * 100, (int)lroundf(f * 100));
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            float after = 0; rc_output_volume(&after);
            RCLog(@"출력 볼륨: 1.5초 뒤 %.1f%%%@", after * 100, fabsf(after - f) > 0.015f ? @"  ← 바뀜!" : @"");
        });
        run_script_latest(@"out", f < 0.005f ? @"set volume output muted true"
                                             : [NSString stringWithFormat:@"set volume output volume %d without output muted", (int)lroundf(f * 100)]);
    });
}
// 알림음 볼륨: 읽기는 설정 파일 값(빠름), 바꾸기는 AppleScript 뿐이라 뒤에서
float rc_alert_volume(void) {
    CFPreferencesAppSynchronize(kCFPreferencesAnyApplication);
    NSNumber *n = (__bridge_transfer NSNumber *)CFPreferencesCopyAppValue(CFSTR("com.apple.sound.beep.volume"), kCFPreferencesAnyApplication);
    return [n isKindOfClass:NSNumber.class] ? MIN(MAX(n.floatValue, 0), 1) : 1;
}
void rc_set_alert_volume(float v) {
    run_script_latest(@"alert", [NSString stringWithFormat:@"set volume alert volume %d", (int)lroundf(MIN(MAX(v, 0), 1) * 100)]);
}

// ───────────── 시작·끝 ─────────────
static void listen_sys(AudioObjectPropertySelector sel, NSString *why) {
    AudioObjectPropertyAddress a = addr(sel, kAudioObjectPropertyScopeGlobal);
    AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &a, dispatch_get_main_queue(), ^(UInt32 n, const AudioObjectPropertyAddress *as) {
        // 짧은 시간에 여러 번 올 수 있어서 0.2초 모아서 한 번
        static BOOL pending;
        if (pending) return;
        pending = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            pending = NO;
            dispatch_async(gCtl, ^{ reconcile(why); });
            if (gChanged) gChanged();
        });
    });
}
void rc_start(void (^changed)(void)) {
    gChanged = changed;
    gTaps = [NSMutableDictionary new]; gGains = [NSMutableDictionary new];
    gCtl = dispatch_queue_create("radiocontrol.ctl", DISPATCH_QUEUE_SERIAL);
    gIOQueue = dispatch_queue_create("radiocontrol.io", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    listen_sys(kAudioHardwarePropertyProcessObjectList, @"소리 프로세스 바뀜");
    listen_sys(kAudioHardwarePropertyDefaultOutputDevice, @"출력 장치 바뀜");
    listen_sys(kAudioHardwarePropertyDevices, @"장치 목록 바뀜");
    dispatch_async(gCtl, ^{ reconcile(@"시작"); });
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gCtl);
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), 5 * NSEC_PER_SEC, NSEC_PER_SEC);
    dispatch_source_set_event_handler(timer, ^{ report_glitches(); });
    dispatch_resume(timer);
    static dispatch_source_t keep; keep = timer;
}
// 5초마다: 소리 처리에서 문제(입력 모자람)가 있었으면 기록
static void report_glitches(void) {
    for (NSString *bid in gTaps) {
        RCTap *t = gTaps[bid];
        int s1 = atomic_exchange(&t->shortIn, 0), s2 = atomic_exchange(&t->noIn, 0);
        if (s1 || s2) RCLog(@"소리 끊김 의심: %@ 입력 짧음 %d번, 입력 없음 %d번 (최근 5초)", bid, s1, s2);
    }
}
void rc_stop(void) {
    if (!gCtl) return;
    dispatch_sync(gCtl, ^{   // 끝낼 땐 다 지울 때까지 기다림
        for (NSString *bid in gTaps.allKeys) destroy_tap(gTaps[bid], @"앱 종료");
        [gTaps removeAllObjects];
    });
}

void rc_refresh(void) { dispatch_async(gCtl, ^{ reconcile(@"새로 맞춤"); }); }

// 출력 볼륨이 밖에서 바뀌면(볼륨 키, 메뉴 막대 등) 바로 알려 줌. 기본 출력 장치가 바뀌면 새 장치에 다시 붙음
static void (^gVolCb)(void);
static AudioObjectID gVolDev;
static AudioObjectPropertyListenerBlock gVolBlock;
static void watch_dev(AudioObjectID dev) {
    AudioObjectPropertyAddress v = addr(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput);
    AudioObjectPropertyAddress m = addr(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput);
    if (gVolDev && gVolBlock) {
        AudioObjectRemovePropertyListenerBlock(gVolDev, &v, dispatch_get_main_queue(), gVolBlock);
        AudioObjectRemovePropertyListenerBlock(gVolDev, &m, dispatch_get_main_queue(), gVolBlock);
    }
    gVolDev = dev;
    if (!gVolBlock) gVolBlock = ^(UInt32 n, const AudioObjectPropertyAddress *as) { if (gVolCb) gVolCb(); };
    if (dev) {
        AudioObjectAddPropertyListenerBlock(dev, &v, dispatch_get_main_queue(), gVolBlock);
        AudioObjectAddPropertyListenerBlock(dev, &m, dispatch_get_main_queue(), gVolBlock);
    }
}
void rc_watch_output_volume(void (^cb)(void)) {
    gVolCb = cb;
    watch_dev(rc_default_output());
    AudioObjectPropertyAddress a = addr(kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal);
    AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &a, dispatch_get_main_queue(), ^(UInt32 n, const AudioObjectPropertyAddress *as) {
        watch_dev(rc_default_output());
        if (gVolCb) gVolCb();
    });
}
BOOL rc_output_muted(void) {
    return prop_u32(rc_default_output(), kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput, 0) != 0;
}
