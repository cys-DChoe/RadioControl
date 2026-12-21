// Radio Control — 앱마다, 그리고 시스템 사운드 볼륨을 따로 조절하는 메뉴 막대 앱
// 메뉴: 출력 볼륨 / 시스템 사운드 / 앱별 볼륨 / 출력 장치 / 설정
#import <Cocoa/Cocoa.h>
#import <ServiceManagement/ServiceManagement.h>
#import "audio.h"
#import "update.h"
#import "volume_step.h"

static const CGFloat kW = 300, kRowH = 26;
static BOOL autoUpdateOn(void) { return [NSUserDefaults.standardUserDefaults boolForKey:@"autoUpdate"]; }   // 기본 켜짐

// 메뉴 안 슬라이더: 손잡이 바깥 끝(트랙 양 끝 2px)을 눌러도 잡히게 (Mission Slider 에서 쓰던 것)
@interface RCSlider : NSSlider @end
@implementation RCSlider
- (void)mouseDown:(NSEvent *)e {
    NSPoint q = [self convertPoint:e.locationInWindow fromView:nil];
    NSRect in = NSInsetRect(self.bounds, 2, 2);
    if (NSPointInRect(q, in)) { [super mouseDown:e]; return; }
    NSPoint c = NSMakePoint(MIN(MAX(q.x, NSMinX(in)), NSMaxX(in)), MIN(MAX(q.y, NSMinY(in)), NSMaxY(in)));
    NSPoint w = [self convertPoint:c toView:nil];
    NSEvent *e2 = [NSEvent mouseEventWithType:e.type location:w modifierFlags:e.modifierFlags timestamp:e.timestamp
                                 windowNumber:e.windowNumber context:nil eventNumber:e.eventNumber clickCount:e.clickCount pressure:e.pressure];
    [super mouseDown:e2 ?: e];
}
@end

// 한 줄: [아이콘] 이름 ───●─── 퍼센트
@interface RCRow : NSView
@property (strong) RCSlider *slider;
@property (strong) NSTextField *pct;
@property (copy) void (^onChange)(float v);
@property float applied;                 // 마지막으로 반영한 값
@property (strong) NSTextField *title;
- (void)setExternal:(float)v enabled:(BOOL)on;
- (void)poll;
@end
@implementation RCRow
- (instancetype)initWithIcon:(NSImage *)icon title:(NSString *)title value:(float)v enabled:(BOOL)on {
    self = [super initWithFrame:NSMakeRect(0, 0, kW, kRowH)];
    CGFloat x = 14;
    if (icon) {
        NSImageView *iv = [NSImageView imageViewWithImage:icon];
        iv.frame = NSMakeRect(x, 5, 16, 16); iv.imageScaling = NSImageScaleProportionallyUpOrDown;
        [self addSubview:iv];
    }
    x += 22;
    NSTextField *t = [NSTextField labelWithString:title]; self.title = t;
    t.frame = NSMakeRect(x, 4, 104, 17); t.lineBreakMode = NSLineBreakByTruncatingTail;
    t.font = [NSFont menuFontOfSize:13];
    if (!on) t.textColor = NSColor.disabledControlTextColor;
    [self addSubview:t];
    self.slider = [RCSlider sliderWithValue:v * 100 minValue:0 maxValue:100 target:self action:@selector(moved:)];
    self.slider.frame = NSMakeRect(144, 3, 108, 20);
    self.slider.controlSize = NSControlSizeSmall;
    self.slider.continuous = YES; self.slider.enabled = on;
    [self addSubview:self.slider];
    self.pct = [NSTextField labelWithString:@""];
    self.pct.frame = NSMakeRect(254, 5, 36, 15); self.pct.alignment = NSTextAlignmentRight;
    self.pct.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    self.pct.textColor = NSColor.secondaryLabelColor;
    [self addSubview:self.pct];
    [self showPct:v on:on];
    self.applied = v;
    return self;
}
- (void)showPct:(float)v on:(BOOL)on { self.pct.stringValue = on ? [NSString stringWithFormat:@"%d%%", (int)lroundf(v * 100)] : @"—"; }
// 메뉴 안 슬라이더는 끄는 동안 action 이 늦게 오거나 글자가 안 다시 그려짐 → 메뉴가 열려 있는 동안 타이머로 값을 직접 봄
- (void)moved:(NSSlider *)s { [self poll]; }
// 밖에서 값이 바뀌었을 때 (끌고 있는 중이면 손대지 않음)
- (void)setExternal:(float)v enabled:(BOOL)on {
    if (NSEvent.pressedMouseButtons & 1) return;
    self.slider.enabled = on;
    self.slider.floatValue = v * 100; self.applied = v;
    [self showPct:v on:on];
    [self setNeedsDisplay:YES]; [self display];
}
- (void)poll {
    if (!self.slider.enabled) return;
    float v = self.slider.floatValue / 100;
    if (fabsf(v - self.applied) < 0.002f) return;
    self.applied = v;
    [self showPct:v on:YES];
    [self.pct display];                  // 슬라이더 추적 중엔 창이 알아서 안 그려서 바로 그림
    if (self.onChange) self.onChange(v);
}
// 줄 어디를 눌러도 슬라이더 근처면 슬라이더가 받음
- (NSView *)hitTest:(NSPoint)p {
    NSPoint q = [self convertPoint:p fromView:self.superview];
    if (self.slider.enabled && NSPointInRect(q, NSInsetRect(self.slider.frame, -8, -4))) return self.slider;
    return [super hitTest:p];
}
@end

