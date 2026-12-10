// 업데이트 — GitHub 최신 릴리스를 확인해서 새 버전이 있으면 창으로 보여 주고, 허락받은 뒤에만 받아서 설치
#pragma once
#import <Foundation/Foundation.h>

// main 맨 앞에서 부름 (엔진·단축키보다 먼저).
// --after-update <pid> <작업 폴더> 로 켜졌으면 예전 앱이 꺼지길 기다렸다가(최대 8초) 작업 폴더를 지움
void updater_after_update(void);
// 앱 시작 때 한 번 부름. auto_on() 이 YES 면 10초 뒤 + 하루마다 확인해서, 새 버전이 있으면 창을 띄움 (받거나 설치하지는 않음)
void updater_start(BOOL (*auto_on)(void));
// 메뉴 "업데이트 확인…": 새 버전이 있으면 같은 창, 최신이면 "최신 버전입니다" 알림
void updater_check_now(void);
// 지금 버전 (Info.plist 의 CFBundleShortVersionString)
NSString *updater_version(void);
