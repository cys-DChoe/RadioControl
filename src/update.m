// 업데이트 (허락받고 설치)
// 1) 시작 10초 뒤와 하루마다(자동 확인이 켜져 있을 때), 또는 메뉴 "업데이트 확인…" 때 GitHub API 로 최신 릴리스를 읽음
// 2) 지금보다 새것이면 창을 띄워 패치 내용을 보여 줌 — 스스로 받거나 설치하지 않음
//    "나중에" 를 누르면 같은 버전은 다음에 켤 때(또는 메뉴에서 직접 확인할 때)까지 다시 묻지 않음
// 3) "설치" 를 누르면 같은 창에서 받는 진행 상황을 보여 주고, dmg 를 열어 앱을 꺼냄
// 4) 꺼낸 앱이 지금 앱과 같은 서명 조건(같은 번들 ID + 같은 인증서)을 만족하는지 확인 — 아니면 버림
// 5) 켜져 있는 앱 안에서 바꿔 끼움: 지금 앱을 작업 폴더로 옮기고 새 앱을 제자리에 둠 (실패하면 되돌림)
// 6) 새 앱을 --after-update <pid> <작업 폴더> 로 켜고 지금 앱은 꺼짐. 새 앱이 예전 앱이 꺼지길 기다렸다가 작업 폴더를 지움
// 같은 인증서라서 손쉬운 사용·오디오 권한은 그대로 유지됨. 임시 서명(ad-hoc) 빌드는 4)에서 걸러짐.
// 앱마다 다른 값(저장소, dmg 이름)은 update_config.h 에 있음. Mission Slider 의 update.m 을 가져와 공통으로 만든 것
#import <Cocoa/Cocoa.h>
#import <Security/Security.h>
#include <stdarg.h>
#include <signal.h>
#include <errno.h>
#include <unistd.h>
#include "update.h"
#include "update_config.h"   // UPD_REPO, UPD_DMG

static NSString *const kAPI = @"https://api.github.com/repos/" UPD_REPO "/releases/latest";
static NSString *const kReleases = @"https://github.com/" UPD_REPO "/releases/latest";
static NSString *const kMarker = @".app-update";                 // 작업 폴더 표시 (이 파일이 있는 폴더만 지움)
static const NSTimeInterval kFirstDelay = 10, kInterval = 24 * 3600;
static BOOL (*gAutoOn)(void);
static BOOL gBusy;                                            // 확인이 겹치지 않게 (메인 스레드에서만 바꿈)
static BOOL gPendingInteractive;                              // 자동 확인 도중에 메뉴 "업데이트 확인…" 을 누름 → 그 결과를 직접 확인한 것처럼 보여 줌
static NSString *gSkipped;                                    // "나중에" 누른 버전 (다음에 켤 때까지 자동으로는 안 물어봄)

static void ulog(NSString *fmt, ...) {
    static NSDateFormatter *df;
    static dispatch_once_t once; dispatch_once(&once, ^{ df = [NSDateFormatter new]; df.dateFormat = @"MM-dd HH:mm:ss.SSS"; });
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    @synchronized (df) { fprintf(stderr, "%s 업데이트: %s\n", [df stringFromDate:NSDate.date].UTF8String, s.UTF8String); }
}

NSString *updater_version(void) {
    return NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"0";
}

static NSComparisonResult cmp_ver(NSString *a, NSString *b) {
    NSArray *x = [a componentsSeparatedByString:@"."], *y = [b componentsSeparatedByString:@"."];
    for (NSUInteger i = 0; i < MAX(x.count, y.count); i++) {
        int p = i < x.count ? [x[i] intValue] : 0, q = i < y.count ? [y[i] intValue] : 0;
        if (p != q) return p < q ? NSOrderedAscending : NSOrderedDescending;
    }
    return NSOrderedSame;
}

static NSString *asset_name(void) { return @UPD_DMG; }
static NSString *app_path(void) { return NSBundle.mainBundle.bundlePath; }
static NSString *app_name(void) { return NSBundle.mainBundle.infoDictionary[@"CFBundleName"] ?: @"App"; }
static NSString *user_agent(void) { return [[app_name() stringByReplacingOccurrencesOfString:@" " withString:@""] stringByAppendingString:@"-Updater"]; }