@interface App : NSObject <NSApplicationDelegate, NSMenuDelegate>
@property (strong) NSStatusItem *item;
@property (strong) NSMenu *menu;
@property (strong) NSMutableArray<RCRow *> *rows;
@property (strong) NSTimer *pollTimer;
@property (strong) RCRow *outRow;
@property BOOL open;
@property (copy) NSString *lastSig;
@end

@implementation App
- (void)applicationDidFinishLaunching:(NSNotification *)n {
    [NSUserDefaults.standardUserDefaults registerDefaults:@{ @"autoUpdate": @YES, @"volumeStepOn": @NO, @"volumeStep": @0.03 }];
    // 볼륨 단위: 키보드 볼륨 키·에어팟 쓸기 한 번에 바뀌는 양을 macOS 기본(6.25%) 대신 고른 값으로
    RCVolumeStep.shared.log = ^(NSString *m) { RCLog(@"%@", m); };
    RCVolumeStep.shared.step = [NSUserDefaults.standardUserDefaults doubleForKey:@"volumeStep"];
    RCVolumeStep.shared.enabled = [NSUserDefaults.standardUserDefaults boolForKey:@"volumeStepOn"];
    self.item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    [self updateIcon];
    self.menu = [NSMenu new]; self.menu.delegate = self; self.menu.autoenablesItems = NO;
    self.item.menu = self.menu;
    RCLog(@"Radio Control %@ 시작 (권한 %ld)", [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"], (long)rc_permission());
    // 반응형: 볼륨·장치·앱 목록이 바뀌면 열려 있는 메뉴를 바로 고침 (열 때만 읽지 않음)
    __weak App *w = self;
    rc_start(^{ [w listChanged]; });
    rc_watch_output_volume(^{ [w volumeChanged]; });
    updater_start(autoUpdateOn);   // 새 버전이 있으면 패치 내용 창으로 물어봄 (허락받고 받아서 설치)
    if (rc_permission() == RCPermissionUnknown)
        rc_request_permission(^(BOOL ok) { RCLog(@"권한 %@", ok ? @"받음" : @"거절됨"); rc_refresh(); });
}
- (void)applicationWillTerminate:(NSNotification *)n { rc_stop(); }

- (NSMenuItem *)viewItem:(NSView *)v { NSMenuItem *it = [NSMenuItem new]; it.view = v; return it; }
- (NSMenuItem *)add:(NSString *)title action:(SEL)a {
    NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:title action:a keyEquivalent:@""];
    it.target = self; [self.menu addItem:it]; return it;
}
- (NSMenuItem *)header:(NSString *)title {
    NSMenuItem *it = [NSMenuItem sectionHeaderWithTitle:title];
    [self.menu addItem:it]; return it;
}
- (void)menuNeedsUpdate:(NSMenu *)menu {
    [menu removeAllItems];
    self.lastSig = [self signature];
    self.rows = [NSMutableArray new];
    RCPermission perm = rc_permission();

    // 출력 볼륨
    AudioObjectID out = rc_default_output();
    RCDevice *cur = nil; NSArray *devs = rc_output_devices();
    for (RCDevice *d in devs) if (d.devID == out) cur = d;
    float ov = 0; BOOL canVol = rc_output_volume(&ov);
    RCRow *orow = [[RCRow alloc] initWithIcon:[NSImage imageWithSystemSymbolName:@"speaker.wave.2.fill" accessibilityDescription:nil]
                                        title:cur.name ?: @"출력" value:canVol ? ov : 1 enabled:canVol];
    orow.onChange = ^(float v) { [RCVolumeStep.shared noteSet:v]; rc_set_output_volume(v); };   // 막대로 바꾼 건 한 칸으로 오해하지 않게
    if (!canVol) orow.toolTip = @"이 장치는 macOS 에서 볼륨 조절이 안 됨 (장치 쪽 버튼으로 조절)";
    [menu addItem:[self viewItem:orow]]; [self.rows addObject:orow]; self.outRow = orow;

    // 시스템 사운드 (알림음)
    RCRow *srow = [[RCRow alloc] initWithIcon:[NSImage imageWithSystemSymbolName:@"bell.fill" accessibilityDescription:nil]
                                        title:@"시스템 사운드" value:rc_alert_volume() enabled:YES];
    srow.onChange = ^(float v) { rc_set_alert_volume(v); };
    [menu addItem:[self viewItem:srow]]; [self.rows addObject:srow];
    [menu addItem:NSMenuItem.separatorItem];

    // 앱
    if (perm != RCPermissionGranted) {
        NSMenuItem *w = [self add:@"앱별 볼륨: 시스템 오디오 녹음 권한 필요 (눌러서 설정)" action:@selector(openPermission:)];
        (void)w;
    }
    NSArray<RCApp *> *apps = rc_apps();
    if (!apps.count) { NSMenuItem *e = [self add:@"소리 내는 앱 없음" action:nil]; e.enabled = NO; }
    for (RCApp *a in apps) {
        NSImage *icon = [a.icon copy]; icon.size = NSMakeSize(16, 16);
        BOOL on = perm == RCPermissionGranted;
        RCRow *r = [[RCRow alloc] initWithIcon:icon title:a.name value:rc_app_volume(a.bundleID) enabled:on];
        NSString *bid = a.bundleID;
        r.onChange = ^(float v) { rc_set_app_volume(bid, v); };
        if (a.playing) r.toolTip = @"지금 소리 내는 중";
        [menu addItem:[self viewItem:r]]; [self.rows addObject:r];
    }
    [menu addItem:NSMenuItem.separatorItem];

    // 출력 장치
    NSMenuItem *dItem = [[NSMenuItem alloc] initWithTitle:@"출력 장치" action:nil keyEquivalent:@""];
    NSMenu *dm = [NSMenu new];
    for (RCDevice *d in devs) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:d.name action:@selector(pickDevice:) keyEquivalent:@""];
        it.target = self; it.tag = d.devID; it.state = d.devID == out ? NSControlStateValueOn : NSControlStateValueOff;
        [dm addItem:it];
    }
    dItem.submenu = dm; [menu addItem:dItem];
    // 볼륨 단위 (키보드 볼륨 키·에어팟 쓸기 한 번에 바뀌는 양)
    NSMenuItem *vItem = [[NSMenuItem alloc] initWithTitle:@"볼륨 단위 (키보드·에어팟)" action:nil keyEquivalent:@""];
    NSMenu *vm = [NSMenu new];
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    BOOL stepOn = [ud boolForKey:@"volumeStepOn"];
    double stepPct = [ud doubleForKey:@"volumeStep"] * 100;
    BOOL custom = stepOn && (fabs(stepPct - lround(stepPct)) > 0.01 || lround(stepPct) < 1 || lround(stepPct) > 5);   // 1~5% 정수가 아니면 직접 넣은 값
    for (NSNumber *pct in @[ @0, @1, @2, @3, @4, @5 ]) {
        NSString *t = pct.integerValue ? [NSString stringWithFormat:@"%@%%", pct] : @"macOS 기본 (6.25%)";
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:t action:@selector(setVolumeStep:) keyEquivalent:@""];
        it.target = self; it.tag = pct.integerValue;
        BOOL on = pct.integerValue == 0 ? !stepOn : (stepOn && !custom && lround(stepPct) == pct.integerValue);
        it.state = on ? NSControlStateValueOn : NSControlStateValueOff;
        [vm addItem:it];
        if (!pct.integerValue) [vm addItem:NSMenuItem.separatorItem];
    }
    [vm addItem:NSMenuItem.separatorItem];
    NSMenuItem *ci = [[NSMenuItem alloc] initWithTitle:custom ? [NSString stringWithFormat:@"직접 입력… (지금 %@%%)", [self pctText:stepPct]] : @"직접 입력…"
                                                action:@selector(customVolumeStep:) keyEquivalent:@""];
    ci.target = self; ci.state = custom ? NSControlStateValueOn : NSControlStateValueOff;
    [vm addItem:ci];
    vItem.submenu = vm; [menu addItem:vItem];
    [self add:@"앱 볼륨 모두 100%로" action:@selector(resetAll:)];
    NSMenuItem *login = [self add:@"로그인 시 자동 실행" action:@selector(toggleLogin:)];
    login.state = SMAppService.mainAppService.status == SMAppServiceStatusEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    NSMenuItem *au = [self add:@"업데이트 자동 확인" action:@selector(toggleAutoUpdate:)];
    au.state = autoUpdateOn() ? NSControlStateValueOn : NSControlStateValueOff;
    [self add:[NSString stringWithFormat:@"업데이트 확인… (지금 %@)", updater_version()] action:@selector(checkUpdate:)];
    [self add:@"기록 열기" action:@selector(openLog:)];
    [menu addItem:NSMenuItem.separatorItem];
    [self add:@"종료" action:@selector(quit:)];
}
// 메뉴 막대 아이콘: 라디오 우상단에서 소리 물결 3개가 대각선 위로 퍼져 나감.
// 볼륨에 따라 끊김 없이 바뀜: 0~33% 동안 첫 물결이, 33~67% 동안 둘째, 67~100% 동안 셋째 물결이 흐린 상태에서 점점 진해짐.
// 물결 길이도 볼륨이 클수록 조금 길어짐. 음소거면 물결이 다 흐림
static NSImage *radio_icon(float v, BOOL muted) {
    if (muted) v = 0;
    NSImage *radio = [NSImage imageWithSystemSymbolName:@"radio" accessibilityDescription:nil];
    radio = [radio imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:15 weight:NSFontWeightRegular]];
    NSSize rs = radio.size;
    const CGFloat H = 22, reach = 9.4;   // 다른 메뉴 막대 아이콘만큼 크게 (예전엔 12pt 라 작았음)
    NSPoint c = NSMakePoint(rs.width - 3.6, MIN(rs.height - 5.5, H - reach - 1.4));   // 물결 중심: 라디오 우상단 모서리 안쪽 (위가 안 잘리게)
    const CGFloat W = c.x + reach + 1;
    NSImage *img = [NSImage imageWithSize:NSMakeSize(W, H) flipped:NO drawingHandler:^BOOL(NSRect r) {
        [radio drawInRect:NSMakeRect(0, 0, rs.width, rs.height) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1];
        for (int i = 0; i < 3; i++) {
            NSBezierPath *arc = [NSBezierPath bezierPath];
            CGFloat fill = MIN(MAX((v - i / 3.0) * 3.0, 0), 1);          // 이 물결이 얼마나 찼는지 0~1
            CGFloat half = 30 + 10 * fill;                                // 물결 길이: 흐릴 땐 60도, 다 차면 80도
            [arc appendBezierPathWithArcWithCenter:c radius:3.6 + i * 2.85 startAngle:45 - half endAngle:45 + half];
            arc.lineWidth = 1.6; arc.lineCapStyle = NSLineCapStyleRound;
            [[NSColor.blackColor colorWithAlphaComponent:0.22 + 0.78 * fill] setStroke];
            [arc stroke];
        }
        return YES;
    }];
    [img setTemplate:YES];
    img.accessibilityDescription = @"Radio Control";
    return img;
}
- (void)updateIcon {
    float v = 0; BOOL can = rc_output_volume(&v);
    BOOL muted = can && rc_output_muted();
    self.item.button.image = radio_icon(can ? v : 1, muted);
}
// 볼륨 이벤트는 짧은 시간에 여러 번 옴 (내가 슬라이더를 끌 때도 옴) → 끄는 중이면 무시, 아니면 30ms 에 한 번만 읽음
- (void)volumeChanged {
    [self updateIcon];
    if (!self.open || !self.outRow || (NSEvent.pressedMouseButtons & 1)) return;
    static BOOL queued;
    if (queued) return;
    queued = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ queued = NO; [self readVolume]; });
}
- (void)readVolume {
    if (!self.open || !self.outRow || (NSEvent.pressedMouseButtons & 1)) return;
    float v = 0; BOOL can = rc_output_volume(&v);
    if (can && rc_output_muted()) v = 0;
    if (fabsf(v - self.outRow.applied) > 0.015f) RCLog(@"출력 볼륨: 밖에서 바뀜 %.1f%% → %.1f%% (슬라이더 따라감)", self.outRow.applied * 100, v * 100);
    for (RCDevice *d in rc_output_devices()) if (d.devID == rc_default_output()) self.outRow.title.stringValue = d.name;
    [self.outRow setExternal:can ? v : 1 enabled:can];
}
// 앱이 소리를 내기 시작하거나 꺼지거나, 장치가 바뀌면 메뉴를 다시 만듦 (끄는 중이면 놓은 뒤에)
- (void)listChanged {
    if (!self.open) return;
    if (NSEvent.pressedMouseButtons & 1) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [self listChanged]; });
        return;
    }
    NSString *sig = [self signature];
    if ([sig isEqualToString:self.lastSig]) return;      // 내 탭(묶음 장치) 때문에 온 신호 등, 보이는 게 안 바뀌면 다시 안 만듦
    [self menuNeedsUpdate:self.menu];
}
- (NSString *)signature {
    NSMutableArray *parts = [NSMutableArray new];
    for (RCApp *a in rc_apps()) [parts addObject:[NSString stringWithFormat:@"%@%d", a.bundleID, a.playing]];
    for (RCDevice *d in rc_output_devices()) [parts addObject:d.uid];
    [parts addObject:@(rc_default_output())];
    return [parts componentsJoinedByString:@"|"];
}
- (void)menuWillOpen:(NSMenu *)menu {
    self.open = YES;
    [self.pollTimer invalidate];
    self.pollTimer = [NSTimer timerWithTimeInterval:1.0 / 60 repeats:YES block:^(NSTimer *t) {
        for (RCRow *r in self.rows) [r poll];
    }];
    [NSRunLoop.mainRunLoop addTimer:self.pollTimer forMode:NSRunLoopCommonModes];
    [NSRunLoop.mainRunLoop addTimer:self.pollTimer forMode:NSEventTrackingRunLoopMode];
}
- (void)menuDidClose:(NSMenu *)menu { self.open = NO; [self.pollTimer invalidate]; self.pollTimer = nil; }
- (void)pickDevice:(NSMenuItem *)it { rc_set_default_output((AudioObjectID)it.tag); }
- (NSString *)pctText:(double)p { return fabs(p - lround(p)) < 0.01 ? [NSString stringWithFormat:@"%ld", lround(p)] : [NSString stringWithFormat:@"%.1f", p]; }
- (void)applyVolumeStep {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    RCVolumeStep.shared.step = [d doubleForKey:@"volumeStep"];
    RCVolumeStep.shared.enabled = NO; RCVolumeStep.shared.enabled = [d boolForKey:@"volumeStepOn"];   // 다시 켜서 새 단위를 기록에 남김
}
- (void)setVolumeStep:(NSMenuItem *)it {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    if (it.tag > 0) [d setDouble:it.tag / 100.0 forKey:@"volumeStep"];
    [d setBool:it.tag > 0 forKey:@"volumeStepOn"];
    [self applyVolumeStep];
    RCLog(@"볼륨 단위: %@", it.title);
}
// 볼륨 단위 직접 입력 (0.5 ~ 20%, 소수 한 자리까지)
- (void)customVolumeStep:(NSMenuItem *)sender {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSAlert *a = [NSAlert new];
    a.messageText = @"볼륨 단위 직접 입력";
    a.informativeText = @"키보드 볼륨 키·에어팟 쓸기 한 번에 바뀌는 양 (%). 0.5 ~ 20 사이, 예: 2.5";
    NSTextField *f = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 120, 24)];
    f.stringValue = [self pctText:[d doubleForKey:@"volumeStep"] * 100];
    a.accessoryView = f;
    [a addButtonWithTitle:@"확인"]; [a addButtonWithTitle:@"취소"];
    [NSApp activateIgnoringOtherApps:YES];
    a.window.initialFirstResponder = f;
    if ([a runModal] != NSAlertFirstButtonReturn) return;
    double p = [[f.stringValue stringByReplacingOccurrencesOfString:@"%" withString:@""] doubleValue];
    if (p < 0.5 || p > 20) { NSAlert *e = [NSAlert new]; e.messageText = @"0.5 ~ 20 사이 숫자로 넣어 주세요"; [e runModal]; return; }
    p = round(p * 10) / 10;
    [d setDouble:p / 100.0 forKey:@"volumeStep"]; [d setBool:YES forKey:@"volumeStepOn"];
    [self applyVolumeStep];
    RCLog(@"볼륨 단위: 직접 %@%%", [self pctText:p]);
}
- (void)resetAll:(NSMenuItem *)it { rc_reset_all(); }
- (void)openPermission:(NSMenuItem *)it {
    if (rc_permission() == RCPermissionUnknown) { rc_request_permission(^(BOOL ok) { rc_refresh(); }); return; }
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture"]];
}
- (void)toggleLogin:(NSMenuItem *)it {
    SMAppService *svc = SMAppService.mainAppService; NSError *err = nil;
    if (svc.status == SMAppServiceStatusEnabled) [svc unregisterAndReturnError:&err]; else [svc registerAndReturnError:&err];
    if (err) RCLog(@"로그인 항목 바꾸기 실패: %@", err.localizedDescription);
    if (svc.status == SMAppServiceStatusRequiresApproval) [SMAppService openSystemSettingsLoginItems];
}
- (void)openLog:(NSMenuItem *)it {
    [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/Radio Control.log"]]];
}
- (void)toggleAutoUpdate:(NSMenuItem *)it { NSUserDefaults *d = NSUserDefaults.standardUserDefaults; [d setBool:![d boolForKey:@"autoUpdate"] forKey:@"autoUpdate"]; }
- (void)checkUpdate:(NSMenuItem *)it { updater_check_now(); }
- (void)quit:(NSMenuItem *)it { [NSApp terminate:nil]; }
@end

int main(void) {
    @autoreleasepool {
        NSString *log = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/Radio Control.log"];
        freopen(log.fileSystemRepresentation, "a", stderr); setvbuf(stderr, NULL, _IOLBF, 0);
        NSApplication *app = NSApplication.sharedApplication;
        // 업데이트로 켜졌으면 예전 앱이 꺼지길 기다리고 작업 폴더를 지움. NSApplication 을 만든 뒤에 불러야
        // 예전 앱이 '새 앱이 떴다'를 알아채고 바로 꺼짐 (먼저 부르면 서로 기다리느라 8초 걸렸음)
        updater_after_update();
        app.activationPolicy = NSApplicationActivationPolicyAccessory;
        static App *delegate; delegate = [App new]; app.delegate = delegate;
        // kill 등으로 끝날 때도 탭을 지움 (안 지워도 macOS 가 지우지만, 바로 소리가 돌아오게)
        static dispatch_source_t sigs[3]; int nums[3] = { SIGTERM, SIGINT, SIGHUP };
        for (int i = 0; i < 3; i++) {
            signal(nums[i], SIG_IGN);
            sigs[i] = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, (uintptr_t)nums[i], 0, dispatch_get_main_queue());
            dispatch_source_set_event_handler(sigs[i], ^{ rc_stop(); exit(0); });
            dispatch_resume(sigs[i]);
        }
        [app run];
    }
    return 0;
}
