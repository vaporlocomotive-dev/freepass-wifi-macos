import Darwin
import Foundation

var passed = 0
var failed = 0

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

// Writes the bytes on a socketpair peer, then closes it, on another thread.
func feed(_ bytes: Data) throws -> Int32 {
    var fds: [Int32] = [0, 0]
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
        fatalError("socketpair failed: \(errno)")
    }
    Thread.detachNewThread {
        var on: Int32 = 1
        _ = setsockopt(fds[1], SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var offset = 0
        while offset < bytes.count {
            let sent = bytes.withUnsafeBytes {
                Darwin.send(fds[1], $0.baseAddress! + offset, bytes.count - offset, 0)
            }
            if sent <= 0 { break }
            offset += sent
        }
        close(fds[1])
    }
    return fds[0]
}

func receiveFeed(_ text: String) throws -> Response {
    let fd = try feed(Data(text.utf8))
    defer { close(fd) }
    return try receive(fd)
}

// MARK: Receive size cap

do {
    let reply = try receiveFeed("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello")
    checkEqual(reply.status, 200, "receive reads a small Content-Length body")
    checkEqual(reply.text, "hello", "receive returns the small body")
}

do {
    _ = try receiveFeed(
        "HTTP/1.1 200 OK\r\nContent-Length: 2000000\r\n\r\n"
            + String(repeating: "a", count: 2_000_000))
    failed += 1
    print("FAIL: oversized Content-Length body was accepted")
} catch let Failure.network(reason) where reason == "response too large" {
    passed += 1
} catch {
    failed += 1
    print("FAIL: oversized body threw \(error)")
}

do {
    _ = try receiveFeed(
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
            + String(repeating: "f\r\n" + String(repeating: "a", count: 15) + "\r\n", count: 100_000)
            + "0\r\n\r\n")
    failed += 1
    print("FAIL: oversized chunked body was accepted")
} catch let Failure.network(reason) where reason == "response too large" {
    passed += 1
} catch {
    failed += 1
    print("FAIL: oversized chunked body threw \(error)")
}

do {
    _ = try receiveFeed("HTTP/1.1 200 OK\r\n" + String(repeating: "X", count: 2_000_000) + "\r\n\r\n")
    failed += 1
    print("FAIL: giant header line was accepted")
} catch let Failure.network(reason) where reason == "response too large" {
    passed += 1
} catch {
    failed += 1
    print("FAIL: giant header line threw \(error)")
}

do {
    let headerLine = "X-Pad: " + String(repeating: "A", count: 16_000) + "\r\n"
    _ = try receiveFeed(
        "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n"
            + String(repeating: headerLine, count: 100) + "\r\n")
    failed += 1
    print("FAIL: header flood exceeding 1MB was accepted")
} catch let Failure.network(reason) where reason == "response too large" {
    passed += 1
} catch {
    failed += 1
    print("FAIL: header flood threw \(error)")
}