static int run(NSString *tool, NSArray<NSString *> *args) {
    NSTask *t = [NSTask new];
    t.executableURL = [NSURL fileURLWithPath:tool]; t.arguments = args;
    t.standardOutput = NSFileHandle.fileHandleWithNullDevice;
    if (![t launchAndReturnError:nil]) return -1;
    [t waitUntilExit];
    return t.terminationStatus;
}

// 새 앱이 지금 앱과 같은 서명 조건(같은 번들 ID + 같은 인증서)을 만족하는지
static BOOL same_signer(NSString *path) {
    SecCodeRef me = NULL; SecRequirementRef req = NULL; SecStaticCodeRef other = NULL; BOOL ok = NO;
    if (SecCodeCopySelf(kSecCSDefaultFlags, &me) == errSecSuccess &&
        SecCodeCopyDesignatedRequirement((SecStaticCodeRef)me, kSecCSDefaultFlags, &req) == errSecSuccess &&
        SecStaticCodeCreateWithPath((__bridge CFURLRef)[NSURL fileURLWithPath:path], kSecCSDefaultFlags, &other) == errSecSuccess)
        ok = SecStaticCodeCheckValidity(other, kSecCSCheckAllArchitectures | kSecCSStrictValidate, req) == errSecSuccess;
    if (me) CFRelease(me);
    if (req) CFRelease(req);
    if (other) CFRelease(other);
    return ok;
}

// 이 자리에서 바꿔 끼울 수 있는지. 안 되면 이유, 되면 nil
static NSString *cannot_install(void) {
    NSString *app = app_path(), *dir = app.stringByDeletingLastPathComponent;
    if ([app containsString:@"/AppTranslocation/"])
        return @"macOS 가 앱을 임시 위치(App Translocation)에서 실행 중이라 업데이트할 수 없음. 앱을 응용 프로그램 폴더로 옮긴 뒤 다시 켜 주세요.";
    if ([app hasPrefix:@"/Volumes/"])
        return @"dmg 안에서 실행 중이라 업데이트할 수 없음. 응용 프로그램 폴더로 옮긴 뒤 다시 켜 주세요.";
    if (![NSFileManager.defaultManager isWritableFileAtPath:dir])
        return [NSString stringWithFormat:@"%@ 에 쓸 권한이 없어서 업데이트할 수 없음.", dir];
    return nil;
}

// 작업 폴더: 앱과 같은 디스크의 임시 폴더 (옮기기가 이름 바꾸기로 끝나게). 표시 파일을 넣어 둠
static NSString *make_work_dir(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *u = [fm URLForDirectory:NSItemReplacementDirectory inDomain:NSUserDomainMask
                 appropriateForURL:[NSURL fileURLWithPath:app_path()] create:YES error:nil];
    NSString *work = u.path;
    if (!work) {
        work = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"%@-update-%d", user_agent(), getpid()]];
        [fm removeItemAtPath:work error:nil];
        if (![fm createDirectoryAtPath:work withIntermediateDirectories:YES attributes:nil error:nil]) return nil;
    }
    if (![NSData.data writeToFile:[work stringByAppendingPathComponent:kMarker] atomically:NO]) return nil;
    return work;
}
static void remove_work_dir(NSString *work) {
    if (work.length > 1 && [NSFileManager.defaultManager fileExistsAtPath:[work stringByAppendingPathComponent:kMarker]])
        [NSFileManager.defaultManager removeItemAtPath:work error:nil];
}

static void on_main(dispatch_block_t b) { dispatch_async(dispatch_get_main_queue(), b); }

