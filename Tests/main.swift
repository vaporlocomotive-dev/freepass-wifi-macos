import Darwin
import Foundation

nonisolated(unsafe) var passed = 0
nonisolated(unsafe) var failed = 0

func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if condition {
        passed += 1
    } else {
        failed += 1
        print("FAIL line \(line): \(message)")
    }
}

func checkEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String, line: Int = #line) {
    if actual == expected {
        passed += 1
    } else {
        failed += 1
        print("FAIL line \(line): \(message) (got \(actual), expected \(expected))")
    }
}

func checkThrows(
    _ message: String,
    line: Int = #line,
    _ body: () throws -> Void,
    verify: (Error) -> Bool = { _ in true }
) {
    do {
        try body()
        failed += 1
        print("FAIL line \(line): \(message) (expected error, succeeded)")
    } catch {
        if verify(error) {
            passed += 1
        } else {
            failed += 1
            print("FAIL line \(line): \(message) (unexpected error: \(error))")
        }
    }
}

func isUnrecognized(_ error: Error) -> Bool {
    if case Failure.unrecognized = error { return true }
    return false
}

func isNetwork(_ expected: String) -> (Error) -> Bool {
    { error in
        if case Failure.network(let reason) = error {
            return reason == expected
        }
        return false
    }
}

func fieldsEqual(_ actual: Fields, _ expected: Fields) -> Bool {
    actual.count == expected.count
        && zip(actual, expected).allSatisfy { $0.key == $1.key && $0.value == $1.value }
}

final class CancelSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private let semaphore = DispatchSemaphore(value: 0)

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
        semaphore.signal()
    }

    func sleep(_ seconds: Double) -> Bool {
        semaphore.wait(timeout: .now() + seconds) == .success
    }
}

func writeAll(_ fd: Int32, _ data: Data, signal: CancelSignal) {
    data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var offset = 0
        while offset < data.count && !signal.isCancelled {
            let written = Darwin.send(fd, base + offset, data.count - offset, 0)
            if written > 0 {
                offset += written
            } else if written < 0 && errno == EINTR {
                continue
            } else {
                break
            }
        }
    }
}

func receiveFromPeer(
    _ chunks: [(data: Data, delay: Double)],
    deadline: Double? = nil,
    closeAfterWrite: Bool = true
) throws -> Response {
    var fds: [Int32] = [0, 0]
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
        throw Failure.network("socketpair failed: \(errno)")
    }
    let reader = fds[0]
    let writer = fds[1]
    var on: Int32 = 1
    _ = setsockopt(writer, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    let flags = fcntl(reader, F_GETFL)
    _ = fcntl(reader, F_SETFL, flags | O_NONBLOCK)

    let signal = CancelSignal()
    let done = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
        defer {
            close(writer)
            done.signal()
        }
        for chunk in chunks {
            if signal.isCancelled { break }
            if chunk.delay > 0 && signal.sleep(chunk.delay) { break }
            writeAll(writer, chunk.data, signal: signal)
        }
        if !closeAfterWrite {
            while !signal.isCancelled {
                if signal.sleep(0.05) { break }
            }
        }
    }

    defer {
        signal.cancel()
        shutdown(reader, SHUT_RDWR)
        close(reader)
        done.wait()
    }
    return try receive(reader, deadline: deadline ?? (now() + 2.0))
}

func receiveRaw(_ text: String, deadline: Double? = nil) throws -> Response {
    try receiveFromPeer([(Data(text.utf8), 0)], deadline: deadline)
}

// MARK: 1. Address & join

do {
    let full = Address("HTTP://FIRST.WIFI.OLLEH.COM/starbucks/index_kr.html?a=1&b=2#frag")
    checkEqual(full.scheme, "http", "Address lowercases scheme")
    checkEqual(full.host, "FIRST.WIFI.OLLEH.COM", "Address preserves host")
    checkEqual(full.path, "/starbucks/index_kr.html", "Address parses path")
    checkEqual(full.query, "a=1&b=2", "Address parses query")
    checkEqual(full.root, "http://FIRST.WIFI.OLLEH.COM", "Address root")
    checkEqual(
        full.string,
        "http://FIRST.WIFI.OLLEH.COM/starbucks/index_kr.html?a=1&b=2",
        "Address string strips fragment"
    )

    let noPath = Address("http://captive.apple.com")
    checkEqual(noPath.scheme, "http", "Address noPath scheme")
    checkEqual(noPath.host, "captive.apple.com", "Address noPath host")
    checkEqual(noPath.path, "", "Address noPath path")
    checkEqual(noPath.query, "", "Address noPath query")
    checkEqual(noPath.string, "http://captive.apple.com", "Address noPath string")

    let fragBeforeQuery = Address("http://example.com/p#frag?notquery=1")
    checkEqual(fragBeforeQuery.path, "/p", "Address strips fragment before query")
    checkEqual(fragBeforeQuery.query, "", "Address ignores query inside fragment")

    let queryOnly = Address("http://example.com?k=v")
    checkEqual(queryOnly.host, "example.com", "Address query without path host")
    checkEqual(queryOnly.path, "", "Address query without path path")
    checkEqual(queryOnly.query, "k=v", "Address query without path query")

    let userinfoPort = Address("http://user:pass@host:8080/path?q=1")
    checkEqual(userinfoPort.host, "user:pass@host:8080", "Address keeps userinfo and port in host")
    checkEqual(userinfoPort.path, "/path", "Address userinfo/port path")
    checkEqual(userinfoPort.query, "q=1", "Address userinfo/port query")

    let base = "http://first.wifi.olleh.com/starbucks/index_kr.html?old=1#top"
    checkEqual(
        join(base, "https://other.example/x"),
        "https://other.example/x",
        "join absolute URL"
    )
    checkEqual(
        join(base, "/starbucks/index_kr.html"),
        "http://first.wifi.olleh.com/starbucks/index_kr.html",
        "join root-relative URL"
    )
    checkEqual(
        join(base, "auth_issue.php"),
        "http://first.wifi.olleh.com/starbucks/auth_issue.php",
        "join relative URL"
    )
    checkEqual(
        join("http://captive.apple.com", "next.html"),
        "http://captive.apple.com/next.html",
        "join relative URL against base with no path"
    )
    checkEqual(
        join(base, ""),
        "http://first.wifi.olleh.com/starbucks/index_kr.html",
        "join empty reference strips query and fragment"
    )
    checkEqual(
        join(base, "?a=1"),
        "http://first.wifi.olleh.com/starbucks/index_kr.html?a=1",
        "join query-only reference"
    )
    checkEqual(
        join(base, "//evil.com/x"),
        "http://evil.com/x",
        "join protocol-relative reference"
    )
    checkEqual(
        join(base, "?url=http://captive.apple.com/hotspot-detect.html"),
        "http://first.wifi.olleh.com/starbucks/index_kr.html?url=http://captive.apple.com/hotspot-detect.html",
        "join query-only reference containing scheme delimiter"
    )
    checkEqual(
        urlencode([("k", "스타벅스 a_.-~")]),
        "k=%EC%8A%A4%ED%83%80%EB%B2%85%EC%8A%A4+a_.-~",
        "urlencode encodes UTF-8 and spaces while preserving unreserved characters"
    )
}

// MARK: 2. inPortal

do {
    check(
        inPortal("http://first.wifi.olleh.com/starbucks/index_kr.html"),
        "inPortal allows canonical portal URL"
    )
    check(
        inPortal("http://FIRST.WIFI.OLLEH.COM/starbucks/auth_issue.php?a=1"),
        "inPortal allows uppercase host with query"
    )

    let rejected = [
        ("https scheme", "https://first.wifi.olleh.com/starbucks/index_kr.html"),
        ("wrong host", "http://evil.com/starbucks/index_kr.html"),
        ("suffix host", "http://first.wifi.olleh.com.evil.com/starbucks/x"),
        ("userinfo", "http://first.wifi.olleh.com@evil.com/starbucks/x"),
        ("port 80", "http://first.wifi.olleh.com:80/starbucks/x"),
        ("port 8080", "http://first.wifi.olleh.com:8080/starbucks/x"),
        ("webauth path", "http://first.wifi.olleh.com/webauth/redirection.php"),
        ("dotdot traversal", "http://first.wifi.olleh.com/starbucks/../other"),
        ("nested dotdot traversal", "http://first.wifi.olleh.com/starbucks/a/../../other"),
        ("dot segment", "http://first.wifi.olleh.com/starbucks/./x"),
        ("double slash", "http://first.wifi.olleh.com/starbucks//x"),
        ("encoded dotdot lower", "http://first.wifi.olleh.com/starbucks/%2e%2e/other"),
        ("encoded dotdot mixed", "http://first.wifi.olleh.com/starbucks/%2E%2e/other"),
        ("double-encoded dotdot", "http://first.wifi.olleh.com/starbucks/%252e%252e/other"),
        ("double-encoded slash", "http://first.wifi.olleh.com/starbucks/%252fother"),
        ("double-encoded backslash", "http://first.wifi.olleh.com/starbucks/%255cother"),
        ("encoded slash", "http://first.wifi.olleh.com/starbucks/%2fother"),
        ("encoded backslash", "http://first.wifi.olleh.com/starbucks/%5cother"),
        ("literal backslash", "http://first.wifi.olleh.com/starbucks/\\x"),
        ("CRLF in path", "http://first.wifi.olleh.com/starbucks/x\r\nInjected: 1"),
        ("CRLF in query", "http://first.wifi.olleh.com/starbucks/x?a=1\r\n"),
        ("tab in URL", "http://first.wifi.olleh.com/starbucks/x\ty"),
        ("space in URL", "http://first.wifi.olleh.com/starbucks/x y"),
        ("space in query", "http://first.wifi.olleh.com/starbucks/x?a=1 2"),
        ("NUL in URL", "http://first.wifi.olleh.com/starbucks/x\0y"),
        ("DEL in query", "http://first.wifi.olleh.com/starbucks/x?a=\u{7f}"),
    ]
    for (label, url) in rejected {
        check(!inPortal(url), "inPortal rejects \(label)")
    }
}

