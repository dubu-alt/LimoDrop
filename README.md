<p align="center"><img src="docs/brand/banner.png" alt="LimoDrop" width="820"></p>

# LimoDrop

**한국어** | [English](README.en.md)

> 폰과 Mac 사이로 파일을 태워 나르는 리무진(Limo), 끌어다 놓기(Drop) 한 번이면 됩니다.

<p align="center"><img src="docs/media/demo.gif" alt="LimoDrop 실행 영상: 썸네일 자동 표시와 Finder로 끌어다 놓기" width="820"></p>
<p align="center"><sub>실행 영상 (<a href="docs/media/demo.mp4">MP4로 보기</a>) · 썸네일이 바로 뜨고, 여러 장을 골라 Finder로 끌어다 놓아 받습니다.</sub></p>

USB로 연결한 안드로이드 폰의 파일을 Mac에서 보고 주고받는 macOS 앱입니다.
사진과 동영상 썸네일이 스페이스바(Quick Look)를 누르지 않아도 목록에 바로 보입니다.

## 실행 화면

| 그리드 보기 | 리스트 보기 |
|---|---|
| ![그리드 보기](docs/media/grid-ko.png) | ![리스트 보기](docs/media/list-ko.png) |

## 기능

- **썸네일 자동 표시**: 그리드·리스트 보기 모두에서 사진/동영상 썸네일을 자동으로 불러옵니다.
  - 사진은 원본을 읽어 축소하고, 동영상은 폰의 MediaStore 썸네일을 씁니다.
  - 한 번 만든 썸네일은 `~/Library/Caches/LimoDrop`에 저장해 다시 받지 않습니다.
- **다운로드**: 선택 후 다운로드 버튼, 또는 Finder로 끌어다 놓기 (여러 개 동시 가능, macOS 26 이상)
- **업로드**: 업로드 버튼, 또는 Finder에서 창으로 끌어다 놓기 (폴더 포함)
- **새 폴더 / 삭제**, 스페이스바 또는 더블클릭으로 Quick Look 미리보기
- **한글 파일명 지원**: Mac의 자모 분리(NFD) 이름을 폰에서는 정상 한글(NFC)로 맞춥니다.
- AndroidFileSync가 실행 중이어도 그 앱의 adb 서버를 같이 써서 폰을 찾습니다.
- **한국어 기본, 영어 지원**: 아래 [언어](#언어)를 참고하세요.

## 설치

1. [Releases](../../releases)에서 `LimoDrop-<버전>.dmg`를 받아 열고, `LimoDrop`을 `Applications`로 끌어다 놓습니다.
2. Apple 개발자 서명(공증)이 없는 앱이라 처음 열 때 macOS가 막습니다.
   **시스템 설정 → 개인정보 보호 및 보안**에서 "그래도 열기"를 누르거나, 터미널에서 다음을 한 번 실행하세요.

   ```bash
   xattr -dr com.apple.quarantine /Applications/LimoDrop.app
   ```

## 요구 사항

- macOS 14 이상, **Apple 실리콘과 인텔 Mac 모두 지원** (유니버설 앱)
  - 여러 개 끌어다 놓기는 macOS 26 이상, 그 아래에서는 하나씩 끌어다 놓기
- 폰에서 **USB 디버깅** 켜기
- `adb` (앱에 들어 있지 않음): Homebrew(`brew install android-platform-tools`), Android SDK,
  또는 AndroidFileSync에 들어 있는 것을 자동으로 찾습니다.

## 언어

- 기본 언어는 **한국어**입니다. Mac의 언어가 영어이면 영어로, 그 밖의 언어이면 한국어로 나옵니다.
- 이 앱만 다른 언어로 쓰려면 **시스템 설정 → 일반 → 언어 및 지역 → 앱별 설정**에서 LimoDrop을 추가하고 언어를 고르세요.
- 화면 문구는 `Localization/ko.lproj/Localizable.strings`(한국어)에 있습니다. 키는 코드에 쓰인 영어 문구입니다.

## 업데이트 소식

- [v1.1.0 업데이트 노트](docs/updates/v1.1.0.md): 새 앱 아이콘, 실행 화면과 데모 영상
- 전체 변경 기록은 [CHANGELOG.md](CHANGELOG.md)에 있습니다.

## 빌드

```bash
./build.sh
```

유니버설 `LimoDrop.app`과 `LimoDrop-<버전>.dmg`가 만들어집니다. 개발 중 자체 테스트는 다음으로 돌립니다.

```bash
swift build && .build/debug/LimoDrop --selftest
```

## 버전과 릴리즈

[release-please](https://github.com/googleapis/release-please)로 자동 관리합니다.

1. 커밋 메시지를 `feat: …`(새 기능), `fix: …`(버그 수정) 형식으로 씁니다.
2. main에 푸시하면 다음 버전과 `CHANGELOG.md`가 담긴 **릴리즈 PR**이 자동으로 열립니다.
3. 그 PR을 병합하면 태그(`v1.2.0` 등)와 GitHub 릴리즈가 만들어지고 `version.txt`가 올라갑니다.
4. 이어서 macOS 빌드 서버가 유니버설 DMG를 만들어 그 릴리즈에 첨부합니다.

| 커밋 | 버전 변화 |
|---|---|
| `fix: …` | 1.0.0 → 1.0.1 |
| `feat: …` | 1.0.0 → 1.1.0 |
| `feat!: …` 또는 본문에 `BREAKING CHANGE:` | 1.0.0 → 2.0.0 |