// ───────────── 패치 내용 (markdown → 글자) ─────────────
// 제목(#)은 굵게, 목록(- * +)은 • 로 바꾼 뒤 글자 안쪽 꾸밈(굵게·기울임·코드·링크)만 해석
static NSAttributedString *render_notes(NSString *md) {
    NSFont *base = [NSFont systemFontOfSize:12];
    NSDictionary *plain = @{ NSFontAttributeName: base, NSForegroundColorAttributeName: NSColor.labelColor };
    md = [md stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
    md = [md stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!md.length) return [[NSAttributedString alloc] initWithString:@"(패치 내용 없음)" attributes:plain];
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *line in [md componentsSeparatedByString:@"\n"]) {
        NSString *t = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        NSUInteger at = t.length ? [line rangeOfString:t].location : 0;
        NSString *indent = [line substringToIndex:at == NSNotFound ? 0 : at];
        if ([t hasPrefix:@"#"]) {
            NSString *h = [[t stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"#"]]
                           stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            [out addObject:h.length ? [NSString stringWithFormat:@"**%@**", h] : @""];
        } else if ([t hasPrefix:@"- "] || [t hasPrefix:@"* "] || [t hasPrefix:@"+ "]) {
            [out addObject:[NSString stringWithFormat:@"%@• %@", indent, [t substringFromIndex:2]]];
        } else [out addObject:line];
    }
    NSString *pre = [out componentsJoinedByString:@"\n"];
    NSAttributedStringMarkdownParsingOptions *o = [NSAttributedStringMarkdownParsingOptions new];
    o.interpretedSyntax = NSAttributedStringMarkdownInterpretedSyntaxInlineOnlyPreservingWhitespace;
    o.failurePolicy = NSAttributedStringMarkdownParsingFailureReturnPartiallyParsedIfPossible;
    NSAttributedString *a = [[NSAttributedString alloc] initWithMarkdownString:pre options:o baseURL:nil error:nil];
    NSMutableAttributedString *m = a ? [a mutableCopy] : [[NSMutableAttributedString alloc] initWithString:md];
    NSRange all = NSMakeRange(0, m.length);
    [m addAttributes:plain range:all];
    [m enumerateAttribute:NSInlinePresentationIntentAttributeName inRange:all options:0 usingBlock:^(id v, NSRange r, BOOL *stop) {
        if (![v isKindOfClass:NSNumber.class]) return;
        NSUInteger i = [v unsignedIntegerValue];
        NSFont *f = base;
        if (i & NSInlinePresentationIntentCode) f = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
        if (i & NSInlinePresentationIntentStronglyEmphasized) f = [NSFontManager.sharedFontManager convertFont:f toHaveTrait:NSBoldFontMask];
        if (i & NSInlinePresentationIntentEmphasized) f = [NSFontManager.sharedFontManager convertFont:f toHaveTrait:NSItalicFontMask];
        [m addAttribute:NSFontAttributeName value:f range:r];
        if (i & NSInlinePresentationIntentStrikethrough) [m addAttribute:NSStrikethroughStyleAttributeName value:@(NSUnderlineStyleSingle) range:r];
    }];
    return m;
}

// ───────────── 업데이트 창 ─────────────
typedef NS_ENUM(int, UState) { UOffer, UDownload, UInstall, UError };

@interface UpdateWindow : NSObject <NSWindowDelegate, NSURLSessionDownloadDelegate>
@property (strong) NSWindow *win;
@property (strong) NSTextField *headline, *sub, *status;
@property (strong) NSScrollView *scroll;
@property (strong) NSTextView *notes;
@property (strong) NSProgressIndicator *bar;
@property (strong) NSButton *bMain, *bSecond, *bWeb;
@property (nonatomic) UState state;
@property (copy) NSString *version, *pageURL;
@property (strong) NSURL *dmgURL;
@property (strong) NSURLSession *session;
@property (strong) NSURLSessionDownloadTask *task;
@property (copy) NSString *work;                              // 작업 폴더
@property BOOL cancelled, gotFile;
@end

static UpdateWindow *gWin;                                    // 떠 있는 창 (없으면 nil)
static const CGFloat gStackOffset = UPD_STACK_OFFSET;          // 다른 앱 업데이트 창과 겹치지 않게 (앱마다 다르게)

