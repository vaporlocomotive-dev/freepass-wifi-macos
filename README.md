<p align="center"><img src="https://github.com/freepass-wifi/brand/raw/main/banner/freepass-wifi-banner.png" alt="freepass-wifi"></p>

[freepass-wifi](https://github.com/freepass-wifi/freepass-wifi)의 macOS 판입니다. 설치 방법과 동의 내용은 그곳에 있습니다.

## 동작

`KT_starbucks`와 `KT_starbucks_Secure`에 연결하면 macOS의 인증 페이지가 뜨지 않습니다. 그동안 버튼과 같은 요청을 보내 인터넷을 연결합니다.

처리에 실패하면 기본 브라우저로 인증 페이지를 엽니다.

다른 와이파이에서는 아무 요청도 보내지 않습니다.

`freepass-wifi on`을 실행하면 백그라운드에서 실행되고 macOS 로그인 시 자동으로 시작됩니다(`LaunchAgent`). `freepass-wifi off`는 실행을 멈추고 자동 시작을 끕니다. 실행이 막히면 `시스템 설정 → 일반 → 로그인 항목 및 확장 프로그램`(백그라운드 허용)을 확인해 주세요.

로그는 `$(brew --prefix)/var/log/freepass-wifi.log`에 남습니다.

## 업데이트

```
brew upgrade freepass-wifi
freepass-wifi on
```

`brew upgrade freepass-wifi` 뒤에는 다음 로그인 때 새 버전이 적용되며, 바로 적용하려면 `freepass-wifi on`을 실행합니다.

## 삭제

```
freepass-wifi off
brew uninstall freepass-wifi
```
