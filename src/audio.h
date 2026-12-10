// Radio Control 소리 엔진: 앱 목록, 앱별 볼륨(프로세스 탭), 출력 장치·볼륨, 시스템 사운드 볼륨
#import <Cocoa/Cocoa.h>
#import <CoreAudio/CoreAudio.h>

void RCLog(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);

@interface RCApp : NSObject
@property (copy) NSString *bundleID, *name;
@property (strong) NSImage *icon;
@property BOOL playing;                 // 지금 소리를 내는 중
@end

@interface RCDevice : NSObject
@property AudioObjectID devID;
@property (copy) NSString *name, *uid;
@end

// 권한 (시스템 설정 → 개인정보 보호 및 보안 → 화면 및 시스템 오디오 녹음 → 시스템 오디오 녹음만)
typedef NS_ENUM(NSInteger, RCPermission) { RCPermissionGranted = 0, RCPermissionDenied = 1, RCPermissionUnknown = 2 };
RCPermission rc_permission(void);
void rc_request_permission(void (^done)(BOOL granted));

void rc_start(void (^changed)(void));   // 앱 목록·출력 장치가 바뀌면 changed (메인 스레드)
void rc_stop(void);                     // 탭을 다 지움 (앱 소리는 원래대로)
void rc_refresh(void);                  // 권한을 받은 뒤 등: 탭을 지금 상태에 맞게 다시 맞춤
NSArray<RCApp *> *rc_apps(void);
float rc_app_volume(NSString *bundleID);              // 0~1
void rc_set_app_volume(NSString *bundleID, float v);
void rc_reset_all(void);

NSArray<RCDevice *> *rc_output_devices(void);
AudioObjectID rc_default_output(void);
void rc_set_default_output(AudioObjectID dev);
BOOL rc_output_volume(float *v);        // NO = 이 장치는 볼륨 조절 안 됨
void rc_set_output_volume(float v);
BOOL rc_output_muted(void);
void rc_watch_output_volume(void (^cb)(void));   // 밖에서 볼륨·음소거·출력 장치가 바뀌면 cb (메인 스레드)
float rc_alert_volume(void);            // 시스템 사운드(알림음) 0~1
void rc_set_alert_volume(float v);
