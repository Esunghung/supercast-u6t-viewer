# SuperCast U6T Viewer (macOS)

**버전 0.1.0-alpha** — 초기 알파 릴리스입니다. 동작은 실제 장치로 확인했지만 테스트 범위가 좁으니 문제는 Issues로 알려주세요.

Skydigital **SuperCast U6T** (USB 3 HDMI 캡처보드, `04B4:00F6`)를 macOS에서 드라이버 설치 없이
바로 보는 네이티브 뷰어입니다. Swift + SwiftUI + libusb, Apple Silicon 전용.

*A native macOS (Apple Silicon) viewer for the Skydigital SuperCast U6T USB 3 HDMI capture card —
1080p60 YUY2 video + HDMI/line audio over libusb, no kernel driver needed.*

> 비공식 프로젝트입니다. Skydigital과 관계가 없으며, 제조사 드라이버·펌웨어는 포함하지 않습니다.
> 프로토콜은 상호운용 목적으로 분석한 것입니다.

OBS에서 쓰려면 별도 프로젝트인 **supercast-u6t-obs-plugin** 을 사용하세요.
(USB 장치는 한 번에 한 앱만 열 수 있습니다 — 뷰어와 OBS 소스를 동시에 캡처할 수 없음)

## 설치 (바이너리)

1. `dist/SuperCastViewer-<버전>-macos-arm64.zip` 압축 해제 → `SuperCastViewer.app`을 `/Applications`로 이동
2. 서명되지 않은(ad-hoc) 앱이므로 처음 한 번 격리 속성 제거:
   ```bash
   xattr -dr com.apple.quarantine /Applications/SuperCastViewer.app
   ```
3. U6T를 **USB 3** 포트에 연결 → 앱 실행 → Start

요구 사항: Apple Silicon Mac, macOS 14 이상. libusb는 앱 안에 포함되어 있어 Homebrew가 필요 없습니다.

## 소스에서 빌드

```bash
brew install libusb
scripts/build-app.sh       # → build/SuperCastViewer.app, dist/SuperCastViewer-<ver>-macos-arm64.zip
```

개발용 실행 (Xcode에서 `open Package.swift` 후 ⌘R 도 가능):
```bash
swift build -c release
.build/release/SuperCastViewer
```

## 동작 요약

1. McCmd `30` / `0B` / `DE 01`
2. SiI9135 HardwareInit + `SYS_CTRL1=0x05`
3. DE 1920×1080 확인 후 FPGA `0x13`/`0x14`
4. 영상 암: `0x10 = 0x84000000` → `0x80000000`
5. EP `0x81` YUY2 (URB 7680 = 2라인) → SwiftUI 프리뷰
6. 오디오: `0x1E = 0x80000780` (MC_START_AUDIO p1:p2 = 패킷 바이트 수, 48 kHz=1920 / 44.1 kHz=1764,
   Windows `AudioPipeThread` 역분석) → EP `0x83` 1920 B/10 ms, **S16LE 스테레오** → AVAudioSourceNode
   (지터 버퍼 50–200 ms). 시작 후 EP 0x83 데이터가 실제로 들어오는지 확인하고 안 들어오면 0x1E 재기동.
7. HDMI 오디오 (SiI9135): HardwareInit의 SetAudioFormat 값(68:27=FC, 29=16, 26=40)을 유지하고
   AudioMute(0)/SetActiveAudio(1)/ResetFIFO는 드라이버와 동일하게 수행. 단 **AEC(60:B5 bit0)는 끔** —
   켜두면 SiI가 곧바로 자동 mute(68:37=02)되고 I2S 출력이 멈춰 FPGA가 고정된 샘플 하나만 반복함.
   (이전의 68:27=00 설정은 I2S 데이터 라인을 꺼서 HDMI 오디오가 전부 0이었음.)

## 종료 처리

- ⌘Q / 창 닫기 / SIGINT·SIGTERM → `AppDelegate.applicationShouldTerminate`가 `.terminateLater`로
  답하고, 캡처 스레드가 오디오·비디오 스트림 정지 → URB 전부 취소(완료 대기) → IF0 해제·close 후 종료.
- 메인 스레드를 막지 않음 (이전 `stopAndWait` + `DispatchQueue.main.sync` 데드락이 행의 원인).
- 강제 종료(kill -9, Xcode Stop)는 정리 불가 — 다음 실행 시 initDevice 복구 경로가 처리.

## 진단

```bash
.build/release/SuperCastViewer --audio-probe [--input hdmi|line] [--pkt 0780] [--secs 4]
SC_SII_POKE="68:27=FC,60:B5=09" .build/release/SuperCastViewer --audio-probe   # SiI 레지스터 실험
.build/release/SuperCastViewer --smoke
open -n SuperCastViewer.app --args --autostart
```
로그: `/tmp/supercast-viewer-debug.log`, 오디오 덤프: `/tmp/supercast-audio-probe.raw`

## 안전

- McCmd wire allowlist: `0x30`, `0x0B`, `0xDE` only (`0x0A` 거부)
- 펌웨어/플래시 경로 없음

## 알려진 제한

- 입력 해상도가 바뀌면 Stop → Start 필요 (자동 전환 미구현)
- 장치를 강제 종료(kill -9) 상태로 두면 다음 Start 때 복구 경로를 거치며, 드물게 USB 재연결 필요

## 라이선스

MIT (`LICENSE`).

## 서드파티

- [libusb](https://libusb.info) — LGPL-2.1, 앱 번들에 동적 라이브러리로 포함 (`third_party/libusb/COPYING`)
