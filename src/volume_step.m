#import "volume_step.h"
#import <CoreAudio/CoreAudio.h>
#import <AudioToolbox/AudioToolbox.h>

// ───────────── Core Audio ─────────────
static AudioObjectPropertyAddress addr(AudioObjectPropertySelector s, AudioObjectPropertyScope sc) {
    return (AudioObjectPropertyAddress){ s, sc, kAudioObjectPropertyElementMain };
}
static AudioDeviceID default_out(void) {
    AudioDeviceID d = 0; UInt32 sz = sizeof d;
    AudioObjectPropertyAddress a = addr(kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal);
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &sz, &d);
    return d;
}
static AudioObjectPropertyAddress kVol = { kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput, kAudioObjectPropertyElementMain };
static AudioObjectPropertyAddress kMute = { kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput, kAudioObjectPropertyElementMain };
static BOOL can_set(AudioDeviceID d, AudioObjectPropertyAddress *a) {
    if (!d || !AudioObjectHasProperty(d, a)) return NO;
    Boolean ok = false; return AudioObjectIsPropertySettable(d, a, &ok) == noErr && ok;
}
static float get_vol(AudioDeviceID d) { Float32 v = 0; UInt32 sz = sizeof v; AudioObjectGetPropertyData(d, &kVol, 0, NULL, &sz, &v); return v; }
static void set_vol(AudioDeviceID d, float v) { Float32 x = v; AudioObjectSetPropertyData(d, &kVol, 0, NULL, sizeof x, &x); }
static BOOL get_mute(AudioDeviceID d) {
    if (!AudioObjectHasProperty(d, &kMute)) return NO;
    UInt32 m = 0, sz = sizeof m; AudioObjectGetPropertyData(d, &kMute, 0, NULL, &sz, &m); return m != 0;
}
static void set_mute(AudioDeviceID d, BOOL on) { if (!can_set(d, &kMute)) return; UInt32 m = on; AudioObjectSetPropertyData(d, &kMute, 0, NULL, sizeof m, &m); }
static NSString *dev_name(AudioDeviceID d) {
    CFStringRef s = NULL; UInt32 sz = sizeof s;
    AudioObjectPropertyAddress a = addr(kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal);
    if (AudioObjectGetPropertyData(d, &a, 0, NULL, &sz, &s) != noErr || !s) return @"";
    return (__bridge_transfer NSString *)s;
}
static double now_s(void) { return CFAbsoluteTimeGetCurrent(); }


// ───────────── 볼륨 단위 ─────────────
// 볼륨이 바뀌는 이벤트를 듣고, macOS(키보드)나 에어팟이 한 칸(6.25%) 움직이면 그 방향으로 사용자가 고른 단위만큼으로 덮어씀.
//  키보드: macOS 16칸 자리로 바뀌고, 20ms 쯤 뒤 같은 값을 한두 번 더 씀
//  에어팟 쓸기: 에어팟이 기억하는 값에서 정확히 ±1/16
//  막대 끌기(제어 센터 등): 잇달아 바뀌고 16칸 자리에 안 떨어짐 → 그대로 둠
// macOS 와 에어팟은 각자 자기 값을 기억하고 거기서 한 칸씩 움직임 (Radio Control 이 덮어쓴 값은 안 봄)
// → 지금 값과 비교하면 크기가 점점 벌어지니, 각자 마지막으로 낸 값(macVal, podVal)과 비교해 방향을 정함
@interface RCVolumeStep ()
@property AudioDeviceID watched;
@property float lastSet; @property double lastSetAt;   // 우리가 마지막으로 넣은 볼륨 (내 것 거르기)
@property float known;                                 // 마지막으로 본 볼륨
@property double extAt;                                // 마지막으로 밖에서 바뀐 때
@property double stepAt;                               // 마지막으로 한 칸 처리한 때
@property float macVal, podVal, lastMac;               // 키보드(macOS)·에어팟이 마지막으로 낸 값, 방금 덮어쓴 값
@end

@implementation RCVolumeStep
+ (instancetype)shared { static RCVolumeStep *v; static dispatch_once_t o; dispatch_once(&o, ^{ v = [RCVolumeStep new]; v.step = 0.03; }); return v; }
- (void)L:(NSString *)s { if (self.log) self.log(s); }

