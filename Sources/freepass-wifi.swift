import Foundation
import SystemConfiguration
import SystemConfiguration.CaptiveNetwork

let probeURL = "http://captive.apple.com/hotspot-detect.html"
let portalHost = "first.wifi.olleh.com"
let portalPath = "/starbucks/"
let branchLink = #"["'](http://first\.wifi\.olleh\.com/webauth/redirection\w*\.php[^"']*)["']"#
let consentPage = "auth_issue.php"
let welcomeMark = "wireless.do"
let ssids = ["KT_starbucks", "KT_starbucks_Secure"]
let serviceName = "freepass-wifi"
let userAgent =
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
    + "(KHTML, like Gecko) Version/18.0 Safari/605.1.15"
let stageKeys = "State:/Network/Interface/[^/]+/CaptiveNetwork"
let claimedStage = "ThirdPartyApp"
let httpTimeout = 8
let maxResponseBytes = 1 << 20
let lookupTimeout = 4.0
let openWait = 30.0
let retryWindow = 10.0
let secretKeys: Set = ["id", "ip", "mac", "ap_mac"]

var store: SCDynamicStore?
var settled = Set<String>()

let usage = """
    usage: freepass-wifi {on,off,status}

      on      start sending the portal consent on each join
      off     stop sending it
      status  show whether it is on
    """

struct Outcome {
    let ok: Bool
    let text: String
}

enum Failure: Error {
    case unrecognized
    case network(String)
}

typealias Fields = [(key: String, value: String)]

func assign(_ fields: inout Fields, _ key: String, _ value: String) {
    if let index = fields.firstIndex(where: { $0.key == key }) {
        fields[index].value = value
    } else {
        fields.append((key, value))
    }
}

func lookup(_ fields: Fields, _ key: String) -> String? {
    fields.first(where: { $0.key == key })?.value
}

func now() -> Double {
    ProcessInfo.processInfo.systemUptime
}

// MARK: Text

func groups(
    _ pattern: String, _ text: String, _ options: NSRegularExpression.Options = []
) -> [[String]] {
    let regex = try! NSRegularExpression(pattern: pattern, options: options)
    let source = text as NSString
    return regex.matches(in: text, range: NSRange(location: 0, length: source.length)).map {
        match in
        (1..<match.numberOfRanges).map {
            let range = match.range(at: $0)
            return range.location == NSNotFound ? "" : source.substring(with: range)
        }
    }
}

func quotePlus(_ text: String) -> String {
    let safe = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-~".utf8)
    return text.utf8.map { byte in
        if safe.contains(byte) { return String(UnicodeScalar(byte)) }
        if byte == UInt8(ascii: " ") { return "+" }
        return String(format: "%%%02X", byte)
    }.joined()
}

func urlencode(_ fields: Fields) -> String {
    fields.map { "\(quotePlus($0.key))=\(quotePlus($0.value))" }.joined(separator: "&")
}

// MARK: Addresses

struct Address {
    var scheme = ""
    var host = ""
    var path = ""
    var query = ""

    init(_ url: String) {
        var rest = Substring(url)
        if let separator = rest.range(of: "://"),
            !rest[..<separator.lowerBound].contains(where: { "/?#".contains($0) })
        {
            scheme = rest[..<separator.lowerBound].lowercased()
            rest = rest[separator.upperBound...]
            let end = rest.firstIndex(where: { "/?#".contains($0) }) ?? rest.endIndex
            host = String(rest[..<end])
            rest = rest[end...]
        }
        if let hash = rest.firstIndex(of: "#") {
            rest = rest[..<hash]
        }
        if let mark = rest.firstIndex(of: "?") {
            query = String(rest[rest.index(after: mark)...])
            rest = rest[..<mark]
        }
        path = String(rest)
    }

    var root: String { "\(scheme)://\(host)" }

    var string: String { root + path + (query.isEmpty ? "" : "?\(query)") }
}

func join(_ base: String, _ reference: String) -> String {
    if !Address(reference).scheme.isEmpty {
        return reference
    }
    let origin = Address(base)
    if reference.hasPrefix("/") {
        return origin.root + reference
    }
    let directory = origin.path.lastIndex(of: "/").map { origin.path[...$0] } ?? "/"
    return origin.root + directory + reference
}