@implementation UpdateWindow
- (NSTextField *)label:(NSRect)r size:(CGFloat)size bold:(BOOL)bold {
    NSTextField *l = [NSTextField wrappingLabelWithString:@""];
    l.frame = r; l.font = bold ? [NSFont boldSystemFontOfSize:size] : [NSFont systemFontOfSize:size];
    l.selectable = NO;
    [self.win.contentView addSubview:l];
    return l;
}
- (NSButton *)button:(NSRect)r action:(SEL)a {
    NSButton *b = [NSButton buttonWithTitle:@"" target:self action:a];
    b.frame = r; [self.win.contentView addSubview:b];
    return b;
}
- (instancetype)init {
    if (!(self = [super init])) return nil;
    const CGFloat W = 460, H = 360;
    self.win = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, W, H)
                                           styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                             backing:NSBackingStoreBuffered defer:NO];
    self.win.title = [NSString stringWithFormat:@"%@ 업데이트", app_name()];
    self.win.releasedWhenClosed = NO;
    // 메뉴 막대 앱이라 앞으로 못 나오고 다른 창 뒤에 묻히거나(포커스를 안 뺏으니까) 다른 데스크탑에 남는 일이 있었음 →
    // 늘 위에 뜨고, 지금 보고 있는 데스크탑으로 따라오게
    self.win.level = NSFloatingWindowLevel;
    self.win.collectionBehavior = NSWindowCollectionBehaviorMoveToActiveSpace | NSWindowCollectionBehaviorFullScreenAuxiliary;
    self.win.hidesOnDeactivate = NO;
    self.win.delegate = self;
    self.headline = [self label:NSMakeRect(20, H - 44, 420, 22) size:15 bold:YES];
    self.sub = [self label:NSMakeRect(20, H - 66, 420, 18) size:12 bold:NO];
    self.sub.textColor = NSColor.secondaryLabelColor;
    // 패치 내용: 고칠 수 없는 스크롤 글상자 (420x220)
    self.scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(20, 66, 420, 220)];
    self.scroll.hasVerticalScroller = YES; self.scroll.borderType = NSBezelBorder;
    NSSize cs = self.scroll.contentSize;
    self.notes = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, cs.width, cs.height)];
    self.notes.minSize = NSMakeSize(0, cs.height); self.notes.maxSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
    self.notes.textContainer.containerSize = NSMakeSize(cs.width, CGFLOAT_MAX);
    self.notes.editable = NO; self.notes.selectable = YES; self.notes.richText = YES;
    self.notes.textContainerInset = NSMakeSize(6, 6);
    self.notes.verticallyResizable = YES; self.notes.horizontallyResizable = NO;
    self.notes.autoresizingMask = NSViewWidthSizable;
    self.notes.textContainer.widthTracksTextView = YES;
    self.scroll.documentView = self.notes;
    [self.win.contentView addSubview:self.scroll];
    // 진행 막대 + 글자 (받는 중·설치 중)
    self.bar = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(20, 190, 420, 20)];
    self.bar.style = NSProgressIndicatorStyleBar; self.bar.minValue = 0;
    [self.win.contentView addSubview:self.bar];
    self.status = [self label:NSMakeRect(20, 80, 420, 100) size:12 bold:NO];
    self.bWeb = [self button:NSMakeRect(14, 14, 150, 32) action:@selector(web:)];
    self.bWeb.title = @"GitHub에서 보기";
    self.bSecond = [self button:NSMakeRect(W - 214, 14, 100, 32) action:@selector(second:)];
    self.bMain = [self button:NSMakeRect(W - 114, 14, 100, 32) action:@selector(primary:)];
    return self;
}
- (void)show {
    [NSApp activate];                                         // 메뉴 막대 앱이라 먼저 앞으로 가져옴
    if (!self.win.visible) { [self.win center]; [self.win setFrameOrigin:NSMakePoint(self.win.frame.origin.x + gStackOffset, self.win.frame.origin.y - gStackOffset)]; }
    [self.win makeKeyAndOrderFront:nil];
}
// 자동 확인으로 띄울 때: 보이게만 하고 포커스는 안 가져감 (다른 앱에서 치던 키가 이 창으로 오지 않게)
- (void)showQuietly {
    if (!self.win.visible) [self.win center];
    if (gStackOffset) [self.win setFrameOrigin:NSMakePoint(self.win.frame.origin.x + gStackOffset, self.win.frame.origin.y - gStackOffset)];
    [self.win orderFrontRegardless];
}
- (void)setState:(UState)s {
    _state = s;
    BOOL offer = s == UOffer, prog = s == UDownload || s == UInstall;
    self.scroll.hidden = !offer;
    self.bar.hidden = !prog;
    self.status.hidden = offer;
    self.bWeb.hidden = prog;
    self.bSecond.hidden = !offer;
    self.bMain.hidden = s == UInstall;
    // '설치' 에는 Enter 를 안 붙임 — 실수로 Enter 를 쳐서 설치되는 일이 없게. 취소는 Esc, 닫기는 Enter
    self.bMain.keyEquivalent = s == UDownload ? @"\e" : s == UError ? @"\r" : @"";
    self.bSecond.keyEquivalent = offer ? @"\e" : @"";
    switch (s) {
    case UOffer:
        self.headline.stringValue = [NSString stringWithFormat:@"새 버전 %@ (지금 %@)", self.version, updater_version()];
        self.sub.stringValue = @"설치하면 앱이 잠깐 꺼졌다가 새 버전으로 다시 켜집니다.";
        self.bMain.title = @"설치"; self.bSecond.title = @"나중에";
        break;
    case UDownload:
        self.headline.stringValue = [NSString stringWithFormat:@"새 버전 %@ 받는 중", self.version];
        self.sub.stringValue = @"";
        self.bar.indeterminate = YES; [self.bar startAnimation:nil];
        self.status.stringValue = @"다운로드 중…";
        self.bMain.title = @"취소";
        break;
    case UInstall:
        self.headline.stringValue = [NSString stringWithFormat:@"새 버전 %@ 설치 중", self.version];
        self.sub.stringValue = @"끝나면 앱이 다시 켜집니다.";
        self.bar.indeterminate = YES; [self.bar startAnimation:nil];
        self.status.stringValue = @"설치 중…";
        break;
    case UError:
        self.headline.stringValue = @"업데이트 못 함";
        self.sub.stringValue = [NSString stringWithFormat:@"지금 버전 %@ 은 그대로 켜져 있습니다.", updater_version()];
        [self.bar stopAnimation:nil];
        self.bMain.title = @"닫기";
        break;
    }
}
- (void)fail:(NSString *)why {
    ulog(@"%@", why);
    [self.session invalidateAndCancel]; self.session = nil; self.task = nil;
    if (self.work) { remove_work_dir(self.work); self.work = nil; }
    self.status.stringValue = why;
    self.state = UError;
    [self show];
}
- (void)web:(id)s {
    NSURL *u = [NSURL URLWithString:self.pageURL ?: kReleases];
    [NSWorkspace.sharedWorkspace openURL:u ?: [NSURL URLWithString:kReleases]];
}
- (void)second:(id)s { [self.win performClose:nil]; }                       // 나중에
- (void)primary:(id)s {
    if (self.state == UOffer) [self install];
    else [self.win performClose:nil];                                       // 취소 / 닫기
}
// 빨간 단추·나중에·취소·닫기 모두 여기로. 설치 중에는 닫지 않음
- (BOOL)windowShouldClose:(NSWindow *)w {
    if (self.state == UInstall) return NO;
    if (self.state == UOffer || self.state == UDownload) {
        gSkipped = self.version;                              // 다음에 켤 때까지 이 버전은 자동으로 안 물어봄
        ulog(@"%@ 나중에", self.version);
    }
    if (self.state == UDownload) {
        self.cancelled = YES;
        [self.task cancel]; [self.session invalidateAndCancel]; self.session = nil; self.task = nil;
        if (self.work) { remove_work_dir(self.work); self.work = nil; }
    }
    return YES;
}
- (void)windowWillClose:(NSNotification *)n { if (gWin == self) gWin = nil; }

