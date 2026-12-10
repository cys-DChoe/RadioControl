# Radio Control
앱마다, 그리고 시스템 사운드 볼륨을 따로 조절하는 macOS 메뉴 막대 앱입니다. (Background Music 대체)

- 출력 볼륨 / 시스템 사운드(알림음) / 앱별 볼륨 슬라이더
- 출력 장치 바꾸기, 앱 볼륨 모두 100%로, 로그인 시 자동 실행
- 볼륨 키·장치 변경·소리 내는 앱이 바뀌면 열려 있는 메뉴도 바로 바뀜
- 자동 업데이트 (패치 내용을 보여 주고 허락받은 뒤 설치, 메뉴에서 끌 수 있음)
- 드라이버 설치 없음 (macOS 14.4 이상의 프로세스 탭 사용)

## 설치
애플 공증을 받지 않은 앱이라 처음 한 번은 macOS 가 막습니다.

### 방법 1. 터미널 (개발자용)
```bash
curl -L -o /tmp/RadioControl.dmg https://github.com/cys-DChoe/RadioControl/releases/latest/download/RadioControl.dmg
hdiutil attach -quiet -nobrowse -mountpoint /tmp/rc-dmg /tmp/RadioControl.dmg
rm -rf "/Applications/Radio Control.app" && ditto "/tmp/rc-dmg/Radio Control.app" "/Applications/Radio Control.app"
hdiutil detach -quiet /tmp/rc-dmg
xattr -dr com.apple.quarantine "/Applications/Radio Control.app" 2>/dev/null
open "/Applications/Radio Control.app"
```
- `xattr` 줄은 "인터넷에서 받은 파일" 표시를 지워서 macOS 확인 창을 건너뜁니다. 코드를 직접 확인하고 믿을 때만 쓰세요.
- 0.1.1 부터는 앱 안에서 업데이트됩니다.

### 방법 2. 직접 받아서 설치
1. [Releases](../../releases/latest) 에서 **RadioControl.dmg** 를 받아 더블클릭합니다.
2. `Radio Control` 을 옆의 **Applications** 폴더로 끌어다 놓습니다.
3. 응용 프로그램 폴더에서 더블클릭 → "열지 않음" 창에서 **완료**.
4. 시스템 설정 → **개인정보 보호 및 보안** → 맨 아래 **그래도 열기** → 암호나 Touch ID.
5. 앱을 다시 열고 **열기**. 이후로는 안 묻습니다.

### 처음 실행 후
**시스템 오디오 녹음** 권한을 묻는 창이 뜨면 허용합니다. (시스템 설정 → 개인정보 보호 및 보안 → 화면 및 시스템 오디오 녹음)
앱 소리를 받아서 크기만 바꿔 다시 내보내고, 저장하거나 보내지 않습니다.
Background Music 을 쓰고 있었다면 끄고 쓰세요 (출력이 그쪽 가상 장치로 꼬일 수 있음).

## 원리
- 앱 볼륨을 100% 아래로 내리면 그 앱만 프로세스 탭으로 받아(그동안 원래 소리는 macOS 가 꺼 줌) 크기를 줄여 지금 출력 장치로 내보냅니다.
- 크롬·사파리처럼 도우미 프로세스가 소리를 내는 앱은 그 프로세스를 띄운 앱으로 묶습니다.
- 탭은 이 앱 전용이라, 이 앱이 꺼지거나 죽으면 macOS 가 지우고 앱 소리는 원래대로 나옵니다.
- 출력 볼륨은 장치에 바로 쓰고, 손을 뗀 뒤 볼륨 키와 같은 방법으로 한 번 더 써서 메뉴 막대 사운드 아이콘도 맞춥니다.

## 빌드
```bash
./build.sh          # → dist/RadioControl.dmg
./install-local.sh  # 빌드해서 /Applications 에 설치하고 다시 켬
./release.sh        # GitHub 릴리스 v<VERSION> (notes/<VERSION>.md)
git config core.hooksPath githooks
```
기록: `~/Library/Logs/Radio Control.log`
