# 기여 안내

freepass-wifi의 macOS 판에 관심을 가져 주셔서 감사합니다. 모든 운영체제 판이 함께 지키는 규칙은 [freepass-wifi의 기여 안내](https://github.com/freepass-wifi/freepass-wifi/blob/main/CONTRIBUTING.md)에 있습니다. 참여하시는 모든 분은 [행동 강령](https://github.com/freepass-wifi/.github/blob/main/CODE_OF_CONDUCT.md)을 지켜 주세요.

## 이슈와 pull request

- 버그 제보와 제안은 이슈로, 질문은 [Discussions](https://github.com/freepass-wifi/freepass-wifi/discussions/categories/q-a)에 남겨 주세요. 보안 문제는 [보안 정책](https://github.com/freepass-wifi/.github/blob/main/SECURITY.md)에 따라 비공개로 알려 주세요.
- 큰 변경은 pull request를 열기 전에 이슈에서 먼저 이야기해 주세요.
- 하나의 pull request에는 하나의 변경만 담아 주세요.
- 버전 번호와 [변경 기록](CHANGELOG.md)은 관리자가 고칩니다. 사용자가 느끼는 변화라면 pull request 설명에 변경 기록에 넣을 한 줄을 제안해 주세요.
- 로그나 스크린샷에 MAC 주소, IP 주소, 계정 정보 같은 개인정보가 들어 있지 않은지 확인해 주세요.

## 빌드와 확인

프로그램은 `Sources/freepass-wifi.swift` 파일 하나입니다. pull request를 열기 전에 아래 명령을 실행해 주세요.

```
swiftc -O -swift-version 5 -module-name FreepassWifi -o "$TMPDIR/freepass-wifi" Sources/freepass-wifi.swift
"$TMPDIR/freepass-wifi" --help
cat Sources/freepass-wifi.swift Tests/main.swift | swiftc -O -swift-version 5 -DTESTING -module-name FreepassWifiTests -o "$TMPDIR/freepass-wifi-tests" -
"$TMPDIR/freepass-wifi-tests"
```

오프라인 로직은 `Tests/main.swift`로 테스트합니다. 실제 인증 과정은 매장에서만 확인할 수 있습니다.
개발 중에는 `freepass-wifi on`이나 `off`를 실행하지 마세요. 설치된 서비스를 재시작하거나 중지합니다. `status`는 읽기 전용입니다.

## 지켜야 할 규칙

- 요청은 브라우저와 똑같이 보냅니다. 헤더 순서, 쿠키, 폼 인코딩, HTTP/1.1까지 맞춥니다. 인증 페이지가 이 중 무엇을 확인하는지 알 수 없기 때문입니다.
- DNS 조회와 TCP 연결은 모두 와이파이 인터페이스에 묶습니다(`DNSServiceGetAddrInfo` + `IP_BOUND_IF`). `CNMarkPortalOffline`은 호출하지 않습니다. 처리에 실패하면 브라우저로 인증 페이지를 엽니다.
- 데이터는 `first.wifi.olleh.com/starbucks/` 아래로만 POST합니다.
- 연결 단계가 `ThirdPartyApp`일 때만 동작합니다. 그것만으로 등록한 SSID에서만 동작하게 됩니다.
- 인증 페이지의 정해진 흐름에 필요한 것만 다룹니다. 범용 URL·HTTP 기능은 넣지 않습니다.
- 분류(enum case, 오류 종류, 결과)는 처리가 달라지는 곳에만 추가합니다.
- 출력은 상태, 결과, 오류를 알리는 영어 시스템 메시지만 씁니다. `on`, `off`, `status`는 바뀐 상태를 출력하고, 실패는 stderr에 `error: ...`로 출력합니다. 설명과 약관은 [freepass-wifi](https://github.com/freepass-wifi/freepass-wifi)의 README에 둡니다.
- 로그에 남기는 URL에서는 `ID`, `ip`, `mac`, `ap_mac` 값을 가립니다.
