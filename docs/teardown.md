# KT_starbucks 포털 해체분석

## 결론

"무료 인터넷 사용하기" 버튼은 `first.wifi.olleh.com/starbucks/auth_issue.php`로 가는 POST 한 번이다.
토큰, 캡차, 서명은 없지만 브라우저가 거쳐 온 흔적은 확인한다. 포털 스크립트가 심는 쿠키 없이 요청만 보내면 거부된다.

macOS에는 특정 와이파이의 포털 처리를 앱이 맡겠다고 등록하는 공식 API가 있다.
등록해 두면 포털 창이 아예 뜨지 않고, 그사이 에이전트가 브라우저와 같은 순서로 요청을 보내면 된다.

## 흐름

```
와이파이 접속
  └ macOS가 http://captive.apple.com/hotspot-detect.html 요청
      └ 게이트웨이가 302로 가로챔
          └ /webauth/index.html?ip=&mac=&url=&ssid=&ap_mac=&apmodel=   WISPr 블록 + JS 이동
              └ /webauth/redirection.php?(같은 쿼리)                    쿠키를 JS로 심고 숨은 폼 자동 제출
                  └ POST /starbucks/index_kr.html                       동의 화면
                      └ POST /starbucks/auth_issue.php                  실제 인증
                          └ http://www.istarbucks.co.kr/util/wireless.do   환영 페이지
```

호스트는 전부 `first.wifi.olleh.com`이고 전 구간이 HTTP다.

Secure SSID는 입구가 다르다. 게이트웨이가 `/webauth/secure.html?ID=...`로 보내고, 그 페이지는 `/webauth/redirection_secure.php`로 넘긴다. 이후는 같다.
`ID`는 기기마다 다른 값이고, 동의 화면이 이것을 `secure_id`로 채워 준다.

게이트웨이는 이미 인증된 기기도 재접속 직후 첫 요청은 가로챈다. 이때 `redirection.php`는 동의 화면 대신 환영 페이지로 바로 보낸다.

### redirection.php

쿼리의 `ssid`에 `starbucks`가 들어 있으면 `firstflag=starbucks`를 채우고 `/starbucks/index_*.html`로 숨은 폼을 제출한다.

폼 필드: `ip` `mac` `url` `firstflag` `branchflag` `ssid` `mmcap` `hotspot` `apmodel` `conn_check` `apurl` `rand` `result` `ap_mac`

같은 페이지가 `document.cookie`로 쿠키를 심는다: `mac` `mac_addr` `ip` `ssid` `apmodel` `apurl` `firstflag` 등.
HTTP 응답 헤더로 오는 쿠키는 `PHPSESSID`뿐이라, 스크립트를 실행하지 않는 클라이언트는 이 쿠키들을 직접 읽어 담아야 한다.

### auth_issue.php

```
POST http://first.wifi.olleh.com/starbucks/auth_issue.php
Content-Type: application/x-www-form-urlencoded; charset=UTF-8
X-Requested-With: XMLHttpRequest
Origin: http://first.wifi.olleh.com
Referer: http://first.wifi.olleh.com/starbucks/index_kr.html
Cookie: PHPSESSID=...; mac=...; ip=...; (redirection.php가 심은 것들)

firstflag=starbucks
branchflag=
lang=ko
devicecode=pc
ip=<기기 IP>
secure_id=           Secure SSID일 때만 채워짐. 게이트웨이가 준 ID 값
ssid=kt_starbucks
mac=<기기 MAC>
apmodel=<AP 모델>
apmac=<AP MAC>
```

응답은 JSON이고 `result_cd`로 판정한다.

| result_cd | 뜻 |
|---|---|
| `0000` | 성공. 환영 페이지로 이동 |
| `2001` | 와이파이 인증 장애 |
| `3001` | 비정상 요청 |

도구는 쿠키, 헤더, 프로토콜을 모두 브라우저와 같게 맞춘다.

`ip` `mac` `apmodel` `apmac`는 서버가 동의 화면의 JS 안에 미리 써 넣는다. 클라이언트는 그대로 읽으면 된다.

체크박스는 브라우저 안에서만 검사한다. 요청에는 동의 여부 필드가 없다.

## 포털 창을 띄우지 않기

`SystemConfiguration`의 `CNSetSupportedSSIDs`에 SSID 목록을 넘기면, 그 와이파이가 포털에 걸렸을 때 시스템이 창을 띄우지 않는다.
등록은 프로세스가 살아 있는 동안만 유지된다.

시스템은 앱의 완료 신호를 기다리지 않고 곧바로 인증된 것으로 치고 와이파이를 기본 경로로 올린다.

세 가지를 지켜야 한다.

- **`CNMarkPortalOffline`을 부르지 않는다.** 부르면 시스템이 그 와이파이의 자동 연결을 끈다. 사용자가 설정에서 직접 다시 켜야 풀린다.
- **연결을 와이파이 인터페이스에 묶는다.** 다른 인터페이스가 기본 경로여도 요청은 와이파이로 나가야 하므로 DNS 조회는 `DNSServiceGetAddrInfo`, TCP 연결은 `IP_BOUND_IF`로 묶는다.
- **실패하면 직접 포털을 보여 준다.** 창을 막아 둔 채 처리에 실패하면 사용자는 아무 안내도 못 받는다. 인터넷이 닫혀 있으면 기본 브라우저로 포털을 연다.

### 언제 움직일지

시스템은 인터페이스마다 포털 처리 단계를 동적 저장소에 공개한다.

```
State:/Network/Interface/en0/CaptiveNetwork  →  { Stage: ..., WaitingOnUI: ... }
```

등록한 SSID에 붙으면 `Stage`가 `Maintain → UIRequired → ThirdPartyApp`으로 바뀌고, `CNMarkPortalOnline`을 부르면 `Online`이 된다.

`ThirdPartyApp`은 "포털에 걸렸고, 등록한 와이파이이고, 시스템이 앱에 맡겼다"는 뜻이다. 도구는 이 키의 변경 알림만 구독하고 이 값일 때만 움직인다.
그래서 다른 와이파이에서는 아무 요청도 보내지 않고, SSID를 따로 읽을 필요도 없다.

## 정해진 순서로만 요청하기

도구는 페이지의 스크립트를 해석해 따라가지 않고 정해진 순서로만 요청한다. 첫 페이지에서는 KT 포털의 분기 페이지 주소(`/webauth/redirection*.php`)만 골라 읽고, 응답이 예상한 모양(스타벅스 동의 화면으로 가는 폼, 또는 환영 페이지 이동)이 아니면 멈추고 브라우저로 넘긴다. 값을 실어 보내는 요청은 `first.wifi.olleh.com/starbucks/` 아래로만 간다.
