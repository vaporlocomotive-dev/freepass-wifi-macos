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
    try receive(feed(Data(text.utf8)))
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

// MARK: Masking

check(
    masked("http://first.wifi.olleh.com/starbucks/x?ID=abc&ssid=KT").contains("ID=<masked>"),
    "masked hides ID")
check(
    masked("http://first.wifi.olleh.com/starbucks/x?ID=abc&ssid=KT").contains("ssid=KT"),
    "masked keeps other keys")

// MARK: Portal match

check(inPortal("http://first.wifi.olleh.com/starbucks/auth_issue.php"), "inPortal accepts the portal")
check(!inPortal("http://first.wifi.olleh.com/other/"), "inPortal rejects another path")
check(!inPortal("https://first.wifi.olleh.com/starbucks/"), "inPortal rejects https")
check(!inPortal("http://first.wifi.olleh.com.evil.test/starbucks/"), "inPortal rejects a suffix host")

if failed > 0 {
    print("failed \(failed) of \(passed + failed) checks")
    exit(1)
}
print("passed \(passed) checks")