func hasControl(_ text: String) -> Bool {
    text.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F || (0x80...0x9F).contains($0.value) }
}

func inPortal(_ url: String) -> Bool {
    let target = Address(url)
    guard target.scheme == "http", target.host.lowercased() == portalHost,
        target.path.hasPrefix(portalPath), !hasControl(target.path), !hasControl(target.query),
        !target.path.contains("\\")
    else { return false }
    var decoded = target.path
    for _ in 0..<8 {
        guard let next = decoded.removingPercentEncoding else { return false }
        if hasControl(next) || next.contains("\\") || next.split(separator: "/").contains("..") {
            return false
        }
        if next == decoded { return true }
        decoded = next
    }
    return false
}

func masked(_ url: String) -> String {
    var target = Address(url)
    target.query = target.query.split(separator: "&").map { pair in
        let parts = pair.split(separator: "=", maxSplits: 1)
        let key = (parts.first.flatMap { String($0).removingPercentEncoding } ?? String(parts.first ?? "")).lowercased()
        return parts.count == 2 && secretKeys.contains(key) ? "\(parts[0])=<masked>" : String(pair)
    }.joined(separator: "&")
    return target.string
}

// MARK: HTTP

func systemFailure(_ code: Int32 = errno) -> Failure {
    .network(String(cString: strerror(code)))
}

func resolve(_ host: String) throws -> in_addr {
    final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<in_addr, Failure>?

        func store(_ value: Result<in_addr, Failure>) {
            lock.lock()
            result = value
            lock.unlock()
        }

        func load() -> Result<in_addr, Failure>? {
            lock.lock()
            defer { lock.unlock() }
            return result
        }
    }
    let box = Box()
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var found: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, nil, &hints, &found)
        if status == 0, let found {
            if let address = found.pointee.ai_addr {
                box.store(.success(
                    address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }))
            } else {
                box.store(.failure(.network("no address for \(host)")))
            }
            freeaddrinfo(found)
        } else {
            box.store(.failure(
                status == EAI_SYSTEM ? systemFailure() : .network(String(cString: gai_strerror(status)))))
        }
        done.signal()
    }
    guard done.wait(timeout: .now() + lookupTimeout) == .success, let result = box.load() else {
        throw Failure.network("lookup timed out for \(host)")
    }
    return try result.get()
}

func connectBound(_ host: String, _ ifindex: UInt32) throws -> Int32 {
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = in_port_t(80).bigEndian
    address.sin_addr = try resolve(host)
    let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard socket >= 0 else { throw systemFailure() }
    do {
        var index = ifindex
        var on: Int32 = 1
        var timeout = timeval(tv_sec: httpTimeout, tv_usec: 0)
        guard
            setsockopt(socket, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size)) == 0,
            setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0,
            setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
            setsockopt(socket, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0
        else { throw systemFailure() }
        let flags = fcntl(socket, F_GETFL)
        guard flags >= 0, fcntl(socket, F_SETFL, flags | O_NONBLOCK) == 0 else { throw systemFailure() }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connected != 0 {
            guard errno == EINPROGRESS || errno == EINTR else { throw systemFailure() }
            let deadline = now() + Double(httpTimeout)
            while true {
                let ms = (deadline - now()) * 1000
                guard ms > 0 else { throw Failure.network("timed out") }
                let remaining = Int32(ceil(ms))
                var pending = pollfd(fd: socket, events: Int16(POLLOUT), revents: 0)
                let ready = poll(&pending, 1, remaining)
                if ready < 0 && errno == EINTR { continue }
                guard ready > 0 else { throw ready == 0 ? Failure.network("timed out") : systemFailure() }
                break
            }
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(socket, SOL_SOCKET, SO_ERROR, &error, &length) == 0 else { throw systemFailure() }
            guard error == 0 else { throw systemFailure(error) }
        }
        guard fcntl(socket, F_SETFL, flags) == 0 else { throw systemFailure() }
        return socket
    } catch {
        close(socket)
        throw error
    }
}