// ── 받기 ──
- (void)install {
    NSString *why = cannot_install();
    if (why) { [self fail:why]; return; }
    self.work = make_work_dir();
    if (!self.work) { [self fail:@"작업 폴더를 만들지 못함"]; return; }
    self.state = UDownload;
    ulog(@"%@ 받는 중", self.dmgURL.absoluteString);
    NSMutableURLRequest *rq = [NSMutableURLRequest requestWithURL:self.dmgURL];
    [rq setValue:user_agent() forHTTPHeaderField:@"User-Agent"];
    self.session = [NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration
                                                 delegate:self delegateQueue:NSOperationQueue.mainQueue];
    self.task = [self.session downloadTaskWithRequest:rq];
    [self.task resume];
}
- (void)URLSession:(NSURLSession *)s downloadTask:(NSURLSessionDownloadTask *)t didWriteData:(int64_t)n
 totalBytesWritten:(int64_t)done totalBytesExpectedToWrite:(int64_t)total {
    if (s != self.session) return;
    NSString *(^mb)(int64_t) = ^(int64_t b) { return [NSByteCountFormatter stringFromByteCount:b countStyle:NSByteCountFormatterCountStyleFile]; };
    if (total > 0) {
        if (self.bar.indeterminate) { [self.bar stopAnimation:nil]; self.bar.indeterminate = NO; }
        self.bar.maxValue = (double)total; self.bar.doubleValue = (double)done;
        self.status.stringValue = [NSString stringWithFormat:@"다운로드 중… %@ / %@", mb(done), mb(total)];
    } else self.status.stringValue = [NSString stringWithFormat:@"다운로드 중… %@", mb(done)];
}
// 이 함수가 끝나면 loc 은 지워지므로 바로 작업 폴더로 옮김
- (void)URLSession:(NSURLSession *)s downloadTask:(NSURLSessionDownloadTask *)t didFinishDownloadingToURL:(NSURL *)loc {
    if (s != self.session || !self.work) return;
    NSInteger code = [t.response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)t.response).statusCode : 0;
    if (code != 200) return;
    self.gotFile = [NSFileManager.defaultManager moveItemAtPath:loc.path toPath:[self.work stringByAppendingPathComponent:@"update.dmg"] error:nil];
}
- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)t didCompleteWithError:(NSError *)e {
    if (s != self.session || self.cancelled) return;
    if (e || !self.gotFile) {
        NSInteger code = [t.response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)t.response).statusCode : 0;
        [self fail:[NSString stringWithFormat:@"dmg 를 받지 못함 (%ld %@)", (long)code, e.localizedDescription ?: @""]];
        return;
    }
    [self.session finishTasksAndInvalidate]; self.session = nil; self.task = nil;
    [self unpack];
}