// MARK: 3. masked

do {
    checkEqual(
        masked("http://first.wifi.olleh.com/webauth/redirection.php?ID=u1&ip=1.2.3.4&mac=aa:bb&ap_mac=cc:dd&ssid=KT_starbucks&url=http://example.com&apmodel=KT"),
        "http://first.wifi.olleh.com/webauth/redirection.php?ID=<masked>&ip=<masked>&mac=<masked>&ap_mac=<masked>&ssid=KT_starbucks&url=http://example.com&apmodel=KT",
        "masked hides secrets and keeps non-secrets"
    )
    checkEqual(
        masked("http://first.wifi.olleh.com/x?id=1&IP=2&MAC=3&AP_MAC=4"),
        "http://first.wifi.olleh.com/x?id=<masked>&IP=<masked>&MAC=<masked>&AP_MAC=<masked>",
        "masked is case-insensitive and preserves raw key casing"
    )
    checkEqual(
        masked("http://first.wifi.olleh.com/x?%69p=1.2.3.4&%49D=user&%6d%61c=aa:bb&flag&ssid=KT"),
        "http://first.wifi.olleh.com/x?%69p=<masked>&%49D=<masked>&%6d%61c=<masked>&flag&ssid=KT",
        "masked decodes percent-encoded keys, preserves raw key and bare flags"
    )
    checkEqual(
        masked("http://first.wifi.olleh.com/x?ssid=KT#ID=secret"),
        "http://first.wifi.olleh.com/x?ssid=KT",
        "masked strips fragment via Address without masking it into query"
    )
    checkEqual(
        masked("http://first.wifi.olleh.com/x?ID=a&ID=b&ip="),
        "http://first.wifi.olleh.com/x?ID=<masked>&ID=<masked>&ip=",
        "masked handles duplicate secret keys and empty secret value"
    )
}

// MARK: 4. branchLink regex

