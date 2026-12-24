# 변경 기록

## Unreleased
- `status`가 실행 중 여부와 로그인 자동 시작 설정을 함께 알려준다 (전에는 켜짐/꺼짐만).
- 포털 응답에서 `Transfer-Encoding`과 `Content-Length`가 함께 오면 거부한다.
- `document.cookie` 값에 따옴표·세미콜론이 섞이면 이전 쿠키를 유지한다.