- (float)snap:(float)v dir:(int)dir {
    double st = self.step > 0.004 ? self.step : 0.03;
    long i = lround(v / st) + dir;
    return (float)MAX(0, MIN(1, i * st));
}
- (void)noteSet:(float)v { self.lastSet = v; self.lastSetAt = now_s(); self.known = v; }
- (void)apply:(AudioDeviceID)d vol:(float)v {
    self.lastSet = v; self.lastSetAt = now_s(); self.known = v;
    set_vol(d, v);
}
- (void)decide:(float)v at:(double)t prevExt:(double)prevExt {
    AudioDeviceID d = default_out();
    BOOL m = get_mute(d);
    BOOL grid = fabsf(v * 16 - roundf(v * 16)) < 0.02f;
    BOOL chain = t - self.stepAt < 5;                                   // 최근에 한 칸 처리함 → 키보드·에어팟이 기억하는 값이 아직 유효
    BOOL lone = t - prevExt > 0.25 || t - self.stepAt < 0.6;          // 따로 온 것, 또는 연타 중 (막대 끌기는 잇달아 옴)
    float fromKnown = v - self.known;
    float fromPod = (chain && self.podVal > 0) ? v - self.podVal : 99;
    BOOL pods = !grid && (fabsf(fabsf(fromKnown) - 0.0625f) < 0.006f || fabsf(fabsf(fromPod) - 0.0625f) < 0.006f
                          || (lone && fabsf(fromKnown) > 0.035f && fabsf(fromKnown) < 0.1f));
    BOOL kb = grid && lone && fabsf(fromKnown) > 0.001f;
    int dir = 0;
    if (kb) dir = (chain && self.macVal > 0 && fabsf(v - self.macVal) > 0.004f) ? (v > self.macVal ? 1 : -1) : (fromKnown > 0 ? 1 : -1);
    else if (pods) dir = fabsf(fabsf(fromPod) - 0.0625f) < 0.006f ? (fromPod > 0 ? 1 : -1) : (fromKnown > 0 ? 1 : -1);
    if (!dir) { self.known = v; return; }
    float nv = [self snap:self.known dir:dir];
    if (pods && (v >= 0.999f || v <= 0.001f)) nv = v;        // 에어팟이 끝(0·100)에 닿으면 더 쓸어도 안 바뀌니 그 값을 따름
    if (kb) self.macVal = v; else self.podVal = v;
    self.lastMac = v; self.stepAt = t;
    if (self.debug) [self L:[NSString stringWithFormat:@"볼륨: %@ %@ — macOS %.3f 대신 %.3f", kb ? @"키보드" : @"에어팟", dir > 0 ? @"올림" : @"내림", v, nv]];
    [self apply:d vol:nv];
    if (nv > 0 && m) set_mute(d, NO);
}
static void vol_changed(RCVolumeStep *me) {
    AudioDeviceID d = default_out();
    if (d != me.watched) return;
    float v = get_vol(d);
    double t = now_s();
    if (fabsf(v - me.lastSet) < 0.002f && t - me.lastSetAt < 1.5) { me.known = v; return; }   // 우리가 넣은 값
    if (fabsf(v - me.known) < 0.0005f) return;
    // 방금 덮어쓴 macOS 값을 macOS 가 다시 씀 → 우리 값으로 다시.
    // 단, macOS 가 끝(0·100)에 닿은 채로 키를 꾹 누르고 있으면 반복될 때마다 같은 끝 값을 씀 → 그건 다시 쓰기가 아니라 한 칸씩
    // (다시 쓰기는 20ms 안쪽, 키 반복은 40ms 쯤)
    BOOL atEnd = me.lastMac >= 0.999f || me.lastMac <= 0.001f;
    if (t - me.stepAt < 0.4 && fabsf(v - me.lastMac) < 0.002f && !(atEnd && t - me.stepAt >= 0.03)) { set_vol(d, me.lastSet); me.lastSetAt = t; return; }
    double prevExt = me.extAt; me.extAt = t;
    [me decide:v at:t prevExt:prevExt];
}
static OSStatus vol_listener(AudioObjectID obj, UInt32 n, const AudioObjectPropertyAddress *a, void *ctx) {
    RCVolumeStep *me = (__bridge RCVolumeStep *)ctx;
    static dispatch_queue_t q; static dispatch_once_t o;
    dispatch_once(&o, ^{ q = dispatch_queue_create("radiocontrol.volumestep", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0)); });
    dispatch_async(q, ^{ vol_changed(me); });   // 메인 스레드와 따로 바로 처리 (늦으면 macOS 값이 잠깐 들림)
    return noErr;
}
static OSStatus dev_listener(AudioObjectID obj, UInt32 n, const AudioObjectPropertyAddress *a, void *ctx) {
    RCVolumeStep *me = (__bridge RCVolumeStep *)ctx;
    dispatch_async(dispatch_get_main_queue(), ^{ [me watch]; });
    return noErr;
}
- (void)watch {
    AudioDeviceID d = self.enabled ? default_out() : 0;
    if (d == self.watched) return;
    if (self.watched) AudioObjectRemovePropertyListener(self.watched, &kVol, vol_listener, (__bridge void *)self);
    self.watched = d;
    if (d && can_set(d, &kVol)) {
        self.known = get_vol(d);
        AudioObjectAddPropertyListener(d, &kVol, vol_listener, (__bridge void *)self);
        [self L:[NSString stringWithFormat:@"볼륨: %@ — %.1f%% 단위 (지금 %.0f%%)", dev_name(d), self.step * 100, self.known * 100]];
    }
}
- (void)setEnabled:(BOOL)on {
    if (on == _enabled) return;
    _enabled = on;
    AudioObjectPropertyAddress da = addr(kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal);
    if (on) AudioObjectAddPropertyListener(kAudioObjectSystemObject, &da, dev_listener, (__bridge void *)self);
    else AudioObjectRemovePropertyListener(kAudioObjectSystemObject, &da, dev_listener, (__bridge void *)self);
    [self watch];
}
@end