do {
    checkEqual(
        groups(branchLink, #"location.href = "http://first.wifi.olleh.com/webauth/redirection.php";"#),
        [["http://first.wifi.olleh.com/webauth/redirection.php"]],
        "branchLink matches double-quoted redirection.php"
    )
    checkEqual(
        groups(branchLink, #"location.href = 'http://first.wifi.olleh.com/webauth/redirection.php';"#),
        [["http://first.wifi.olleh.com/webauth/redirection.php"]],
        "branchLink matches single-quoted redirection.php"
    )
    checkEqual(
        groups(branchLink, #"location.href = 'http://first.wifi.olleh.com/webauth/redirection_secure.php?ID=abc&ip=1.2.3.4';"#),
        [["http://first.wifi.olleh.com/webauth/redirection_secure.php?ID=abc&ip=1.2.3.4"]],
        "branchLink matches single-quoted redirection_secure.php with query"
    )
    checkEqual(
        groups(branchLink, #"location.href = "http://first.wifi.olleh.com/webauth/redirection_secure.php?ID=abc&ip=1.2.3.4";"#),
        [["http://first.wifi.olleh.com/webauth/redirection_secure.php?ID=abc&ip=1.2.3.4"]],
        "branchLink matches double-quoted redirection_secure.php with query"
    )

    let badLinks = [
        ("CRLF", "\"http://first.wifi.olleh.com/webauth/redirection.php?a=1\r\nb=2\""),
        ("NUL", "\"http://first.wifi.olleh.com/webauth/redirection.php?a=1\0b=2\""),
        ("ESC", "\"http://first.wifi.olleh.com/webauth/redirection.php?a=1\u{1b}b=2\""),
        ("DEL", "\"http://first.wifi.olleh.com/webauth/redirection.php?a=1\u{7f}b=2\""),
        ("space", "\"http://first.wifi.olleh.com/webauth/redirection.php?a=1 2\""),
        ("php.evil", "\"http://first.wifi.olleh.com/webauth/redirection.php.evil\""),
        ("dotdot", "\"http://first.wifi.olleh.com/webauth/redirection.php/../other\""),
        ("fragment", "\"http://first.wifi.olleh.com/webauth/redirection.php#frag\""),
        ("query fragment", "\"http://first.wifi.olleh.com/webauth/redirection.php?a=1#frag\""),
        ("https", "\"https://first.wifi.olleh.com/webauth/redirection.php\""),
        ("wrong host", "\"http://evil.com/webauth/redirection.php\""),
    ]
    for (label, html) in badLinks {
        check(groups(branchLink, html).isEmpty, "branchLink rejects \(label)")
    }
}

// MARK: 5. Session.buildRequest

do {
    let session = Session(0)
    session.storeCookie("PHPSESSID", "sess1")
    session.storeCookie("mac", "aa:bb")

    let getBuilt = try session.buildRequest(
        "http://first.wifi.olleh.com/starbucks/index_kr.html?a=1",
        referer: "http://first.wifi.olleh.com/webauth/redirection.php"
    )
    let expectedGet = [
        "GET /starbucks/index_kr.html?a=1 HTTP/1.1",
        "Host: first.wifi.olleh.com",
        "Accept-Encoding: identity",
        "User-Agent: \(userAgent)",
        "Accept-Language: ko-KR,ko;q=0.9",
        "Connection: close",
        "Referer: http://first.wifi.olleh.com/webauth/redirection.php",
        "Cookie: PHPSESSID=sess1; mac=aa:bb",
        "",
        "",
    ].joined(separator: "\r\n")
    checkEqual(getBuilt.method, "GET", "buildRequest GET method")
    checkEqual(getBuilt.message, expectedGet, "buildRequest GET exact wire format and header order")

    let probeBuilt = try session.buildRequest(probeURL)
    let expectedProbe = [
        "GET /hotspot-detect.html HTTP/1.1",
        "Host: captive.apple.com",
        "Accept-Encoding: identity",
        "User-Agent: \(userAgent)",
        "Accept-Language: ko-KR,ko;q=0.9",
        "Connection: close",
        "",
        "",
    ].joined(separator: "\r\n")
    checkEqual(probeBuilt.message, expectedProbe, "buildRequest omits Cookie on non-portal host")

    let rootBuilt = try session.buildRequest("http://captive.apple.com")
    check(rootBuilt.message.hasPrefix("GET / HTTP/1.1\r\n"), "buildRequest uses / for empty path")

    let postData: Fields = [("k", "a b"), ("m", "1&2")]
    let postBody = "k=a+b&m=1%262"
    let postBuilt = try session.buildRequest(
        "http://first.wifi.olleh.com/starbucks/index_kr.html",
        data: postData,
        referer: "http://first.wifi.olleh.com/webauth/redirection.php"
    )
    let expectedPost = [
        "POST /starbucks/index_kr.html HTTP/1.1",
        "Host: first.wifi.olleh.com",
        "Accept-Encoding: identity",
        "Content-Length: \(postBody.utf8.count)",
        "User-Agent: \(userAgent)",
        "Accept-Language: ko-KR,ko;q=0.9",
        "Connection: close",
        "Referer: http://first.wifi.olleh.com/webauth/redirection.php",
        "Cookie: PHPSESSID=sess1; mac=aa:bb",
        "Content-Type: application/x-www-form-urlencoded",
        "",
        postBody,
    ].joined(separator: "\r\n")
    checkEqual(postBuilt.method, "POST", "buildRequest POST method")
    checkEqual(postBuilt.message, expectedPost, "buildRequest POST exact wire format and header order")

    let consentData: Fields = [("firstflag", "starbucks"), ("device", "pc")]
    let consentBody = "firstflag=starbucks&device=pc"
    let scriptedBuilt = try session.buildRequest(
        "http://first.wifi.olleh.com/starbucks/auth_issue.php",
        data: consentData,
        referer: "http://first.wifi.olleh.com/starbucks/index_kr.html",
        scripted: true
    )
    let expectedScripted = [
        "POST /starbucks/auth_issue.php HTTP/1.1",
        "Host: first.wifi.olleh.com",
        "Accept-Encoding: identity",
        "Content-Length: \(consentBody.utf8.count)",
        "User-Agent: \(userAgent)",
        "Accept-Language: ko-KR,ko;q=0.9",
        "Connection: close",
        "Referer: http://first.wifi.olleh.com/starbucks/index_kr.html",
        "Cookie: PHPSESSID=sess1; mac=aa:bb",
        "Content-Type: application/x-www-form-urlencoded; charset=UTF-8",
        "Origin: http://first.wifi.olleh.com",
        "X-Requested-With: XMLHttpRequest",
        "Accept: */*",
        "",
        consentBody,
    ].joined(separator: "\r\n")
    checkEqual(
        scriptedBuilt.message,
        expectedScripted,
        "buildRequest scripted POST exact wire format and header order"
    )

    checkThrows("buildRequest rejects https", {
        _ = try session.buildRequest("https://first.wifi.olleh.com/starbucks/index_kr.html")
    }, verify: isUnrecognized)
    checkThrows("buildRequest rejects POST outside /starbucks/", {
        _ = try session.buildRequest("http://first.wifi.olleh.com/webauth/redirection.php", data: [])
    }, verify: isUnrecognized)
    checkThrows("buildRequest rejects traversal POST", {
        _ = try session.buildRequest("http://first.wifi.olleh.com/starbucks/../other", data: [])
    }, verify: isUnrecognized)
    checkThrows("buildRequest rejects empty host", {
        _ = try session.buildRequest("http:///starbucks/index_kr.html")
    }, verify: isUnrecognized)

    let badRequestURLs = [
        ("CRLF in URL", "http://first.wifi.olleh.com/starbucks/a\r\nb"),
        ("LF in URL", "http://first.wifi.olleh.com/starbucks/a\nb"),
        ("space in URL", "http://first.wifi.olleh.com/starbucks/a b"),
        ("NUL in URL", "http://first.wifi.olleh.com/starbucks/a\0b"),
        ("DEL in URL", "http://first.wifi.olleh.com/starbucks/a\u{7f}b"),
        ("CRLF in query", "http://first.wifi.olleh.com/starbucks/a?x=1\r\ny=2"),
        ("LF in query", "http://first.wifi.olleh.com/starbucks/a?x=1\ny=2"),
        ("space in query", "http://first.wifi.olleh.com/starbucks/a?x=1 2"),
        ("NUL in query", "http://first.wifi.olleh.com/starbucks/a?x=1\02"),
        ("DEL in query", "http://first.wifi.olleh.com/starbucks/a?x=1\u{7f}2"),
    ]
    for (label, url) in badRequestURLs {
        checkThrows("buildRequest rejects \(label)", {
            _ = try session.buildRequest(url)
        }, verify: isUnrecognized)
    }

    let badReferers = [
        ("CRLF", "http://first.wifi.olleh.com/a\r\nb"),
        ("LF", "http://first.wifi.olleh.com/a\nb"),
        ("space", "http://first.wifi.olleh.com/a b"),
        ("NUL", "http://first.wifi.olleh.com/a\0b"),
        ("DEL", "http://first.wifi.olleh.com/a\u{7f}b"),
    ]
    for (label, referer) in badReferers {
        checkThrows("buildRequest rejects \(label) in referer", {
            _ = try session.buildRequest("http://first.wifi.olleh.com/starbucks/a", referer: referer)
        }, verify: isUnrecognized)
    }
}

// MARK: 6. Session.collectCookies / storeCookie

do {
    let session = Session(0)
    let response = Response(
        status: 200,
        headers: [
            ("Set-Cookie", "PHPSESSID=abc; Path=/; HttpOnly"),
            ("set-cookie", "noequals"),
            ("Set-Cookie", "=bar"),
            ("Set-Cookie", " "),
            ("Set-Cookie", "bad name=1"),
            ("Set-Cookie", "bad\tname=1"),
            ("Set-Cookie", "bad\rname=1"),
            ("Set-Cookie", "bad\nname=1"),
            ("Set-Cookie", "bad\0name=1"),
            ("Set-Cookie", "badval=x\ry"),
            ("Set-Cookie", "badval=x\ny"),
            ("Set-Cookie", "badval=x\ty"),
            ("Set-Cookie", "badval=x\0y"),
            ("Set-Cookie", "badval=x\u{7f}y"),
            ("Set-Cookie", "apmodel=KT AP 1; Path=/"),
            ("Set-Cookie", "quoted=\"abc\"; Path=/"),
            ("Set-Cookie", "token=a=b; Path=/"),
        ],
        body: Data(#"""
            <script>
            document.cookie = "mac=aa:bb; path=/";
            document.cookie = "mac=" + mac;
            document.cookie = "mac=zz" + rest;
            document.cookie = "ip=" + ip + "; path=/";
            document.cookie = "bare=1";
            document.cookie = "exp=2; path=/; expires=" + d;
            document.cookie = "PHPSESSID=xyz; path=/";
            document.cookie = "cr=a\#("\r")b; path=/";
            document.cookie = "lf=a\#("\n")b; path=/";
            document.cookie = "nul=a\#("\0")b; path=/";
            document.cookie = "del=a\#("\u{7f}")b; path=/";
            </script>
            """#.utf8)
    )
    session.collectCookies(from: response)
    session.storeCookie("semi;name", "v")
    session.storeCookie("semi_val", "a;b")
    session.storeCookie("eq=name", "v")
    session.storeCookie("   ", "v")

    let expected: Fields = [
        ("PHPSESSID", "xyz"),
        ("apmodel", "KT AP 1"),
        ("quoted", "\"abc\""),
        ("token", "a=b"),
        ("mac", "aa:bb"),
        ("bare", "1"),
        ("exp", "2"),
    ]
    check(fieldsEqual(session.cookies, expected), "collectCookies/storeCookie filters malformed and updates existing (got \(session.cookies))")

    let manyCookieSession = Session(0)
    let manyCookieBody = (0..<5_000).map { "document.cookie = \"k\($0)=v\($0); path=/\";" }.joined(separator: "\n")
    let manyCookieStart = now()
    manyCookieSession.collectCookies(from: Response(status: 200, headers: [], body: Data(manyCookieBody.utf8)))
    let manyCookieElapsed = now() - manyCookieStart
    checkEqual(manyCookieSession.cookies.count, maxCookies, "collectCookies caps unique cookies at \(maxCookies)")
    checkEqual(manyCookieSession.cookies.last?.key, "k\(maxCookies - 1)", "collectCookies keeps first \(maxCookies) cookies")
    checkEqual(manyCookieSession.cookies.last?.value, "v\(maxCookies - 1)", "collectCookies preserves insertion order for capped cookies")
    check(manyCookieElapsed < 1.0, "collectCookies completes linearly on 5k unique cookies (\(manyCookieElapsed)s)")

    manyCookieSession.storeCookie("k0", "updated")
    checkEqual(lookup(manyCookieSession.cookies, "k0"), "updated", "storeCookie allows updating existing cookie at count cap")

    let byteCapSession = Session(0)
    byteCapSession.storeCookie("a", String(repeating: "x", count: maxCookieBytes - 1))
    checkEqual(byteCapSession.cookies.count, 1, "storeCookie accepts cookie filling exact \(maxCookieBytes)-byte cap")
    byteCapSession.storeCookie("b", "y")
    checkEqual(byteCapSession.cookies.count, 1, "storeCookie rejects new cookie exceeding \(maxCookieBytes)-byte cap")
    byteCapSession.storeCookie("a", String(repeating: "z", count: maxCookieBytes))
    checkEqual(lookup(byteCapSession.cookies, "a")?.count, maxCookieBytes - 1, "storeCookie preserves previous value when update exceeds \(maxCookieBytes)-byte cap")
    byteCapSession.storeCookie("a", "short")
    byteCapSession.storeCookie("b", "ok")
    checkEqual(byteCapSession.cookies.count, 2, "storeCookie reclaims bytes after shrinking existing cookie")
}

// MARK: 7. hiddenForm

do {
    let html = """
        <form action="/starbucks/index_kr.html" method="post">
          <input type="hidden" name="a" value="1">
          <input type="hidden" value="2" name="b">
          <input type="hidden" name="a" value="3">
        </form>
        """
    if let form = hiddenForm(html) {
        checkEqual(form.action, "/starbucks/index_kr.html", "hiddenForm parses action")
        check(fieldsEqual(form.fields, [("a", "3"), ("b", "2")]), "hiddenForm handles value-before-name and duplicate overwrite")
    } else {
        check(false, "hiddenForm returned nil for valid form")
    }

    let upper = """
        <FORM data-action="/evil" formaction="/also-evil" ACTION="/real">
          <INPUT data-name="fake" NAME="real" VALUE="ok">
        </FORM>
        """
    if let form = hiddenForm(upper) {
        checkEqual(form.action, "/real", "hiddenForm is case-insensitive and ignores data-action/formaction")
        check(fieldsEqual(form.fields, [("real", "ok")]), "hiddenForm ignores data-name and handles uppercase tags")
    } else {
        check(false, "hiddenForm returned nil for uppercase form")
    }

    check(hiddenForm(#"<form action="/x"><input name="a" value="1">"#) == nil, "hiddenForm returns nil without closing tag")
    check(hiddenForm(#"<form data-action="/x"><input name="a" value="1"></form>"#) == nil, "hiddenForm returns nil without action")

    let multiForm = """
        <form id="dummy"><input name="skip" value="1"></form>
        <form action=""><input name="skip2" value="2"></form>
        <form action='/starbucks/index_kr.html'>
          <input type='hidden' name='a' value='1'>
          <input type="hidden" name="empty">
          <input type="hidden" name="dqempty" value="">
          <input type="hidden" name="sqempty" value=''>
          <input type="hidden" name = 'b' value = "2">
        </form>
        """
    if let form = hiddenForm(multiForm) {
        checkEqual(form.action, "/starbucks/index_kr.html", "hiddenForm skips earlier form without non-empty action and accepts single quotes")
        check(
            fieldsEqual(form.fields, [("a", "1"), ("empty", ""), ("dqempty", ""), ("sqempty", ""), ("b", "2")]),
            "hiddenForm defaults omitted value and handles empty quotes and spacing around '=' (got \(form.fields))"
        )
    } else {
        check(false, "hiddenForm returned nil for multi-form HTML")
    }

    let repeated = "<form action=\"/x\"><input " + String(repeating: "name=\"x\" ", count: 500) + "</form>"
    let started = now()
    let perfResult = hiddenForm(repeated)
    let elapsed = now() - started
    check(perfResult != nil && perfResult!.fields.isEmpty, "hiddenForm handles unclosed input with 500 attributes")
    check(elapsed < 1.0, "hiddenForm completes quickly on repeated attributes (\(elapsed)s)")

    check(
        hiddenForm(#"<form-custom action="/evil"><input name="a" value="1"></form>"#) == nil,
        "hiddenForm ignores hyphenated custom form tags"
    )
    if let customInput = hiddenForm(#"<form action="/ok"><input-custom name="bad" value="1"><input name="good" value="2"></form>"#) {
        check(
            fieldsEqual(customInput.fields, [("good", "2")]),
            "hiddenForm ignores hyphenated custom input tags"
        )
    } else {
        check(false, "hiddenForm returned nil for form with custom input tag")
    }

    let unclosedForms = String(repeating: "<form action=\"/x\">", count: 5_000)
    let t1 = now()
    check(hiddenForm(unclosedForms) == nil, "hiddenForm returns nil for 5k unclosed forms")
    check(now() - t1 < 1.0, "hiddenForm completes linearly on 5k unclosed forms")

    let leadingClose = "</form>" + unclosedForms
    let t2 = now()
    check(hiddenForm(leadingClose) == nil, "hiddenForm returns nil when only closing tag precedes unclosed forms")
    check(now() - t2 < 1.0, "hiddenForm breaks early when no closing tag remains")

    let dummyForms = String(repeating: "<form id=\"a\">", count: 5_000) + "</form>"
    let t3 = now()
    check(hiddenForm(dummyForms) == nil, "hiddenForm returns nil for 5k actionless forms with trailing close")
    check(now() - t3 < 1.0, "hiddenForm completes linearly on 5k actionless forms with trailing close")

    let unclosedOpenFollowedByClose = String(repeating: "<form ", count: 5_000) + "</form>"
    let t4 = now()
    check(hiddenForm(unclosedOpenFollowedByClose) == nil, "hiddenForm returns nil for 5k unclosed form opens with trailing close")
    check(now() - t4 < 1.0, "hiddenForm completes linearly on 5k unclosed form opens with trailing close")

    let unclosedInputs = "<form action=\"/x\">" + String(repeating: "<input ", count: 5_000) + "</form>"
    let t5 = now()
    let r5 = hiddenForm(unclosedInputs)
    check(r5 != nil && r5!.fields.isEmpty, "hiddenForm handles 5k unclosed inputs inside form")
    check(now() - t5 < 1.0, "hiddenForm completes linearly on 5k unclosed inputs inside form")

    let formWhitespace = "<form " + String(repeating: " ", count: 50_000) + "</form>"
    let t6 = now()
    check(hiddenForm(formWhitespace) == nil, "hiddenForm returns nil for 50k spaces in unclosed form")
    check(now() - t6 < 1.0, "hiddenForm completes linearly on 50k spaces in unclosed form")

    let inputWhitespace = "<form action=\"/x\"><input " + String(repeating: " ", count: 50_000) + "</form>"
    let t7 = now()
    let r7 = hiddenForm(inputWhitespace)
    check(r7 != nil && r7!.fields.isEmpty, "hiddenForm handles 50k spaces in unclosed input")
    check(now() - t7 < 1.0, "hiddenForm completes linearly on 50k spaces in unclosed input")

    let manyInputs = "<form action=\"/x\">"
        + (0..<10_000).map { "<input name=\"k\($0)\" value=\"\($0)\">" }.joined()
        + "</form>"
    let t8 = now()
    let r8 = hiddenForm(manyInputs)
    checkEqual(r8?.fields.count, 10_000, "hiddenForm parses 10k unique inputs")
    check(now() - t8 < 1.0, "hiddenForm completes linearly on 10k unique inputs (\(now() - t8)s)")
}

// MARK: 8. consentFields

do {
    let script = """
        $.ajax({
            data: {
                'firstflag': 'starbucks',
                'ssid': "KT_starbucks",
                'device': device,
                'empty': '',
            },
            url: 'auth_issue.php'
        });
        """
    do {
        let fields = try consentFields(script)
        let expected: Fields = [
            ("firstflag", "starbucks"),
            ("ssid", "KT_starbucks"),
            ("device", "pc"),
            ("empty", ""),
        ]
        check(fieldsEqual(fields, expected), "consentFields parses device, single-quoted, and double-quoted values (got \(fields))")
    } catch {
        check(false, "consentFields threw unexpectedly: \(error)")
    }

    checkThrows("consentFields throws when data: block missing", {
        _ = try consentFields("url: 'auth_issue.php'")
    }, verify: isUnrecognized)
    checkThrows("consentFields throws when url: terminator missing", {
        _ = try consentFields("data: { 'firstflag': 'starbucks' }")
    }, verify: isUnrecognized)
    checkThrows("consentFields throws on unknown unquoted value", {
        _ = try consentFields("data: { 'x': unknownVar }, url: 'auth_issue.php'")
    }, verify: isUnrecognized)
    checkThrows("consentFields throws on JS string concatenation", {
        _ = try consentFields("data: { 'firstflag': 'a' + b + 'c' }, url: 'auth_issue.php'")
    }, verify: isUnrecognized)

    let earlierDataNoURL = """
        $.ajax({ url: 'log.php', data: { foo: 1 } });
        $.ajax({
            data: {
                'firstflag': 'starbucks',
                'device': device,
            },
            url: 'auth_issue.php'
        });
        """
    let parsedAfterLog = try consentFields(earlierDataNoURL)
    check(
        fieldsEqual(parsedAfterLog, [("firstflag", "starbucks"), ("device", "pc")]),
        "consentFields skips earlier data block without trailing url:"
    )

    let earlierOtherAjax = """
        $.ajax({ data: { 'firstflag': 'other' }, url: 'other.php' });
        $.ajax({ data: { 'firstflag': 'starbucks', 'ssid': 'KT_starbucks' }, url: 'auth_issue.php' });
        """
    let parsedStarbucks = try consentFields(earlierOtherAjax)
    check(
        fieldsEqual(parsedStarbucks, [("firstflag", "starbucks"), ("ssid", "KT_starbucks")]),
        "consentFields prefers valid block with firstflag == starbucks"
    )

    checkThrows("consentFields throws on empty data block", {
        _ = try consentFields("data: {   }, url: 'auth_issue.php'")
    }, verify: isUnrecognized)
    checkThrows("consentFields rejects mixed non-single-quoted keys", {
        _ = try consentFields("data: { 'firstflag': 'starbucks', \"ssid\": 'KT_starbucks_Secure', secure_id: devId }, url: 'auth_issue.php'")
    }, verify: isUnrecognized)

    let singleLine = try consentFields("data: { 'firstflag': 'starbucks', 'ssid': 'kt_starbucks' }, url: 'auth_issue.php'")
    check(
        fieldsEqual(singleLine, [("firstflag", "starbucks"), ("ssid", "kt_starbucks")]),
        "consentFields parses single-line block without trailing comma"
    )
    checkThrows("consentFields rejects CRLF-separated invalid entry", {
        _ = try consentFields("data: { 'firstflag': 'starbucks'\r\nunknown: 1 }, url: 'auth_issue.php'")
    }, verify: isUnrecognized)

    let withComments = """
        $.ajax({
            data: {
                // 'old': 'x',
                'firstflag': 'starbucks',
                'device': device, // pc, comment
                'apurl': 'http://first.wifi.olleh.com/starbucks/'
            },
            url: 'auth_issue.php'
        });
        """
    let parsedWithComments = try consentFields(withComments)
    check(
        fieldsEqual(
            parsedWithComments,
            [
                ("firstflag", "starbucks"),
                ("device", "pc"),
                ("apurl", "http://first.wifi.olleh.com/starbucks/"),
            ]
        ),
        "consentFields skips line and trailing // comments without corrupting URLs (got \(parsedWithComments))"
    )
}

// MARK: 9. consentOutcome

do {
    func reply(_ status: Int, _ body: String) -> Response {
        Response(status: status, headers: [], body: Data(body.utf8))
    }

    let cases: [(String, Response, Bool, String)] = [
        ("200 0000", reply(200, #"{"result_cd":"0000"}"#), true, "authorized"),
        ("200 2001", reply(200, #"{"result_cd":"2001"}"#), false, "consent rejected (2001)"),
        ("500 0000", reply(500, #"{"result_cd":"0000"}"#), false, "consent rejected (HTTP 500)"),
        ("400 3001", reply(400, #"{"result_cd":"3001"}"#), false, "consent rejected (3001)"),
        ("200 HTML", reply(200, #"<html>"result_cd":"0000"</html>"#), false, "consent rejected (unreadable)"),
        ("200 CRLF code", reply(200, "{\"result_cd\":\"bad\\r\\nLOG\"}"), false, "consent rejected (unreadable)"),
        ("502 non-JSON", reply(502, "Bad Gateway"), false, "consent rejected (HTTP 502)"),
        ("200 nested", reply(200, #"{"outer":{"result_cd":"0000"}}"#), false, "consent rejected (unreadable)"),
        ("200 unicode escape", reply(200, #"{"result_cd":"\u0030000"}"#), true, "authorized"),
        ("200 long code", reply(200, "{\"result_cd\":\"\(String(repeating: "A", count: 40))\"}"), false, "consent rejected (\(String(repeating: "A", count: 32)))"),
        ("200 EUC-KR sibling 0000", Response(status: 200, headers: [], body: Data(#"{"result_cd":"0000","result_msg":""#.utf8) + Data([0xC0, 0xCE, 0xC1, 0xF5]) + Data(#""}"#.utf8)), true, "authorized"),
        ("200 EUC-KR sibling 2001", Response(status: 200, headers: [], body: Data(#"{"result_cd":"2001","result_msg":""#.utf8) + Data([0xC0, 0xCE, 0xC1, 0xF5]) + Data(#""}"#.utf8)), false, "consent rejected (2001)"),
        ("200 UTF-8 BOM", Response(status: 200, headers: [], body: Data([0xEF, 0xBB, 0xBF]) + Data(#"{"result_cd":"0000"}"#.utf8)), true, "authorized"),
        ("200 BOM and EUC-KR sibling", Response(status: 200, headers: [], body: Data([0xEF, 0xBB, 0xBF]) + Data(#"{"result_cd":"0000","result_msg":""#.utf8) + Data([0xC0, 0xCE, 0xC1, 0xF5]) + Data(#""}"#.utf8)), true, "authorized"),
        ("200 int result_cd", reply(200, #"{"result_cd":0}"#), false, "consent rejected (unreadable)"),
        ("200 null result_cd", reply(200, #"{"result_cd":null}"#), false, "consent rejected (unreadable)"),
        ("200 empty result_cd", reply(200, #"{"result_cd":""}"#), false, "consent rejected (unreadable)"),
        ("200 underscore code", reply(200, #"{"result_cd":"ERR_01"}"#), false, "consent rejected (ERR_01)"),
    ]
    for (label, response, expectedOK, expectedText) in cases {
        let result = consentOutcome(response)
        checkEqual(result.ok, expectedOK, "consentOutcome ok for \(label)")
        checkEqual(result.text, expectedText, "consentOutcome text for \(label)")
    }
}

// MARK: 10. serviceStatus

do {
    let cases: [(String, String, String?)] = [
        ("running loaded registered", #"[{"running":true,"loaded":true,"registered":true}]"#, "freepass-wifi is on"),
        ("running loaded not registered", #"[{"running":true,"loaded":true,"registered":false}]"#, "freepass-wifi is on (not set to start at login)"),
        ("running loaded no registered", #"[{"running":true,"loaded":true}]"#, "freepass-wifi is on"),
        ("not running loaded registered", #"[{"running":false,"loaded":true,"registered":true}]"#, "freepass-wifi is on but not running"),
        ("not running loaded not registered", #"[{"running":false,"loaded":true,"registered":false}]"#, "freepass-wifi is on but not running"),
        ("off still registered", #"[{"running":false,"loaded":false,"registered":true}]"#, "freepass-wifi is off (still set to start at login)"),
        ("off not registered", #"[{"running":false,"loaded":false,"registered":false}]"#, "freepass-wifi is off"),
        ("off no registered", #"[{"running":false,"loaded":false}]"#, "freepass-wifi is off"),
        ("empty array", "[]", nil),
        ("empty object entry", "[{}]", nil),
        ("non-array JSON", "{}", nil),
        ("invalid JSON", "{bad", nil),
    ]
    for (label, json, expected) in cases {
        let actual = serviceStatus(from: Data(json.utf8))
        checkEqual(actual, expected, "serviceStatus for \(label)")
    }
}

// MARK: 11. receive(_:deadline:)

do {
    let multiChunk = try receiveFromPeer([
        (Data("HTTP/1.1 200 OK\r\nContent-Length: 11\r\n".utf8), 0),
        (Data("\r\nhello ".utf8), 0.01),
        (Data("world".utf8), 0.01),
    ])
    checkEqual(multiChunk.status, 200, "receive multi-chunk Content-Length status")
    checkEqual(multiChunk.text, "hello world", "receive multi-chunk Content-Length body")

    let zero = try receiveRaw("HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n")
    checkEqual(zero.status, 204, "receive Content-Length: 0 status")
    checkEqual(zero.body.count, 0, "receive Content-Length: 0 body")

    let dupSame = try receiveRaw("HTTP/1.1 200 OK\r\nContent-Length: 5\r\nContent-Length:  5 \r\n\r\nhello")
    checkEqual(dupSame.text, "hello", "receive duplicate identical Content-Length")

    checkThrows("receive rejects conflicting duplicate Content-Length", {
        _ = try receiveRaw("HTTP/1.1 200 OK\r\nContent-Length: 5\r\nContent-Length: 6\r\n\r\nhello")
    }, verify: isNetwork("BadContentLength"))

    for badCL in ["-1", "+10", "abc", "5, 5"] {
        checkThrows("receive rejects Content-Length: \(badCL)", {
            _ = try receiveRaw("HTTP/1.1 200 OK\r\nContent-Length: \(badCL)\r\n\r\n")
        }, verify: isNetwork("BadContentLength"))
    }

    let chunked = try receiveRaw(
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
            + "a;foo=bar\r\n0123456789\r\n"
            + "A\r\nabcdefghij\r\n"
            + "0\r\n\r\n"
    )
    checkEqual(chunked.text, "0123456789abcdefghij", "receive chunked with extension and mixed-case hex")

    checkThrows("receive rejects chunked +10 size", {
        _ = try receiveRaw("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n+10\r\n")
    }, verify: isNetwork("IncompleteRead"))

    checkThrows("receive rejects chunked non-empty line after body", {
        _ = try receiveRaw("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhelloX\r\n0\r\n\r\n")
    }, verify: isNetwork("IncompleteRead"))

    checkThrows("receive rejects truncated chunked response", {
        _ = try receiveRaw("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n")
    }, verify: isNetwork("IncompleteRead"))

    checkThrows("receive rejects chunked huge hex overflow", {
        _ = try receiveRaw("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nFFFFFFFFFFFFFFFF\r\n")
    }, verify: isNetwork("IncompleteRead"))

    checkThrows("receive rejects Transfer-Encoding: gzip", {
        _ = try receiveRaw("HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip\r\n\r\n")
    }, verify: isNetwork("UnsupportedTransferEncoding"))

    checkThrows("receive rejects duplicate Transfer-Encoding: chunked", {
        _ = try receiveRaw("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n")
    }, verify: isNetwork("UnsupportedTransferEncoding"))

    checkThrows("receive rejects simultaneous Transfer-Encoding and Content-Length", {
        _ = try receiveRaw("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n0\r\n\r\n")
    }, verify: isNetwork("AmbiguousFraming"))

    checkThrows("receive rejects simultaneous Content-Length and Transfer-Encoding", {
        _ = try receiveRaw("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nTransfer-Encoding: gzip\r\n\r\n")
    }, verify: isNetwork("AmbiguousFraming"))

    checkThrows("receive rejects empty Transfer-Encoding with Content-Length", {
        _ = try receiveRaw("HTTP/1.1 200 OK\r\nTransfer-Encoding: \r\nContent-Length: 5\r\n\r\nhello")
    }, verify: isNetwork("AmbiguousFraming"))

    let closeDelimited = try receiveRaw("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nclose-body")
    checkEqual(closeDelimited.text, "close-body", "receive close-delimited body")

    let closeEmpty = try receiveRaw("HTTP/1.1 200 OK\r\n\r\n")
    check(closeEmpty.body.isEmpty, "receive empty close-delimited body")

    for badStatus in [
        "HTTP/foo 200 OK",
        "HTTP/2.0 200 OK",
        "HTTP/1.1 2000 OK",
        "HTTP/1.1 +200 OK",
        "HTTP/1.1 20 OK",
    ] {
        checkThrows("receive rejects bad status line \(badStatus)", {
            _ = try receiveRaw("\(badStatus)\r\n\r\n")
        }, verify: isNetwork("BadStatusLine"))
    }

    let http10 = try receiveRaw("HTTP/1.0 200 OK\r\nContent-Length: 2\r\n\r\nok")
    checkEqual(http10.status, 200, "receive accepts HTTP/1.0 status")
    checkEqual(http10.text, "ok", "receive accepts HTTP/1.0 body")

    let bigHeader = "HTTP/1.1 200 OK\r\nX-A: " + String(repeating: "a", count: maxHeaderBytes) + "\r\n\r\n"
    checkThrows("receive rejects header line exceeding maxHeaderBytes", {
        _ = try receiveRaw(bigHeader)
    }, verify: isNetwork("HeadersTooLarge"))

    let manyHeaders = "HTTP/1.1 200 OK\r\n"
        + String(repeating: "X-Fill: " + String(repeating: "b", count: 1000) + "\r\n", count: 70)
        + "\r\n"
    checkThrows("receive rejects cumulative headers exceeding maxHeaderBytes", {
        _ = try receiveRaw(manyHeaders)
    }, verify: isNetwork("HeadersTooLarge"))

    let exactBody = Data(repeating: UInt8(ascii: "x"), count: maxBodyBytes)
    let exactCL = try receiveFromPeer([
        (Data("HTTP/1.1 200 OK\r\nContent-Length: \(maxBodyBytes)\r\n\r\n".utf8), 0),
        (exactBody, 0),
    ])
    checkEqual(exactCL.body.count, maxBodyBytes, "receive accepts Content-Length equal to maxBodyBytes")

    checkThrows("receive rejects Content-Length exceeding maxBodyBytes", {
        _ = try receiveRaw("HTTP/1.1 200 OK\r\nContent-Length: \(maxBodyBytes + 1)\r\n\r\n")
    }, verify: isNetwork("ResponseTooLarge"))

    let oversizedHex = String(maxBodyBytes + 1, radix: 16)
    checkThrows("receive rejects chunked size exceeding maxBodyBytes", {
        _ = try receiveRaw("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n\(oversizedHex)\r\n")
    }, verify: isNetwork("ResponseTooLarge"))

    let closeTooBig = Data(repeating: UInt8(ascii: "z"), count: maxBodyBytes + 1)
    checkThrows("receive rejects close-delimited body exceeding maxBodyBytes", {
        _ = try receiveFromPeer([
            (Data("HTTP/1.1 200 OK\r\n\r\n".utf8), 0),
            (closeTooBig, 0),
        ])
    }, verify: isNetwork("ResponseTooLarge"))

    checkThrows("receive rejects EOF before Content-Length", {
        _ = try receiveRaw("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nshort")
    }, verify: isNetwork("IncompleteRead"))

    let trickleChunks = (0..<30).map { _ in (Data([UInt8(ascii: "a")]), 0.05) }
    let trickleStart = now()
    checkThrows("receive enforces wall-clock deadline against trickling peer", {
        _ = try receiveFromPeer(trickleChunks, deadline: trickleStart + 0.15, closeAfterWrite: false)
    }, verify: isNetwork("timed out"))
    let trickleElapsed = now() - trickleStart
    check(trickleElapsed < 1.0, "receive timed out promptly against trickling peer (\(trickleElapsed)s)")

    checkThrows("receive rejects response with both Content-Length and Transfer-Encoding: chunked", {
        _ = try receiveRaw(
            "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n"
        )
    }, verify: isNetwork("AmbiguousFraming"))

    let headerPrefix = "HTTP/1.1 200 OK\r\nX-A: "
    let headerSuffix = "\r\n\r\n"
    let exactHeaderFill = maxHeaderBytes - headerPrefix.utf8.count - headerSuffix.utf8.count
    let exactHeader = try receiveRaw(headerPrefix + String(repeating: "h", count: exactHeaderFill) + headerSuffix)
    checkEqual(exactHeader.status, 200, "receive accepts headers equal to maxHeaderBytes")

    checkThrows("receive rejects header bytes exceeding maxHeaderBytes without newline", {
        _ = try receiveRaw(String(repeating: "h", count: maxHeaderBytes + 1))
    }, verify: isNetwork("HeadersTooLarge"))

    let exactChunkHex = String(maxBodyBytes, radix: 16)
    let exactChunked = try receiveFromPeer([
        (Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n\(exactChunkHex)\r\n".utf8), 0),
        (exactBody, 0),
        (Data("\r\n0\r\n\r\n".utf8), 0),
    ])
    checkEqual(exactChunked.body.count, maxBodyBytes, "receive accepts chunked body equal to maxBodyBytes")

    let exactClose = try receiveFromPeer([
        (Data("HTTP/1.1 200 OK\r\n\r\n".utf8), 0),
        (exactBody, 0),
    ])
    checkEqual(exactClose.body.count, maxBodyBytes, "receive accepts close-delimited body equal to maxBodyBytes")

    let noReason = try receiveRaw("HTTP/1.1 200\r\nContent-Length: 2\r\n\r\nok")
    checkEqual(noReason.status, 200, "receive accepts status line without reason phrase")
    checkEqual(noReason.text, "ok", "receive body without reason phrase")

    let bareLF = try receiveRaw("HTTP/1.1 200 OK\nContent-Length: 2\n\nok")
    checkEqual(bareLF.text, "ok", "receive accepts bare LF line endings")

    let keepAliveStart = now()
    let redirectNoCL = try receiveFromPeer(
        [(Data("HTTP/1.1 302 Found\r\nLocation: http://first.wifi.olleh.com/webauth/index.html\r\n\r\n".utf8), 0)],
        deadline: keepAliveStart + 2.0,
        closeAfterWrite: false
    )
    check(now() - keepAliveStart < 1.0, "receive returns promptly for keep-alive 302 with Location")
    checkEqual(redirectNoCL.header("Location"), ["http://first.wifi.olleh.com/webauth/index.html"], "receive preserves keep-alive 302 Location")

    let noContentStart = now()
    let keepAlive204 = try receiveFromPeer(
        [(Data("HTTP/1.1 204 No Content\r\n\r\n".utf8), 0)],
        deadline: noContentStart + 2.0,
        closeAfterWrite: false
    )
    check(now() - noContentStart < 1.0 && keepAlive204.body.isEmpty, "receive returns promptly for keep-alive 204 without CL")

    for statusLine in ["HTTP/1.1 100 Continue", "HTTP/1.1 204 No Content", "HTTP/1.1 304 Not Modified"] {
        let start = now()
        let reply = try receiveFromPeer(
            [(Data("\(statusLine)\r\nContent-Length: 100\r\n\r\n".utf8), 0)],
            deadline: start + 2.0,
            closeAfterWrite: false
        )
        check(now() - start < 1.0 && reply.body.isEmpty, "receive ignores Content-Length on \(statusLine)")
    }
    let reply204TE = try receiveFromPeer(
        [(Data("HTTP/1.1 204 No Content\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n".utf8), 0)],
        deadline: now() + 2.0,
        closeAfterWrite: false
    )
    check(reply204TE.status == 204 && reply204TE.body.isEmpty, "receive returns immediately for 204 despite TE+CL")

    let upperChunked = try receiveRaw("HTTP/1.1 200 OK\r\nTransfer-Encoding: CHUNKED\r\n\r\n2\r\nok\r\n0;ext=1\r\n\r\n")
    checkEqual(upperChunked.text, "ok", "receive accepts uppercase CHUNKED and 0-chunk extension")

    checkThrows("receive rejects bare CR in chunk-size extension", {
        _ = try receiveRaw("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2;ext=a\rb\r\nok\r\n0\r\n\r\n")
    }, verify: isNetwork("AmbiguousFraming"))

    checkThrows("receive rejects bare CR in terminating chunk extension", {
        _ = try receiveRaw("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok\r\n0;ext=a\rb\r\n\r\n")
    }, verify: isNetwork("AmbiguousFraming"))

    checkThrows("receive rejects bare CR in chunk trailer line", {
        _ = try receiveRaw("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok\r\r\n0\r\n\r\n")
    }, verify: isNetwork("AmbiguousFraming"))

    checkThrows("receive rejects gzip, chunked Transfer-Encoding", {
        _ = try receiveRaw("HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip, chunked\r\n\r\n0\r\n\r\n")
    }, verify: isNetwork("UnsupportedTransferEncoding"))

    let paddedCL = try receiveRaw("HTTP/1.1 200 OK\r\nContent-Length: 0005\r\n\r\nhello")
    checkEqual(paddedCL.text, "hello", "receive accepts zero-padded Content-Length")

    checkThrows("receive rejects empty Content-Length", {
        _ = try receiveRaw("HTTP/1.1 200 OK\r\nContent-Length: \r\n\r\n")
    }, verify: isNetwork("BadContentLength"))

    checkThrows("receive rejects bare CR in header line", {
        _ = try receiveRaw("HTTP/1.1 200 OK\r\nX-Test: a\rb\r\n\r\n")
    }, verify: isNetwork("AmbiguousFraming"))

    checkThrows("receive rejects empty header name", {
        _ = try receiveRaw("HTTP/1.1 200 OK\r\n: value\r\n\r\n")
    }, verify: isNetwork("BadHeader"))

    checkThrows("receive rejects whitespace in header name", {
        _ = try receiveRaw("HTTP/1.1 200 OK\r\nBad Name: value\r\n\r\n")
    }, verify: isNetwork("BadHeader"))

    checkThrows("receive rejects status outside 100...599", {
        _ = try receiveRaw("HTTP/1.1 099 Weird\r\n\r\n")
    }, verify: isNetwork("BadStatusLine"))
}

// MARK: 12. resolve(_:_:deadline:)

do {
    let lo0 = if_nametoindex("lo0")
    check(lo0 != 0, "lo0 interface index exists")
    let addr = try resolve("127.0.0.1", lo0, deadline: now() + 1.0)
    checkEqual(addr.s_addr, inet_addr("127.0.0.1"), "resolve returns matching in_addr for IPv4 literal")

    checkThrows("resolve rejects 0.0.0.0 literal", {
        _ = try resolve("0.0.0.0", lo0, deadline: now() + 1.0)
    }, verify: isNetwork("invalid lookup"))
    for nonIPv4Literal in ["0177.0.0.1", "127.0.0.1 ", "[::1]"] {
        checkThrows("resolve does not fast-path \(nonIPv4Literal)", {
            _ = try resolve(nonIPv4Literal, lo0, deadline: now() - 0.1)
        }, verify: { error in
            if case Failure.network(let reason) = error {
                return reason == "timed out" || reason.hasPrefix("lookup failed")
            }
            return false
        })
    }
    checkThrows("resolve rejects ifindex 0", {
        _ = try resolve("127.0.0.1", 0, deadline: now() + 1.0)
    }, verify: isNetwork("invalid lookup"))
    checkThrows("resolve rejects empty host", {
        _ = try resolve("", lo0, deadline: now() + 1.0)
    }, verify: isNetwork("invalid lookup"))
    checkThrows("resolve rejects host containing NUL", {
        _ = try resolve("127.0.0.1\0evil", lo0, deadline: now() + 1.0)
    }, verify: isNetwork("invalid lookup"))
    checkThrows("connectBound rejects ifindex 0", {
        _ = try connectBound("127.0.0.1", 0, deadline: now() + 1.0)
    }, verify: isNetwork("invalid interface"))
}

// MARK: 13. online(_:)

do {
    check(
        online(Response(status: 200, headers: [], body: Data("<HTML><BODY><TITLE>Success</TITLE></BODY></HTML>".utf8))),
        "online returns true for 200 with Success"
    )
    check(
        !online(Response(status: 302, headers: [], body: Data("<TITLE>Success</TITLE>".utf8))),
        "online returns false for 302 even with Success"
    )
    check(
        !online(Response(status: 200, headers: [], body: Data("<html>login</html>".utf8))),
        "online returns false for 200 without Success"
    )
}

// MARK: 14. brewEnvironment & brewExecutable

do {
    let env = brewEnvironment(from: [
        "PATH": "/usr/bin:/bin",
        "HOMEBREW_FORCE_API_AUTO_UPDATE": "1",
        "HOMEBREW_ANALYTICS_DEBUG": "1",
    ])
    checkEqual(env["HOMEBREW_NO_AUTO_UPDATE"], "1", "brewEnvironment sets HOMEBREW_NO_AUTO_UPDATE")
    checkEqual(env["HOMEBREW_API_UPDATED"], "1", "brewEnvironment sets HOMEBREW_API_UPDATED")
    checkEqual(env["HOMEBREW_NO_ANALYTICS"], "1", "brewEnvironment sets HOMEBREW_NO_ANALYTICS")
    checkEqual(env["HOMEBREW_NO_ENV_HINTS"], "1", "brewEnvironment sets HOMEBREW_NO_ENV_HINTS")
    checkEqual(env["HOMEBREW_FORCE_API_AUTO_UPDATE"], nil, "brewEnvironment removes HOMEBREW_FORCE_API_AUTO_UPDATE")
    checkEqual(env["HOMEBREW_ANALYTICS_DEBUG"], nil, "brewEnvironment removes HOMEBREW_ANALYTICS_DEBUG")
    checkEqual(env["PATH"], "/usr/bin:/bin", "brewEnvironment preserves unrelated variables")
    checkEqual(env["HOME"], NSHomeDirectory(), "brewEnvironment populates missing HOME")
    checkEqual(brewEnvironment(from: ["HOME": ""])["HOME"], NSHomeDirectory(), "brewEnvironment populates empty HOME")
    checkEqual(brewEnvironment(from: ["HOME": "/custom/home"])["HOME"], "/custom/home", "brewEnvironment preserves non-empty HOME")

    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appendingPathComponent("freepass-brew-test-\(UUID().uuidString)")
    let pathDir = tempDir.appendingPathComponent("pathdir")
    let dirNamedBrew = pathDir.appendingPathComponent("brew")
    let prefixBin = tempDir.appendingPathComponent("custom/bin")
    let fakeBrew = prefixBin.appendingPathComponent("brew")
    let fakeSelf = prefixBin.appendingPathComponent("freepass-wifi")
    defer { try? fm.removeItem(at: tempDir) }
    try fm.createDirectory(at: dirNamedBrew, withIntermediateDirectories: true)
    try fm.createDirectory(at: prefixBin, withIntermediateDirectories: true)
    fm.createFile(atPath: fakeBrew.path, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])

    let found = brewExecutable(environment: ["PATH": pathDir.path], executablePath: fakeSelf.path)
    checkEqual(found.path, fakeBrew.path, "brewExecutable skips directory named brew and finds sibling brew")
    checkEqual(found.prefix, [], "brewExecutable returns empty prefix for direct binary")
}

// MARK: 15. waitSocket & sendAll

do {
    var fds: [Int32] = [-1, -1]
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
        check(false, "socketpair for waitSocket/sendAll")
        fatalError("socketpair failed")
    }
    check(true, "socketpair for waitSocket/sendAll")
    let writer = fds[0]
    let reader = fds[1]
    defer {
        if fds[0] >= 0 { close(fds[0]) }
        if fds[1] >= 0 { close(fds[1]) }
    }
    var on: Int32 = 1
    _ = setsockopt(writer, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    let flags = fcntl(writer, F_GETFL)
    _ = fcntl(writer, F_SETFL, flags | O_NONBLOCK)

    checkThrows("waitSocket times out immediately for expired deadline", {
        try waitSocket(reader, Int16(POLLIN), deadline: now() - 0.1)
    }, verify: isNetwork("timed out"))

    try sendAll(writer, Data(), deadline: now() + 1.0)
    check(true, "sendAll succeeds immediately for empty data")

    let payload = Data((0..<(256 * 1024 + 137)).map { UInt8($0 & 0xFF) })
    nonisolated(unsafe) var received = Data()
    let readDone = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        var buf = [UInt8](repeating: 0, count: 16_384)
        while received.count < payload.count {
            let n = recv(reader, &buf, buf.count, 0)
            if n > 0 {
                received.append(contentsOf: buf[..<n])
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                break
            }
        }
        readDone.signal()
    }
    let readCompleted: Bool
    do {
        try sendAll(writer, payload, deadline: now() + 2.0)
        readCompleted = readDone.wait(timeout: .now() + 2.0) == .success
    } catch {
        shutdown(reader, SHUT_RDWR)
        readDone.wait()
        throw error
    }
    if !readCompleted {
        shutdown(reader, SHUT_RDWR)
        readDone.wait()
    }
    check(readCompleted, "sendAll reader completed before timeout")
    checkEqual(received, payload, "sendAll transfers large payload intact across socket buffer")

    close(reader)
    fds[1] = -1
    var closedErr = false
    do {
        try sendAll(writer, Data(repeating: 0x41, count: 1024), deadline: now() + 1.0)
    } catch Failure.network {
        closedErr = true
    }
    check(closedErr, "sendAll throws Failure.network when peer closes socket")
}

// MARK: 16. authenticate(_:_:_:)

do {
    final class MockSession: Session {
        struct Call {
            let method: String
            let url: String
            let data: Fields?
            let referer: String?
            let scripted: Bool
            let message: String
        }

        let handler: (Call) throws -> Response
        var calls: [Call] = []

        init(trace: @escaping (String) -> Void = { _ in }, _ handler: @escaping (Call) throws -> Response) {
            self.handler = handler
            super.init(1, trace: trace)
        }

        override func request(
            _ url: String, data: Fields? = nil, referer: String? = nil, scripted: Bool = false
        ) throws -> Response {
            let built = try buildRequest(url, data: data, referer: referer, scripted: scripted)
            let call = Call(
                method: built.method, url: url, data: data, referer: referer,
                scripted: scripted, message: built.message
            )
            calls.append(call)
            let response = try handler(call)
            if built.target.host.lowercased() == portalHost {
                collectCookies(from: response)
            }
            return response
        }
    }

    let entryURL = "http://first.wifi.olleh.com/webauth/index.html"
    let branchURL = "http://first.wifi.olleh.com/webauth/redirection.php?ip=1.2.3.4&mac=aa:bb"
    let entryHTML = #"<script>location.href = "\#(branchURL)";</script>"#
    let branchHTML = #"""
        <script>document.cookie = "mac=aa:bb; path=/";</script>
        <form action="/starbucks/index_kr.html">
          <input type="hidden" name="firstflag" value="starbucks">
          <input type="hidden" name="ssid" value="KT_starbucks">
        </form>
        """#
    func consentHTML(ssid: String = "KT_starbucks", firstflag: String = "starbucks", secureId: String = "") -> String {
        """
        <script>
        $.ajax({
            data: {
                'firstflag': '\(firstflag)',
                'ssid': '\(ssid)',
                'secure_id': '\(secureId)',
                'device': device,
            },
            url: 'auth_issue.php'
        });
        </script>
        """
    }
    func htmlReply(_ status: Int, _ body: String, headers: Fields = []) -> Response {
        Response(status: status, headers: headers, body: Data(body.utf8))
    }

    // Happy path
    let happy = MockSession { call in
        switch call.url {
        case entryURL:
            return htmlReply(200, entryHTML)
        case branchURL:
            return htmlReply(200, branchHTML, headers: [("Set-Cookie", "PHPSESSID=s1; Path=/")])
        case "http://first.wifi.olleh.com/starbucks/index_kr.html":
            return htmlReply(200, consentHTML())
        case "http://first.wifi.olleh.com/starbucks/auth_issue.php":
            return htmlReply(200, #"{"result_cd":"0000"}"#)
        default:
            throw Failure.unrecognized
        }
    }
    let happyResult = try authenticate(happy, entryURL, { true })
    check(happyResult.ok && happyResult.text == "authorized", "authenticate happy path returns authorized")
    checkEqual(happy.calls.count, 4, "authenticate happy path performs 4 requests")
    checkEqual(happy.calls[1].referer, entryURL, "authenticate branch request sets Referer to entry")
    check(happy.calls[2].message.contains("Cookie: PHPSESSID=s1; mac=aa:bb\r\n"), "authenticate forwards Set-Cookie and document.cookie to consent page")
    checkEqual(happy.calls[2].referer, branchURL, "authenticate consent page sets Referer to branch")
    check(happy.calls[3].scripted, "authenticate consent POST is scripted")
    check(happy.calls[3].message.contains("X-Requested-With: XMLHttpRequest\r\n"), "authenticate consent POST sets X-Requested-With")
    check(happy.calls[3].message.contains("Origin: http://first.wifi.olleh.com\r\n"), "authenticate consent POST sets Origin")
    check(happy.calls[3].message.contains("Cookie: PHPSESSID=s1; mac=aa:bb\r\n"), "authenticate consent POST forwards cookies")
    checkEqual(lookup(happy.calls[3].data ?? [], "device"), "pc", "authenticate maps device to pc")

    // KT_starbucks_Secure with and without secure_id
    let secureOK = MockSession { call in
        switch call.url {
        case entryURL: return htmlReply(200, entryHTML)
        case branchURL: return htmlReply(200, branchHTML)
        case "http://first.wifi.olleh.com/starbucks/index_kr.html":
            return htmlReply(200, consentHTML(ssid: "KT_starbucks_Secure", secureId: "DEV123"))
        case "http://first.wifi.olleh.com/starbucks/auth_issue.php":
            return htmlReply(200, #"{"result_cd":"0000"}"#)
        default: throw Failure.unrecognized
        }
    }
    let secureResult = try authenticate(secureOK, entryURL, { true })
    check(secureResult.ok && secureResult.text == "authorized", "authenticate allows KT_starbucks_Secure with secure_id")

    let secureMissing = MockSession { call in
        switch call.url {
        case entryURL: return htmlReply(200, entryHTML)
        case branchURL: return htmlReply(200, branchHTML)
        case "http://first.wifi.olleh.com/starbucks/index_kr.html":
            return htmlReply(200, consentHTML(ssid: "KT_starbucks_Secure", secureId: ""))
        default: throw Failure.unrecognized
        }
    }
    checkThrows("authenticate rejects KT_starbucks_Secure with empty secure_id", {
        _ = try authenticate(secureMissing, entryURL, { true })
    }, verify: isUnrecognized)
    checkEqual(secureMissing.calls.count, 3, "authenticate does not POST auth_issue.php without secure_id")

    // Already authorized (welcomeMark)
    let welcome = MockSession { call in
        switch call.url {
        case entryURL: return htmlReply(200, entryHTML)
        case branchURL: return htmlReply(200, "<script>location.href='http://www.istarbucks.co.kr/util/wireless.do';</script>")
        default: throw Failure.unrecognized
        }
    }
    let welcomeResult = try authenticate(welcome, entryURL, { true })
    check(welcomeResult.ok && welcomeResult.text == "already authorized", "authenticate recognizes welcomeMark")

    // Network error on consent POST returns authorized
    var loggedTraces: [String] = []
    let consentDrop = MockSession(trace: { loggedTraces.append($0) }) { call in
        switch call.url {
        case entryURL: return htmlReply(200, entryHTML)
        case branchURL: return htmlReply(200, branchHTML)
        case "http://first.wifi.olleh.com/starbucks/index_kr.html": return htmlReply(200, consentHTML())
        case "http://first.wifi.olleh.com/starbucks/auth_issue.php": throw Failure.network("reset")
        default: throw Failure.unrecognized
        }
    }
    let dropResult = try authenticate(consentDrop, entryURL, { true })
    check(dropResult.ok && dropResult.text == "authorized", "authenticate returns authorized on consent POST network failure")
    check(loggedTraces.contains("no response to consent request"), "authenticate traces consent POST network failure")

    // Consent rejection
    let rejected = MockSession { call in
        switch call.url {
        case entryURL: return htmlReply(200, entryHTML)
        case branchURL: return htmlReply(200, branchHTML)
        case "http://first.wifi.olleh.com/starbucks/index_kr.html": return htmlReply(200, consentHTML())
        case "http://first.wifi.olleh.com/starbucks/auth_issue.php": return htmlReply(200, #"{"result_cd":"2001"}"#)
        default: throw Failure.unrecognized
        }
    }
    let rejectedResult = try authenticate(rejected, entryURL, { true })
    check(!rejectedResult.ok && rejectedResult.text == "consent rejected (2001)", "authenticate returns consent rejected (2001)")

    // Guard failures
    let entry500 = MockSession { call in
        call.url == entryURL ? htmlReply(500, entryHTML) : htmlReply(200, branchHTML)
    }
    checkThrows("authenticate rejects HTTP 500 on entry", {
        _ = try authenticate(entry500, entryURL, { true })
    }, verify: isUnrecognized)
    checkEqual(entry500.calls.count, 1, "authenticate stops after HTTP 500 on entry")
    let missingLink = MockSession { _ in htmlReply(200, "<html>no link</html>") }
    checkThrows("authenticate rejects missing branchLink", {
        _ = try authenticate(missingLink, entryURL, { true })
    }, verify: isUnrecognized)
    checkEqual(missingLink.calls.count, 1, "authenticate stops when branchLink is missing")
    let branch500 = MockSession { call in
        call.url == entryURL ? htmlReply(200, entryHTML) : htmlReply(500, branchHTML)
    }
    checkThrows("authenticate rejects HTTP 500 on branch", {
        _ = try authenticate(branch500, entryURL, { true })
    }, verify: isUnrecognized)
    checkEqual(branch500.calls.count, 2, "authenticate stops after HTTP 500 on branch")
    let missingForm = MockSession { call in
        call.url == entryURL ? htmlReply(200, entryHTML) : htmlReply(200, "<html>nothing</html>")
    }
    checkThrows("authenticate rejects missing form without welcomeMark", {
        _ = try authenticate(missingForm, entryURL, { true })
    }, verify: isUnrecognized)
    checkEqual(missingForm.calls.count, 2, "authenticate stops when form and welcomeMark are missing")
    let outsidePortal = MockSession { call in
        if call.url == entryURL { return htmlReply(200, entryHTML) }
        if call.url == branchURL { return htmlReply(200, #"<form action="/other/submit.php"></form>"#) }
        return htmlReply(200, consentHTML())
    }
    checkThrows("authenticate rejects form action outside /starbucks/", {
        _ = try authenticate(outsidePortal, entryURL, { true })
    }, verify: isUnrecognized)
    checkEqual(outsidePortal.calls.count, 2, "authenticate stops before POSTing outside /starbucks/")
    let consentPage500 = MockSession { call in
        if call.url == entryURL { return htmlReply(200, entryHTML) }
        if call.url == branchURL { return htmlReply(200, branchHTML) }
        if call.url == "http://first.wifi.olleh.com/starbucks/index_kr.html" { return htmlReply(500, consentHTML()) }
        return htmlReply(200, #"{"result_cd":"0000"}"#)
    }
    checkThrows("authenticate rejects HTTP 500 on consent page", {
        _ = try authenticate(consentPage500, entryURL, { true })
    }, verify: isUnrecognized)
    checkEqual(consentPage500.calls.count, 3, "authenticate stops after HTTP 500 on consent page")
    let otherFirstflag = MockSession { call in
        if call.url == entryURL { return htmlReply(200, entryHTML) }
        if call.url == branchURL { return htmlReply(200, branchHTML) }
        if call.url == "http://first.wifi.olleh.com/starbucks/index_kr.html" { return htmlReply(200, consentHTML(firstflag: "other")) }
        return htmlReply(200, #"{"result_cd":"0000"}"#)
    }
    checkThrows("authenticate rejects non-starbucks firstflag", {
        _ = try authenticate(otherFirstflag, entryURL, { true })
    }, verify: isUnrecognized)
    checkEqual(otherFirstflag.calls.count, 3, "authenticate stops when firstflag is not starbucks")

    // claimed() turning false before each of the 4 requests
    for stopBefore in 0..<4 {
        var checks = 0
        let s = MockSession { call in
            switch call.url {
            case entryURL: return htmlReply(200, entryHTML)
            case branchURL: return htmlReply(200, branchHTML)
            case "http://first.wifi.olleh.com/starbucks/index_kr.html": return htmlReply(200, consentHTML())
            case "http://first.wifi.olleh.com/starbucks/auth_issue.php": return htmlReply(200, #"{"result_cd":"0000"}"#)
            default: throw Failure.unrecognized
            }
        }
        let res = try authenticate(s, entryURL, {
            let allow = checks < stopBefore
            checks += 1
            return allow
        })
        check(!res.ok && res.text == "network changed", "authenticate returns network changed when unclaimed before request \(stopBefore + 1)")
        checkEqual(s.calls.count, stopBefore, "authenticate stops sending requests when unclaimed before request \(stopBefore + 1)")
    }
}

if failed > 0 {
    print("failed \(failed) of \(passed + failed) checks")
    exit(1)
}
print("passed \(passed) checks")