// ── 꺼내기 → 확인 → 바꿔 끼우기 → 새 앱 켜기 ──
- (void)unpack {
    self.state = UInstall;
    NSString *work = self.work, *cur = updater_version();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *dmg = [work stringByAppendingPathComponent:@"update.dmg"], *mnt = [work stringByAppendingPathComponent:@"mnt"];
        NSString *appFile = [app_name() stringByAppendingString:@".app"];
        NSString *fresh = [[work stringByAppendingPathComponent:@"new"] stringByAppendingPathComponent:appFile];
        [fm createDirectoryAtPath:mnt withIntermediateDirectories:YES attributes:nil error:nil];
        [fm createDirectoryAtPath:fresh.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *why = nil;
        if (run(@"/usr/bin/hdiutil", @[@"attach", @"-nobrowse", @"-readonly", @"-noautoopen", @"-quiet", @"-mountpoint", mnt, dmg]) != 0) {
            why = @"받은 dmg 를 열지 못함";
        } else {
            int cp = run(@"/usr/bin/ditto", @[[mnt stringByAppendingPathComponent:appFile], fresh]);
            run(@"/usr/bin/hdiutil", @[@"detach", @"-quiet", @"-force", mnt]);
            NSString *ver = [NSDictionary dictionaryWithContentsOfFile:[fresh stringByAppendingPathComponent:@"Contents/Info.plist"]][@"CFBundleShortVersionString"];
            if (cp != 0) why = @"dmg 에서 앱을 꺼내지 못함";
            else if (!ver || cmp_ver(ver, cur) != NSOrderedDescending) why = [NSString stringWithFormat:@"받은 앱의 버전(%@)이 지금보다 새것이 아님", ver ?: @"?"];
            else if (!same_signer(fresh)) why = @"받은 앱의 서명이 지금 앱과 다름 (같은 인증서로 서명된 것만 설치함)";
        }
        [fm removeItemAtPath:dmg error:nil];
        on_main(^{
            if (gWin != self || self.work != work) return;
            if (why) [self fail:why]; else [self swap:fresh];
        });
    });
}
- (void)swap:(NSString *)fresh {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *app = app_path(), *work = self.work;
    NSString *why = cannot_install();                         // 받는 동안 바뀌었을 수 있어서 한 번 더
    if (why) { [self fail:why]; return; }
    NSString *old = [work stringByAppendingPathComponent:[@"old" stringByAppendingPathComponent:app.lastPathComponent]];
    [fm createDirectoryAtPath:old.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    NSError *e = nil;
    if (![fm moveItemAtPath:app toPath:old error:&e]) {
        [self fail:[NSString stringWithFormat:@"지금 앱을 옮기지 못함: %@", e.localizedDescription]]; return;
    }
    if (![fm moveItemAtPath:fresh toPath:app error:&e]) {
        NSString *msg = e.localizedDescription;
        [fm removeItemAtPath:app error:nil];                  // 반쯤 옮겨진 게 있으면 치움
        if ([fm moveItemAtPath:old toPath:app error:nil])
            [self fail:[NSString stringWithFormat:@"새 앱을 제자리에 두지 못해서 원래대로 되돌림: %@", msg]];
        else {
            ulog(@"되돌리기 실패 — 예전 앱은 %@ 에 있음", old);
            self.work = nil;                                  // 예전 앱이 들어 있으니 지우지 않음
            [self fail:[NSString stringWithFormat:@"새 앱을 제자리에 두지 못했고 되돌리지도 못함. 예전 앱은 %@ 에 있음 (%@)", old, msg]];
        }
        return;
    }
    ulog(@"%@ → %@ 바꿔 끼움, 새 앱을 켬", updater_version(), self.version);
    NSWorkspaceOpenConfiguration *c = [NSWorkspaceOpenConfiguration configuration];
    c.createsNewApplicationInstance = YES;
    c.activates = NO; c.addsToRecentItems = NO;
    c.arguments = @[@"--after-update", [NSString stringWithFormat:@"%d", getpid()], work];
    // 새 앱이 프로세스로 뜨면 바로 꺼짐. 완료 알림은 새 앱이 다 켜진 뒤에야 오는데, 새 앱은 예전 앱이 꺼지길 기다려서
    // 완료 알림만 기다리면 둘 다 8초 동안 같이 떠 있었음
    NSString *bid = NSBundle.mainBundle.bundleIdentifier;
    __block int polls = 0;
    [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *tm) {
        for (NSRunningApplication *ra in [NSRunningApplication runningApplicationsWithBundleIdentifier:bid])
            if (ra.processIdentifier != getpid()) {
                ulog(@"새 앱이 떴음 (pid %d) — 지금 앱은 꺼짐", ra.processIdentifier);
                [tm invalidate]; [NSApp terminate:nil]; exit(0);
            }
        if (++polls > 150) [tm invalidate];                   // 15초 넘게 안 뜨면 아래 완료 알림에 맡김
    }];
    [NSWorkspace.sharedWorkspace openApplicationAtURL:[NSURL fileURLWithPath:app] configuration:c
                                    completionHandler:^(NSRunningApplication *ra, NSError *err) {
        on_main(^{
            if (!err) {
                ulog(@"새 앱이 켜짐 (pid %d) — 지금 앱은 꺼짐", ra.processIdentifier);
                [NSApp terminate:nil];
                exit(0);                                      // terminate 가 막혔어도 겹쳐 돌지 않게
            }
            // 새 앱이 안 켜지면 예전 앱으로 되돌림
            NSString *bad = [work stringByAppendingPathComponent:@"failed.app"];
            BOOL back = [fm moveItemAtPath:app toPath:bad error:nil] && [fm moveItemAtPath:old toPath:app error:nil];
            if (!back) { ulog(@"되돌리기 실패 — 예전 앱은 %@ 에 있음", old); self.work = nil; }
            [self fail:[NSString stringWithFormat:@"새 앱을 켜지 못함 (%@). %@", err.localizedDescription,
                        back ? @"원래 앱으로 되돌림." : [NSString stringWithFormat:@"되돌리지도 못함. 예전 앱은 %@ 에 있음", old]]];
        });
    }];
}
@end

