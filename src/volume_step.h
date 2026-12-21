// 볼륨 단위 바꾸기
// 키보드 볼륨 키·에어팟 쓸기로 macOS 가 한 칸(6.25%) 바꾸면, 그 방향으로 사용자가 고른 단위(예: 3%)만큼으로 덮어씀.
// macOS 27 은 볼륨 키를 앱이 막을 수 없어서, 볼륨이 바뀌는 이벤트를 듣고 바로 고쳐 씀. macOS 볼륨 표시는 그대로 뜸.
#import <Cocoa/Cocoa.h>

@interface RCVolumeStep : NSObject
+ (instancetype)shared;
@property (nonatomic) BOOL enabled;     // 켜면 볼륨 바뀜 이벤트를 듣기 시작
@property double step;                  // 한 번에 바뀌는 양 (0.03 = 3%)
@property BOOL debug;                   // 한 칸마다 기록
@property (copy) void (^log)(NSString *);
- (void)noteSet:(float)v;               // Radio Control 이 직접 볼륨을 바꿈 (막대) → 한 칸으로 오해하지 않게
@end