func sendAll(_ socket: Int32, _ data: Data) throws {
    var offset = 0
    while offset < data.count {
        let sent = data.withUnsafeBytes { Darwin.send(socket, $0.baseAddress! + offset, data.count - offset, 0) }
        if sent < 0 {
            if errno == EINTR { continue }
            throw systemFailure()
        }
        guard sent > 0 else { throw Failure.network("connection closed") }
        offset += sent
    }
}

struct Response {
    var status = 0
    var headers: Fields = []
    var body = Data()

    func header(_ name: String) -> [String] {
        headers.filter { $0.key.lowercased() == name.lowercased() }.map { $0.value }
    }

    var text: String { String(decoding: body, as: UTF8.self) }
}

func receive(_ socket: Int32) throws -> Response {
    var buffer = Data()
    var offset = 0
    var totalBytes = 0
    var closed = false
    var response = Response()
    let deadline = now() + Double(httpTimeout)

    func compact() {
        if offset == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            offset = 0
        } else if offset >= 65536 {
            buffer.removeSubrange(..<offset)
            offset = 0
        }
    }

    func fill() throws {
        if now() >= deadline {
            throw Failure.network("timed out")
        }
        var chunk = [UInt8](repeating: 0, count: 65536)
        var count = 0
        repeat {
            count = recv(socket, &chunk, chunk.count, 0)
        } while count < 0 && errno == EINTR
        if count < 0 {
            throw errno == EAGAIN ? Failure.network("timed out") : systemFailure()
        }
        closed = count == 0
        totalBytes += count
        if totalBytes > maxResponseBytes {
            throw Failure.network("response too large")
        }
        buffer.append(contentsOf: chunk[..<count])
    }

    func take(through marker: Data) throws -> Data {
        while true {
            if let range = buffer.range(of: marker, in: offset..<buffer.count) {
                let taken = Data(buffer[offset..<range.lowerBound])
                offset = range.upperBound
                compact()
                return taken
            }
            if closed { throw Failure.network("IncompleteRead") }
            try fill()
        }
    }

    func take(count: Int) throws -> Data {
        while buffer.count - offset < count {
            if closed { throw Failure.network("IncompleteRead") }
            try fill()
        }
        let taken = Data(buffer[offset..<(offset + count)])
        offset += count
        compact()
        return taken
    }

    func line() throws -> String {
        var raw = try take(through: Data("\n".utf8))
        if raw.last == UInt8(ascii: "\r") {
            raw.removeLast()
        }
        if raw.contains(UInt8(ascii: "\r")) {
            throw Failure.network("ambiguous framing")
        }
        return String(decoding: raw, as: UTF8.self)
    }

    let statusLine = try line().split(separator: " ", maxSplits: 2)
    guard statusLine.count >= 2,
        statusLine[0] == "HTTP/1.1" || statusLine[0] == "HTTP/1.0",
        statusLine[1].count == 3,
        statusLine[1].allSatisfy({ $0.isASCII && $0.isNumber }),
        let status = Int(statusLine[1]),
        (100...599).contains(status)
    else {
        throw Failure.network("BadStatusLine")
    }
    response.status = status
    while true {
        let header = try line()
        if header.isEmpty { break }
        guard let colon = header.firstIndex(of: ":") else { continue }
        let name = String(header[..<colon])
        guard !name.isEmpty, name.unicodeScalars.allSatisfy({ (0x21...0x7E).contains($0.value) }) else {
            throw Failure.network("BadHeader")
        }
        response.headers.append(
            (name, header[header.index(after: colon)...].trimmingCharacters(in: .whitespaces)))
    }
    if (100...199).contains(response.status) || response.status == 204 || response.status == 304 {
        return response
    }
    let transferEncodings = response.header("Transfer-Encoding")
    let contentLengths = response.header("Content-Length")
    if !transferEncodings.isEmpty && !contentLengths.isEmpty {
        throw Failure.network("ambiguous framing")
    }
    if (300...399).contains(response.status),
        transferEncodings.isEmpty, contentLengths.isEmpty,
        !response.header("Location").isEmpty
    {
        return response
    }
    if !transferEncodings.isEmpty {
        let codings = transferEncodings
            .flatMap { $0.split(separator: ",", omittingEmptySubsequences: false) }
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        guard codings == ["chunked"] else {
            throw Failure.network("ambiguous framing")
        }
        while true {
            let field = try line().split(separator: ";", omittingEmptySubsequences: false).first ?? ""
            let hex = field.trimmingCharacters(in: .whitespaces)
            guard !hex.isEmpty, hex.allSatisfy({ $0.isASCII && $0.isHexDigit }),
                let size = Int(hex, radix: 16), size >= 0
            else {
                throw Failure.network("IncompleteRead")
            }
            if size == 0 {
                while !(try line()).isEmpty {}
                break
            }
            if size > maxResponseBytes || response.body.count > maxResponseBytes - size {
                throw Failure.network("response too large")
            }
            response.body.append(try take(count: size))
            guard try line().isEmpty else {
                throw Failure.network("IncompleteRead")
            }
        }
    } else if !contentLengths.isEmpty {
        let parsed = contentLengths.flatMap { $0.split(separator: ",", omittingEmptySubsequences: false) }
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let first = parsed.first, !first.isEmpty,
            parsed.allSatisfy({ $0 == first && $0.allSatisfy({ $0.isASCII && $0.isNumber }) }),
            let length = Int(first)
        else {
            throw Failure.network("ambiguous framing")
        }
        if length > maxResponseBytes {
            throw Failure.network("response too large")
        }
        response.body = try take(count: length)
    } else {
        while !closed { try fill() }
        response.body = Data(buffer[offset...])
    }
    return response
}