do {
    _ = try receiveFeed(
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n3\r\nabc\r\n0\r\n\r\n")
    failed += 1
    print("FAIL: ambiguous TE+CL response was accepted")
} catch let Failure.network(reason) where reason == "ambiguous framing" {
    passed += 1
} catch {
    failed += 1
    print("FAIL: ambiguous TE+CL threw \(error)")
}

do {
    _ = try receiveFeed(
        "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nContent-Length: 10\r\n\r\nhello")
    failed += 1
    print("FAIL: conflicting Content-Length headers were accepted")
} catch let Failure.network(reason) where reason == "ambiguous framing" {
    passed += 1
} catch {
    failed += 1
    print("FAIL: conflicting Content-Length threw \(error)")
}

do {
    let reply = try receiveFeed(
        "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nContent-Length: 5\r\n\r\nhello")
    checkEqual(reply.text, "hello", "receive accepts matching duplicate Content-Length")
}

do {
    _ = try receiveFeed("HTTP/1.1 200 OK\r\nContent-Length: -5\r\n\r\nhello")
    failed += 1
    print("FAIL: negative Content-Length was accepted")
} catch let Failure.network(reason) where reason == "ambiguous framing" {
    passed += 1
} catch {
    failed += 1
    print("FAIL: negative Content-Length threw \(error)")
}

do {
    _ = try receiveFeed("HTTP/1.1 200 OK\r\nContent-Length: 9999999\r\n\r\nhi")
    failed += 1
    print("FAIL: oversized declared Content-Length was accepted")
} catch let Failure.network(reason) where reason == "response too large" {
    passed += 1
} catch {
    failed += 1
    print("FAIL: oversized declared Content-Length threw \(error)")
}

do {
    _ = try receiveFeed("HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip\r\n\r\nhello")
    failed += 1
    print("FAIL: non-chunked Transfer-Encoding was accepted")
} catch let Failure.network(reason) where reason == "ambiguous framing" {
    passed += 1
} catch {
    failed += 1
    print("FAIL: non-chunked Transfer-Encoding threw \(error)")
}

do {
    _ = try receiveFeed("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabcGARBAGE\r\n0\r\n\r\n")
    failed += 1
    print("FAIL: malformed chunk terminator was accepted")
} catch let Failure.network(reason) where reason == "IncompleteRead" {
    passed += 1
} catch {
    failed += 1
    print("FAIL: malformed chunk terminator threw \(error)")
}

do {
    _ = try receiveFeed("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1000000\r\nhi")
    failed += 1
    print("FAIL: oversized declared chunk size was accepted")
} catch let Failure.network(reason) where reason == "response too large" {
    passed += 1
} catch {
    failed += 1
    print("FAIL: oversized declared chunk size threw \(error)")
}

do {
    let reply = try receiveFeed("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n")
    checkEqual(reply.text, "abcde", "receive decodes valid chunked response")
}

// MARK: Form parsing

do {
    let sample = """
        <format></format>
        <form id="f" action="/starbucks/index_kr.html">
          <input type="hidden" name="firstflag" value="starbucks">
          <input value="sample" name="ip">
        </form>
        """
    let parsed = hiddenForm(sample)
    checkEqual(parsed?.action, "/starbucks/index_kr.html", "hiddenForm reads action")
    checkEqual(lookup(parsed?.fields ?? [], "firstflag"), "starbucks", "hiddenForm reads name before value")
    checkEqual(lookup(parsed?.fields ?? [], "ip"), "sample", "hiddenForm reads value before name")
}

do {
    check(hiddenForm("<form action=\"/starbucks/x\"><input data-name=\"a\" value=\"1\"></form>")?.fields.isEmpty == true, "hiddenForm ignores data-name")
    check(hiddenForm("<form data-action=\"/starbucks/x\"></form>") == nil, "hiddenForm ignores data-action")
    let start = ProcessInfo.processInfo.systemUptime
    check(hiddenForm(String(repeating: "<form>", count: 5_000)) == nil, "hiddenForm rejects unclosed forms")
    check(hiddenForm(String(repeating: "<form>", count: 5_000) + "</form>") == nil, "hiddenForm skips actionless forms linearly")
    check(hiddenForm(String(repeating: "<form ", count: 5_000)) == nil, "hiddenForm handles unterminated tags")
    check(
        hiddenForm("<form action=\"/starbucks/x\">" + String(repeating: "<input ", count: 5_000) + "</form>")?.fields.isEmpty == true,
        "hiddenForm handles unterminated input tags")
    let elapsed = ProcessInfo.processInfo.systemUptime - start
    check(elapsed < 1.0, "hiddenForm finishes adversarial inputs quickly (\(elapsed)s)")
}

// MARK: Consent fields

do {
    let sample = """
        $.ajax({
            type: 'POST',
            data: {
                'firstflag': 'starbucks',
                'devicecode': device,
                'ssid': 'kt_starbucks'
            },
            url: 'auth_issue.php'
        });
        """
    let parsed = try consentFields(sample)
    checkEqual(lookup(parsed, "firstflag"), "starbucks", "consentFields reads quoted string")
    checkEqual(lookup(parsed, "devicecode"), "pc", "consentFields maps device to pc")
    checkEqual(lookup(parsed, "ssid"), "kt_starbucks", "consentFields reads ssid")

    let start = ProcessInfo.processInfo.systemUptime
    let adversarial = String(repeating: "data:{", count: 5_000)
    do {
        _ = try consentFields(adversarial)
        failed += 1
        print("FAIL: adversarial consentFields input was accepted")
    } catch Failure.unrecognized {
        passed += 1
    }
    let elapsed = ProcessInfo.processInfo.systemUptime - start
    check(elapsed < 1.0, "consentFields rejects adversarial input quickly (\(elapsed)s)")
}

// MARK: Request header injection guard

do {
    let session = Session(0)
    for badURL in [
        "http://first.wifi.olleh.com/starbucks/x\r\nInjected: 1",
        "http://first.wifi.olleh.com/starbucks/x HTTP/1.1",
        "http://first.wifi.olleh.com\r\nEvil: 1/starbucks/",
    ] {
        do {
            _ = try session.request(badURL)
            failed += 1
            print("FAIL: bad URL was accepted: \(badURL.debugDescription)")
        } catch Failure.unrecognized {
            passed += 1
        } catch {
            failed += 1
            print("FAIL: bad URL threw \(error)")
        }
    }
    do {
        _ = try session.request("http://first.wifi.olleh.com/starbucks/", referer: "http://a\r\nX: 1")
        failed += 1
        print("FAIL: CRLF referer was accepted")
    } catch Failure.unrecognized {
        passed += 1
    } catch {
        failed += 1
        print("FAIL: CRLF referer threw \(error)")
    }
}

// MARK: Masking

check(
    masked("http://first.wifi.olleh.com/starbucks/x?ID=abc&ssid=KT").contains("ID=<masked>"),
    "masked hides ID")
check(
    masked("http://first.wifi.olleh.com/starbucks/x?id=abc&MAC=aa:bb&ssid=KT").contains("id=<masked>")
        && masked("http://first.wifi.olleh.com/starbucks/x?id=abc&MAC=aa:bb&ssid=KT").contains("MAC=<masked>"),
    "masked hides secret keys case-insensitively")
check(
    masked("http://first.wifi.olleh.com/starbucks/x?ID=abc&ssid=KT").contains("ssid=KT"),
    "masked keeps other keys")

// MARK: Portal match

check(inPortal("http://first.wifi.olleh.com/starbucks/auth_issue.php"), "inPortal accepts the portal")
check(!inPortal("http://first.wifi.olleh.com/other/"), "inPortal rejects another path")
check(!inPortal("http://first.wifi.olleh.com/starbucks/../other/"), "inPortal rejects dot-dot path traversal")
check(!inPortal("http://first.wifi.olleh.com/starbucks/%2e%2e/other/"), "inPortal rejects percent-encoded traversal")
check(!inPortal("http://first.wifi.olleh.com/starbucks\\evil"), "inPortal rejects backslash")
check(!inPortal("http://first.wifi.olleh.com/starbucks/x\r\nY: 1"), "inPortal rejects control characters")
check(!inPortal("https://first.wifi.olleh.com/starbucks/"), "inPortal rejects https")
check(!inPortal("http://first.wifi.olleh.com.evil.test/starbucks/"), "inPortal rejects a suffix host")

if failed > 0 {
    print("failed \(failed) of \(passed + failed) checks")
    exit(1)
}
print("passed \(passed) checks")