# DroidSync

USB로 연결한 안드로이드 폰의 파일을 Mac에서 보고 주고받는 macOS 앱입니다.
사진과 동영상 썸네일이 스페이스바(Quick Look)를 누르지 않아도 목록에 바로 보입니다.

## 기능

- **썸네일 자동 표시**: 그리드·리스트 보기 모두에서 사진/동영상 썸네일을 자동으로 불러옵니다.
  - 사진은 원본을 읽어 축소하고, 동영상은 폰의 MediaStore 썸네일을 씁니다.
  - 한 번 만든 썸네일은 `~/Library/Caches/DroidSync`에 저장해 다시 받지 않습니다.
- **다운로드**: 선택 후 다운로드 버튼, 또는 Finder로 끌어다 놓기 (여러 개 동시 가능, macOS 26 이상)
- **업로드**: 업로드 버튼, 또는 Finder에서 창으로 끌어다 놓기 (폴더 포함)
- **새 폴더 / 삭제**, 스페이스바 또는 더블클릭으로 Quick Look 미리보기
- **한글 파일명 지원**: Mac의 자모 분리(NFD) 이름을 폰에서는 정상 한글(NFC)로 맞춥니다.
- AndroidFileSync가 실행 중이어도 그 앱의 adb 서버를 같이 써서 폰을 찾습니다.

## 요구 사항

- macOS 14 이상 (여러 개 끌어다 놓기는 macOS 26 이상)
- 폰에서 **USB 디버깅** 켜기
- `adb`: Homebrew(`brew install android-platform-tools`), Android SDK, 또는 AndroidFileSync에 들어 있는 것을 자동으로 찾습니다.

## 빌드

```bash
./build.sh
```

`DroidSync.app`이 만들어집니다. 개발 중 자체 테스트는 다음으로 돌립니다.

```bash
swift build && .build/debug/DroidSync --selftest
```

## 버전과 릴리즈

[release-please](https://github.com/googleapis/release-please)로 자동 관리합니다.

1. 커밋 메시지를 `feat: …`(새 기능), `fix: …`(버그 수정) 형식으로 씁니다.
2. main에 푸시하면 다음 버전과 `CHANGELOG.md`가 담긴 **릴리즈 PR**이 자동으로 열립니다.
3. 그 PR을 병합하면 태그(`v1.2.0` 등)와 GitHub 릴리즈가 만들어지고 `version.txt`가 올라갑니다.

| 커밋 | 버전 변화 |
|---|---|
| `fix: …` | 1.0.0 → 1.0.1 |
| `feat: …` | 1.0.0 → 1.1.0 |
| `feat!: …` 또는 본문에 `BREAKING CHANGE:` | 1.0.0 → 2.0.0 |