func validCookieName(_ name: String) -> Bool {
    !name.isEmpty && !name.unicodeScalars.contains {
        $0.value <= 0x20 || $0.value >= 0x7F || $0 == ";" || $0 == "="
    }
}

func storeCookies(_ cookies: inout Fields, from response: Response) {
    func set(_ key: String, _ value: String) {
        guard validCookieName(key), !hasControl(value), !value.contains(";") else { return }
        let existing = lookup(cookies, key)
        if cookies.count >= 64 && existing == nil { return }
        let previous = existing.map { key.utf8.count + $0.utf8.count } ?? 0
        let total = cookies.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count } - previous
        if total + key.utf8.count + value.utf8.count > 16384 { return }
        assign(&cookies, key, value)
    }
    for line in response.header("Set-Cookie") {
        let pair = line.split(separator: ";", omittingEmptySubsequences: false)[0]
        let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        let key = parts[0].trimmingCharacters(in: .whitespaces)
        let value = parts.count == 2 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
        set(key, value)
    }
    for pair in groups(#"document\.cookie\s*=\s*"([^=;"]+)=([^;"]*)"#, response.text) {
        set(pair[0].trimmingCharacters(in: .whitespaces), pair[1].trimmingCharacters(in: .whitespaces))
    }
}

final class Session {
    let ifindex: UInt32
    let trace: (String) -> Void
    var cookies: Fields = []
    var count = 0

    init(_ ifindex: UInt32, trace: @escaping (String) -> Void = { _ in }) {
        self.ifindex = ifindex
        self.trace = trace
    }