// 창을 만들거나(이미 있으면 그대로) 앞으로 가져옴
static UpdateWindow *window_for(NSString *ver, NSString *page) {
    if (!gWin) gWin = [UpdateWindow new];
    gWin.version = ver; gWin.pageURL = page;
    return gWin;
}

// ───────────── 확인 ─────────────
// 확인이 끝났을 때 (메인 스레드). 도중에 메뉴에서 직접 확인을 눌렀으면 직접 확인한 것으로 침
static BOOL finish_busy(BOOL interactive) {
    gBusy = NO;
    BOOL r = interactive || gPendingInteractive;
    gPendingInteractive = NO;
    return r;
}
static void check(BOOL interactive) {
    if (gWin && interactive && gWin.state == UError) [gWin.win close];   // 오류 창이 떠 있으면 닫고 다시 확인
    if (gWin) { if (interactive) [gWin show]; return; }       // 창이 이미 떠 있으면 그 창을 보여 줌
    if (gBusy) { if (interactive) gPendingInteractive = YES; return; }   // 확인 중이면 그 결과를 기다림
    gBusy = YES;
    NSMutableURLRequest *rq = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:kAPI]];
    [rq setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [rq setValue:user_agent() forHTTPHeaderField:@"User-Agent"];
    rq.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData; rq.timeoutInterval = 20;
    [[NSURLSession.sharedSession dataTaskWithRequest:rq completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        id j = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
        NSString *tag = [j isKindOfClass:NSDictionary.class] ? j[@"tag_name"] : nil;
        NSString *page = [j isKindOfClass:NSDictionary.class] && [j[@"html_url"] isKindOfClass:NSString.class] ? j[@"html_url"] : nil;
        NSURL *pu = page ? [NSURL URLWithString:page] : nil;
        if (!pu || ![pu.scheme isEqualToString:@"https"] || ![pu.host isEqualToString:@"github.com"]) page = nil;
        NSString *body = [j isKindOfClass:NSDictionary.class] && [j[@"body"] isKindOfClass:NSString.class] ? j[@"body"] : @"";
        void (^error_win)(NSString *, NSString *) = ^(NSString *ver, NSString *why) {
            on_main(^{
                if (!finish_busy(interactive)) { ulog(@"%@", why); return; }   // 자동 확인 실패는 로그에만
                UpdateWindow *w = window_for(ver, page); [w fail:why];
            });
        };
        if (![tag isKindOfClass:NSString.class]) { error_win(nil, [NSString stringWithFormat:@"최신 버전 정보를 받지 못함 %@", e.localizedDescription ?: @""]); return; }
        NSString *latest = [tag hasPrefix:@"v"] ? [tag substringFromIndex:1] : tag, *cur = updater_version();
        if (cmp_ver(latest, cur) != NSOrderedDescending) {
            ulog(@"최신 버전임 (%@)", cur);
            on_main(^{
                if (!finish_busy(interactive)) return;
                [NSApp activate];
                NSAlert *a = [NSAlert new];
                a.messageText = [NSString stringWithFormat:@"최신 버전입니다 (%@)", cur];
                [a runModal];
            });
            return;
        }
        NSString *want = asset_name(), *link = nil;
        id assets = j[@"assets"];
        if ([assets isKindOfClass:NSArray.class])
            for (id a in assets)
                if ([a isKindOfClass:NSDictionary.class] && [a[@"name"] isEqual:want] && [a[@"browser_download_url"] isKindOfClass:NSString.class]) link = a[@"browser_download_url"];
        NSURL *url = link ? [NSURL URLWithString:link] : nil;
        if (!url || ![url.scheme isEqualToString:@"https"] || ![url.host isEqualToString:@"github.com"]) {
            error_win(latest, [NSString stringWithFormat:@"%@ 릴리스에 %@ 가 없음", tag, want]); return;
        }
        ulog(@"새 버전 %@ 있음 (지금 %@)", latest, cur);
        on_main(^{
            BOOL inter = finish_busy(interactive);
            if (gWin) { if (inter) [gWin show]; return; }
            if (inter) gSkipped = nil;                          // 메뉴에서 직접 확인하면 "나중에" 를 풀고 다시 물어봄
            else if ([gSkipped isEqualToString:latest]) { ulog(@"%@ 는 나중에 하기로 해서 안 물어봄", latest); return; }
            UpdateWindow *w = window_for(latest, page);
            w.dmgURL = url;
            [w.notes.textStorage setAttributedString:render_notes(body)];
            [w.notes scrollRangeToVisible:NSMakeRange(0, 0)];
            w.state = UOffer;
            if (inter) [w show]; else [w showQuietly];
        });
    }] resume];
}

void updater_check_now(void) { check(YES); }

void updater_start(BOOL (*auto_on)(void)) {
    gAutoOn = auto_on;
    void (^tick)(void) = ^{ if (gAutoOn && gAutoOn()) check(NO); };
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kFirstDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), tick);
    [NSTimer scheduledTimerWithTimeInterval:kInterval repeats:YES block:^(NSTimer *t) { tick(); }];
}

void updater_after_update(void) {
    NSArray<NSString *> *args = NSProcessInfo.processInfo.arguments;
    NSUInteger i = [args indexOfObject:@"--after-update"];
    if (i == NSNotFound || i + 2 >= args.count) return;
    pid_t pid = (pid_t)args[i + 1].intValue;
    NSString *work = args[i + 2];
    ulog(@"%@ 로 업데이트됨 — 예전 앱(pid %d)이 꺼지길 기다림", updater_version(), pid);
    if (pid > 1 && pid != getpid()) {
        int n = 0;
        while ((kill(pid, 0) == 0 || errno == EPERM) && n++ < 80) usleep(100 * 1000);   // 최대 8초
        if (n > 80) ulog(@"예전 앱이 8초 안에 꺼지지 않음");
    }
    if (work.isAbsolutePath) remove_work_dir(work);
}