    func request(
        _ url: String, data: Fields? = nil, referer: String? = nil, scripted: Bool = false
    ) throws -> Response {
        let target = Address(url)
        let path = (target.path.isEmpty ? "/" : target.path) + (target.query.isEmpty ? "" : "?\(target.query)")
        guard target.scheme == "http", !target.host.isEmpty,
            !hasControl(target.host), !target.host.contains(" "),
            !hasControl(path), !path.contains(" "),
            referer.map({ !hasControl($0) }) ?? true,
            data == nil || inPortal(url)
        else { throw Failure.unrecognized }
        let onPortal = target.host.lowercased() == portalHost
        var headers: Fields = [
            ("User-Agent", userAgent),
            ("Accept-Language", "ko-KR,ko;q=0.9"),
            ("Connection", "close"),
        ]
        if let referer {
            headers.append(("Referer", referer))
        }
        if onPortal && !cookies.isEmpty {
            headers.append(("Cookie", cookies.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")))
        }
        if data != nil {
            headers.append(("Content-Type", "application/x-www-form-urlencoded"))
        }
        if scripted {
            assign(&headers, "Content-Type", "application/x-www-form-urlencoded; charset=UTF-8")
            headers.append(("Origin", target.root))
            headers.append(("X-Requested-With", "XMLHttpRequest"))
            headers.append(("Accept", "*/*"))
        }
        let method = data == nil ? "GET" : "POST"
        let body = data.map(urlencode)
        var lines = [
            "\(method) \(path) HTTP/1.1",
            "Host: \(target.host)",
            "Accept-Encoding: identity",
        ]
        if let body {
            lines.append("Content-Length: \(body.utf8.count)")
        }
        lines += headers.map { "\($0.key): \($0.value)" }
        let message = lines.joined(separator: "\r\n") + "\r\n\r\n" + (body ?? "")
        let socket = try connectBound(target.host, ifindex)
        defer { close(socket) }
        try sendAll(socket, Data(message.utf8))
        let response = try receive(socket)
        if onPortal {
            storeCookies(&cookies, from: response)
        }
        count += 1
        trace(
            String(format: "%02d", count)
                + " \(method) \(masked(url)) -> \(response.status) \(response.body.count)B")
        return response
    }
}

// MARK: Portal

func matchFirst(_ regex: NSRegularExpression, _ text: String) -> String? {
    let source = text as NSString
    guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: source.length)),
        match.numberOfRanges > 1
    else { return nil }
    let range = match.range(at: 1)
    return range.location == NSNotFound ? "" : source.substring(with: range)
}

func hiddenForm(_ text: String) -> (action: String, fields: Fields)? {
    guard var nextClose = text.range(of: "</form>", options: .caseInsensitive) else {
        return nil
    }
    let actionRegex = try! NSRegularExpression(pattern: #"(?:^|\s)action="([^"]*)""#, options: .caseInsensitive)
    let nameRegex = try! NSRegularExpression(pattern: #"(?:^|\s)name="([^"]+)""#, options: .caseInsensitive)
    let valueRegex = try! NSRegularExpression(pattern: #"(?:^|\s)value="([^"]*)""#, options: .caseInsensitive)
    var cursor = text.startIndex
    while let openRange = text.range(of: "<form", options: .caseInsensitive, range: cursor..<text.endIndex) {
        let after = openRange.upperBound
        if after < text.endIndex {
            let next = text[after]
            if next.isLetter || next.isNumber || next == "_" || next == "-" {
                cursor = after
                continue
            }
        }
        guard let tagEnd = text.range(of: ">", range: after..<text.endIndex) else {
            break
        }
        let bodyStart = tagEnd.upperBound
        cursor = bodyStart
        if bodyStart > nextClose.lowerBound {
            guard let found = text.range(of: "</form>", options: .caseInsensitive, range: bodyStart..<text.endIndex) else {
                break
            }
            nextClose = found
        }
        let attributes = String(text[after..<tagEnd.lowerBound])
        guard !attributes.isEmpty, let action = matchFirst(actionRegex, attributes) else {
            continue
        }
        let body = String(text[bodyStart..<nextClose.lowerBound])
        var fields: Fields = []
        var inputCursor = body.startIndex
        while let inputOpen = body.range(of: "<input", options: .caseInsensitive, range: inputCursor..<body.endIndex) {
            let inputAfter = inputOpen.upperBound
            if inputAfter < body.endIndex {
                let next = body[inputAfter]
                if next.isLetter || next.isNumber || next == "_" || next == "-" {
                    inputCursor = inputAfter
                    continue
                }
            }
            guard let inputEnd = body.range(of: ">", range: inputAfter..<body.endIndex) else {
                break
            }
            inputCursor = inputEnd.upperBound
            let tag = String(body[inputAfter..<inputEnd.lowerBound])
            if let name = matchFirst(nameRegex, tag), let value = matchFirst(valueRegex, tag) {
                assign(&fields, name, value)
            }
        }
        return (action, fields)
    }
    return nil
}

func consentFields(_ text: String) throws -> Fields {
    guard let block = groups(#"data:\s*\{([^{}]*)\}\s*,\s*url:"#, text).first else {
        throw Failure.unrecognized
    }
    var fields: Fields = []
    for pair in groups(#"'(\w+)'\s*:\s*([^,\n]+)"#, block[0]) {
        let value = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
        if value == "device" {
            assign(&fields, pair[0], "pc")
        } else if value.count > 1, let quote = value.first, value.last == quote, "\"'".contains(quote),
            !value.dropFirst().dropLast().contains(quote)
        {
            assign(&fields, pair[0], String(value.dropFirst().dropLast()))
        } else {
            throw Failure.unrecognized
        }
    }
    return fields
}

func online(_ reply: Response) -> Bool {
    reply.status == 200 && reply.text.contains("Success")
}

func authenticate(_ session: Session, _ entry: String) throws -> Outcome {
    let entryPage = try session.request(entry).text
    guard let branch = groups(branchLink, entryPage).first?[0] else {
        throw Failure.unrecognized
    }
    let text = try session.request(branch, referer: entry).text
    guard let form = hiddenForm(text) else {
        if text.contains(welcomeMark) {
            return Outcome(ok: true, text: "already authorized")
        }
        throw Failure.unrecognized
    }
    let page = join(branch, form.action)
    let consent = try consentFields(try session.request(page, data: form.fields, referer: branch).text)
    guard lookup(consent, "firstflag") == "starbucks" else { throw Failure.unrecognized }
    if (lookup(consent, "ssid") ?? "").lowercased().contains("secure") && (lookup(consent, "secure_id") ?? "").isEmpty {
        throw Failure.unrecognized
    }
    let sent = Outcome(ok: true, text: "authorized")
    let reply: Response
    do {
        reply = try session.request(join(page, consentPage), data: consent, referer: page, scripted: true)
    } catch Failure.network {
        session.trace("no response to consent request")
        return sent
    }
    let code = groups(#""result_cd"\s*:\s*"(\w+)""#, reply.text).first?[0] ?? "unreadable"
    if code != "0000" {
        return Outcome(ok: false, text: "consent rejected (\(code))")
    }
    return sent
}

func probeOnline(_ ifindex: UInt32) -> Bool {
    (try? online(Session(ifindex).request(probeURL))) ?? false
}

func awaitOpen(_ ifindex: UInt32, _ claimed: () -> Bool) -> Double? {
    let started = now()
    while now() - started < openWait && claimed() {
        if probeOnline(ifindex) {
            return now() - started
        }
        Thread.sleep(forTimeInterval: 0.5)
    }
    return nil
}

func process(_ ifindex: UInt32, _ trace: @escaping (String) -> Void, _ claimed: () -> Bool) throws -> Outcome {
    let session = Session(ifindex, trace: trace)
    let reply = try session.request(probeURL)
    if online(reply) {
        return Outcome(ok: true, text: "already online")
    }
    guard let location = reply.header("Location").first else { throw Failure.unrecognized }
    let outcome = try authenticate(session, join(probeURL, location))
    if !outcome.ok {
        return outcome
    }
    guard let waited = awaitOpen(ifindex, claimed) else {
        if !claimed() {
            return Outcome(ok: false, text: "network changed")
        }
        return Outcome(ok: false, text: "authorized but still offline")
    }
    trace(String(format: "online after %.1fs", waited))
    return outcome
}

// MARK: Service

let stampFormat: DateFormatter = {
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX")
    format.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return format
}()

func log(_ line: String) {
    print("\(stampFormat.string(from: Date())) \(line)")
    fflush(stdout)
}

func handle(_ interface: String, _ claimed: () -> Bool) -> Bool {
    let started = now()
    let ifindex = if_nametoindex(interface)
    guard ifindex != 0 else { return false }
    var trace: [String] = []
    var outcome: Outcome
    while true {
        trace = []
        do {
            outcome = try process(ifindex, { trace.append($0) }, claimed)
        } catch Failure.network(let reason) {
            trace.append("failed: \(reason)")
            outcome = Outcome(ok: false, text: "network unreachable")
            if claimed() && now() - started < retryWindow {
                Thread.sleep(forTimeInterval: 1)
                continue
            }
        } catch {
            outcome = Outcome(ok: false, text: "unrecognized portal")
        }
        break
    }
    for line in trace {
        log("  \(line)")
    }
    log(outcome.text + String(format: " (%.1fs)", now() - started))
    if !claimed() {
        return false
    }
    if !outcome.ok && !probeOnline(ifindex) {
        _ = execute("/usr/bin/open", [probeURL])
        log("opened portal in browser")
        return true
    }
    if !outcome.ok {
        log("online anyway")
    }
    _ = CNMarkPortalOnline(interface as CFString)
    return true
}

@MainActor
func stages() -> [String: String] {
    guard let store,
        let values = SCDynamicStoreCopyMultiple(store, nil, [stageKeys] as CFArray) as? [String: Any]
    else { return [:] }
    var result: [String: String] = [:]
    for (key, value) in values {
        let parts = key.components(separatedBy: "/")
        if parts.count > 3, let stage = (value as? [String: Any])?["Stage"] as? String {
            result[parts[3]] = stage
        }
    }
    return result
}

@MainActor
func react() {
    let waiting = Set(stages().filter { $0.value == claimedStage }.keys)
    settled.formIntersection(waiting)
    for interface in waiting.subtracting(settled) {
        if handle(interface, { stages()[interface] == claimedStage }) {
            settled.insert(interface)
        }
    }
}

func execute(_ path: String, _ arguments: [String]) -> (ok: Bool, output: Data) {
    let child = Process()
    let output = Pipe()
    child.executableURL = URL(fileURLWithPath: path)
    child.arguments = arguments
    child.standardOutput = output
    child.standardError = FileHandle.nullDevice
    guard (try? child.run()) != nil else { return (false, Data()) }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    child.waitUntilExit()
    return (child.terminationStatus == 0, data)
}

func brewService(_ arguments: String...) -> (ok: Bool, output: Data) {
    execute("/usr/bin/env", ["brew", "services"] + arguments)
}

func fail(_ message: String) -> Int32 {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    return 1
}

func report() -> Int32 {
    let result = brewService("info", serviceName, "--json")
    guard result.ok,
        let services = try? JSONSerialization.jsonObject(with: result.output) as? [[String: Any]],
        let service = services.first
    else { return fail("cannot read service status") }
    if service["running"] as? Bool == true {
        print("freepass-wifi is on")
    } else if service["loaded"] as? Bool == true {
        print("freepass-wifi is on but not running")
    } else {
        print("freepass-wifi is off")
    }
    return 0
}

func commandOn() -> Int32 {
    brewService("restart", serviceName).ok ? report() : fail("cannot start service")
}

func commandOff() -> Int32 {
    brewService("stop", serviceName).ok ? report() : fail("cannot stop service")
}

@MainActor
func commandRun() -> Int32 {
    guard let created = SCDynamicStoreCreate(
            nil, serviceName as CFString, { _, _, _ in MainActor.assumeIsolated { react() } }, nil),
        SCDynamicStoreSetNotificationKeys(created, nil, [stageKeys] as CFArray),
        SCDynamicStoreSetDispatchQueue(created, .main)
    else {
        log("cannot watch captive network stage")
        return 1
    }
    store = created
    if !CNSetSupportedSSIDs(ssids as CFArray) {
        log("cannot claim SSIDs")
    }
    log("started")
    react()
    dispatchMain()
}

#if !TESTING
switch Array(CommandLine.arguments.dropFirst()) {
case ["on"]: exit(commandOn())
case ["off"]: exit(commandOff())
case ["status"]: exit(report())
case ["run"]: exit(MainActor.assumeIsolated { commandRun() })
case ["-h"], ["--help"]: print(usage)
default:
    FileHandle.standardError.write(Data((usage + "\n").utf8))
    exit(2)
}
#endif
