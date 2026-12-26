import Foundation
import SystemConfiguration
import SystemConfiguration.CaptiveNetwork
import dnssd

let probeURL = "http://captive.apple.com/hotspot-detect.html"
let portalHost = "first.wifi.olleh.com"
let portalPath = "/starbucks/"
let branchLink = #"["'](http://first\.wifi\.olleh\.com/webauth/redirection[A-Za-z0-9_]*\.php(?:\?[^"'#\s\x00-\x1f\x7f]*)?)["']"#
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
let lookupTimeout = 4.0
let openWait = 30.0
let retryWindow = 10.0
let maxHeaderBytes = 65_536
let maxBodyBytes = 1_048_576
let maxCookies = 64
let maxCookieBytes = 16_384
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

func assign(_ fields: inout Fields, _ index: inout [String: Int], _ key: String, _ value: String) {
    if let pos = index[key] {
        fields[pos].value = value
    } else {
        index[key] = fields.count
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

func hasUnsafeURLChars(_ text: String) -> Bool {
    text.utf8.contains { $0 <= 0x20 || $0 == 0x7F }
}

func hasUnsafeCookieNameChars(_ text: String) -> Bool {
    text.utf8.contains { $0 <= 0x20 || $0 == 0x7F || $0 == UInt8(ascii: "=") || $0 == UInt8(ascii: ";") }
}

func hasUnsafeCookieValueChars(_ text: String) -> Bool {
    text.utf8.contains { $0 < 0x20 || $0 == 0x7F || $0 == UInt8(ascii: ";") }
}

func join(_ base: String, _ reference: String) -> String {
    if !Address(reference).scheme.isEmpty {
        return reference
    }
    let origin = Address(base)
    if reference.isEmpty {
        return origin.root + origin.path
    }
    if reference.hasPrefix("?") {
        return origin.root + origin.path + reference
    }
    if reference.hasPrefix("//") {
        return origin.scheme + ":" + reference
    }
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
    guard !hasUnsafeURLChars(url), !url.contains("\\") else { return false }
    let target = Address(url)
    guard target.scheme == "http", target.host.lowercased() == portalHost,
        target.path.hasPrefix(portalPath), !hasControl(target.path), !hasControl(target.query),
        !target.path.contains("//")
    else { return false }
    var decoded = target.path
    for _ in 0..<8 {
        guard let next = decoded.removingPercentEncoding else { return false }
        if hasControl(next) || next.contains("\\") || next.contains("//")
            || next.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
        {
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
        guard parts.count == 2 else { return String(pair) }
        let rawKey = String(parts[0])
        let key = (rawKey.removingPercentEncoding ?? rawKey).lowercased()
        return secretKeys.contains(key) ? "\(rawKey)=<masked>" : String(pair)
    }.joined(separator: "&")
    return target.string
}

// MARK: HTTP

func systemFailure(_ code: Int32 = errno) -> Failure {
    .network(String(cString: strerror(code)))
}

func waitSocket(_ socket: Int32, _ events: Int16, deadline: Double) throws {
    while true {
        let remaining = deadline - now()
        guard remaining > 0 else { throw Failure.network("timed out") }
        let ms = Int32(min(ceil(remaining * 1000), Double(Int32.max)))
        var pending = pollfd(fd: socket, events: events, revents: 0)
        let ready = poll(&pending, 1, ms)
        if ready > 0 { return }
        if ready == 0 { throw Failure.network("timed out") }
        if errno == EINTR { continue }
        throw systemFailure()
    }
}

func resolve(_ host: String, _ ifindex: UInt32, deadline: Double) throws -> in_addr {
    guard ifindex != 0, !host.isEmpty, !host.utf8.contains(0) else {
        throw Failure.network("invalid lookup")
    }
    var literal = in_addr()
    let hasLeadingZeroOctet = host.split(separator: ".", omittingEmptySubsequences: false)
        .contains { $0.count > 1 && $0.first == "0" }
    if !hasLeadingZeroOctet, inet_pton(AF_INET, host, &literal) == 1 {
        guard literal.s_addr != INADDR_ANY else { throw Failure.network("invalid lookup") }
        return literal
    }
    final class LookupState {
        var address: in_addr?
        var error: DNSServiceErrorType?
    }
    let state = LookupState()
    let callback: DNSServiceGetAddrInfoReply = { _, flags, _, errorCode, _, address, _, context in
        guard let context else { return }
        let state = Unmanaged<LookupState>.fromOpaque(context).takeUnretainedValue()
        if errorCode != kDNSServiceErr_NoError {
            if state.address == nil {
                state.error = errorCode
            }
            return
        }
        guard state.address == nil, (flags & DNSServiceFlags(kDNSServiceFlagsAdd)) != 0,
            let address, address.pointee.sa_family == sa_family_t(AF_INET),
            Int(address.pointee.sa_len) >= MemoryLayout<sockaddr_in>.size
        else { return }
        let candidate = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
            $0.pointee.sin_addr
        }
        if candidate.s_addr != INADDR_ANY {
            state.address = candidate
        } else if (flags & DNSServiceFlags(kDNSServiceFlagsMoreComing)) == 0 {
            state.error = DNSServiceErrorType(kDNSServiceErr_NoSuchRecord)
        }
    }
    return try withExtendedLifetime(state) {
        var ref: DNSServiceRef?
        let status = DNSServiceGetAddrInfo(
            &ref, 0, ifindex, DNSServiceProtocol(kDNSServiceProtocol_IPv4), host, callback,
            Unmanaged.passUnretained(state).toOpaque())
        guard status == kDNSServiceErr_NoError, let sdRef = ref else {
            throw Failure.network("lookup failed (\(status)) for \(host)")
        }
        defer { DNSServiceRefDeallocate(sdRef) }
        let fd = DNSServiceRefSockFD(sdRef)
        guard fd >= 0 else {
            throw Failure.network("lookup failed for \(host)")
        }
        while state.address == nil && state.error == nil {
            try waitSocket(fd, Int16(POLLIN), deadline: deadline)
            let processed = DNSServiceProcessResult(sdRef)
            guard processed == kDNSServiceErr_NoError else {
                throw Failure.network("lookup failed (\(processed)) for \(host)")
            }
        }
        if let address = state.address {
            return address
        }
        if let code = state.error {
            throw Failure.network("lookup failed (\(code)) for \(host)")
        }
        throw Failure.network("lookup returned no address for \(host)")
    }
}

func connectBound(_ host: String, _ ifindex: UInt32, deadline: Double) throws -> Int32 {
    guard ifindex != 0 else { throw Failure.network("invalid interface") }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = in_port_t(80).bigEndian
    address.sin_addr = try resolve(host, ifindex, deadline: min(deadline, now() + lookupTimeout))
    let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard socket >= 0 else { throw systemFailure() }
    do {
        var index = ifindex
        var on: Int32 = 1
        guard
            setsockopt(socket, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size)) == 0,
            setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0
        else { throw systemFailure() }
        let flags = fcntl(socket, F_GETFL)
        guard flags >= 0, fcntl(socket, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw systemFailure()
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connected != 0 {
            guard errno == EINPROGRESS || errno == EINTR else { throw systemFailure() }
            try waitSocket(socket, Int16(POLLOUT), deadline: deadline)
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(socket, SOL_SOCKET, SO_ERROR, &error, &length) == 0 else {
                throw systemFailure()
            }
            guard error == 0 else { throw systemFailure(error) }
        }
        return socket
    } catch {
        close(socket)
        throw error
    }
}

func sendAll(_ socket: Int32, _ data: Data, deadline: Double) throws {
    guard !data.isEmpty else { return }
    var offset = 0
    while offset < data.count {
        try waitSocket(socket, Int16(POLLOUT), deadline: deadline)
        let sent = data.withUnsafeBytes {
            Darwin.send(socket, $0.baseAddress! + offset, data.count - offset, 0)
        }
        if sent > 0 {
            offset += sent
        } else if sent == 0 {
            throw Failure.network("connection closed")
        } else if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
            continue
        } else {
            throw systemFailure()
        }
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

func receive(_ socket: Int32, deadline: Double = now() + Double(httpTimeout)) throws -> Response {
    var buffer = Data()
    var offset = 0
    var chunk = [UInt8](repeating: 0, count: 65_536)
    var totalRead = 0
    var headerBytes = 0
    var searchStart = 0
    var closed = false

    func compact() {
        if offset == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            offset = 0
            searchStart = 0
        }
    }

    func fill() throws {
        compact()
        while true {
            try waitSocket(socket, Int16(POLLIN), deadline: deadline)
            let count = recv(socket, &chunk, chunk.count, 0)
            if count < 0 {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                throw systemFailure()
            }
            if count == 0 {
                closed = true
                return
            }
            guard count <= maxHeaderBytes + maxBodyBytes - totalRead else {
                throw Failure.network("ResponseTooLarge")
            }
            totalRead += count
            buffer.append(contentsOf: chunk[..<count])
            return
        }
    }

    func line(limit: Int? = nil) throws -> String {
        while true {
            let start = max(offset, searchStart)
            if let index = buffer[start...].firstIndex(of: UInt8(ascii: "\n")) {
                let rawLength = index - offset + 1
                if let limit {
                    headerBytes += rawLength
                    guard headerBytes <= limit else { throw Failure.network("HeadersTooLarge") }
                }
                var raw = buffer[offset..<index]
                offset = index + 1
                searchStart = offset
                if raw.last == UInt8(ascii: "\r") {
                    raw = raw.dropLast()
                }
                if raw.contains(UInt8(ascii: "\r")) {
                    throw Failure.network("AmbiguousFraming")
                }
                let result = String(decoding: raw, as: UTF8.self)
                compact()
                return result
            }
            let unconsumed = buffer.count - offset
            if let limit, headerBytes + unconsumed > limit {
                throw Failure.network("HeadersTooLarge")
            }
            searchStart = buffer.count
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
        searchStart = offset
        compact()
        return taken
    }

    var response = Response()
    let statusLine = try line(limit: maxHeaderBytes).split(separator: " ", maxSplits: 2)
    guard statusLine.count >= 2,
        statusLine[0] == "HTTP/1.1" || statusLine[0] == "HTTP/1.0",
        statusLine[1].count == 3, statusLine[1].allSatisfy({ $0.isASCII && $0.isNumber }),
        let status = Int(statusLine[1]), (100...599).contains(status)
    else {
        throw Failure.network("BadStatusLine")
    }
    response.status = status
    while true {
        let header = try line(limit: maxHeaderBytes)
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
        throw Failure.network("AmbiguousFraming")
    }
    if !transferEncodings.isEmpty {
        guard transferEncodings.count == 1,
            transferEncodings[0].trimmingCharacters(in: .whitespaces).lowercased() == "chunked"
        else {
            throw Failure.network("UnsupportedTransferEncoding")
        }
        while true {
            let field = try line().split(separator: ";", omittingEmptySubsequences: false)[0]
            let hex = field.trimmingCharacters(in: .whitespaces)
            guard !hex.isEmpty, hex.allSatisfy({ $0.isASCII && $0.isHexDigit }),
                let size = Int(hex, radix: 16), size >= 0
            else {
                throw Failure.network("IncompleteRead")
            }
            if size == 0 { break }
            guard size <= maxBodyBytes - response.body.count else {
                throw Failure.network("ResponseTooLarge")
            }
            response.body.append(try take(count: size))
            guard try line().isEmpty else {
                throw Failure.network("IncompleteRead")
            }
        }
    } else if !contentLengths.isEmpty {
        var parsedLength: Int?
        for raw in contentLengths {
            let value = raw.trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty, value.allSatisfy({ $0.isASCII && $0.isNumber }),
                let length = Int(value), length >= 0
            else {
                throw Failure.network("BadContentLength")
            }
            if let parsedLength, parsedLength != length {
                throw Failure.network("BadContentLength")
            }
            parsedLength = length
        }
        let length = parsedLength!
        guard length <= maxBodyBytes else {
            throw Failure.network("ResponseTooLarge")
        }
        response.body = try take(count: length)
    } else if (300...399).contains(response.status) && response.header("Location").contains(where: { !$0.isEmpty }) {
        return response
    } else {
        while !closed {
            if buffer.count - offset > maxBodyBytes {
                throw Failure.network("ResponseTooLarge")
            }
            try fill()
        }
        guard buffer.count - offset <= maxBodyBytes else {
            throw Failure.network("ResponseTooLarge")
        }
        response.body = Data(buffer[offset...])
    }
    return response
}

class Session {
    let ifindex: UInt32
    let trace: (String) -> Void
    var cookies: Fields = []
    private var cookieIndex: [String: Int] = [:]
    private var cookieBytes = 0
    var count = 0

    init(_ ifindex: UInt32, trace: @escaping (String) -> Void = { _ in }) {
        self.ifindex = ifindex
        self.trace = trace
    }

    func storeCookie(_ rawName: String, _ rawValue: String) {
        let name = rawName.trimmingCharacters(in: .whitespaces)
        let value = rawValue.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !hasUnsafeCookieNameChars(name), !hasUnsafeCookieValueChars(value) else {
            return
        }
        let existingIndex = cookieIndex[name]
        if cookies.count >= maxCookies && existingIndex == nil { return }
        let previousBytes = existingIndex.map { name.utf8.count + cookies[$0].value.utf8.count } ?? 0
        let entryBytes = name.utf8.count + value.utf8.count
        let remaining = maxCookieBytes - (cookieBytes - previousBytes)
        guard entryBytes <= remaining else { return }
        cookieBytes = cookieBytes - previousBytes + entryBytes
        assign(&cookies, &cookieIndex, name, value)
    }

    func collectCookies(from response: Response) {
        for line in response.header("Set-Cookie") {
            let pair = line.split(separator: ";", omittingEmptySubsequences: false)[0]
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            storeCookie(String(parts[0]), String(parts[1]))
        }
        for pair in groups(#"document\.cookie\s*=\s*"([^=;"]+)=([^;"]*)(?:;|"(?!\s*\+))"#, response.text) {
            storeCookie(pair[0], pair[1])
        }
    }

    func buildRequest(
        _ url: String, data: Fields? = nil, referer: String? = nil, scripted: Bool = false
    ) throws -> (method: String, target: Address, message: String) {
        guard !hasUnsafeURLChars(url), referer.map({ !hasUnsafeURLChars($0) }) ?? true else {
            throw Failure.unrecognized
        }
        let target = Address(url)
        guard target.scheme == "http", !target.host.isEmpty, data == nil || inPortal(url) else {
            throw Failure.unrecognized
        }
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
        let path = (target.path.isEmpty ? "/" : target.path) + (target.query.isEmpty ? "" : "?\(target.query)")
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
        return (method, target, message)
    }

    func request(
        _ url: String, data: Fields? = nil, referer: String? = nil, scripted: Bool = false
    ) throws -> Response {
        let built = try buildRequest(url, data: data, referer: referer, scripted: scripted)
        let deadline = now() + Double(httpTimeout)
        let socket = try connectBound(built.target.host, ifindex, deadline: deadline)
        defer { close(socket) }
        try sendAll(socket, Data(built.message.utf8), deadline: deadline)
        let response = try receive(socket, deadline: deadline)
        if built.target.host.lowercased() == portalHost {
            collectCookies(from: response)
        }
        count += 1
        trace(
            String(format: "%02d", count)
                + " \(built.method) \(masked(url)) -> \(response.status) \(response.body.count)B")
        return response
    }
}

// MARK: Portal

let formOpenRegex = try! NSRegularExpression(pattern: #"<form\s([^<>]*)>"#, options: .caseInsensitive)
let inputTagRegex = try! NSRegularExpression(pattern: #"<input\s[^<>]*>"#, options: .caseInsensitive)
let actionAttrRegex = try! NSRegularExpression(
    pattern: #"(?:^|\s)action\s*=\s*(?:"([^"]*)"|'([^']*)')"#, options: .caseInsensitive)
let nameAttrRegex = try! NSRegularExpression(
    pattern: #"(?:^|\s)name\s*=\s*(?:"([^"]*)"|'([^']*)')"#, options: .caseInsensitive)
let valueAttrRegex = try! NSRegularExpression(
    pattern: #"(?:^|\s)value\s*=\s*(?:"([^"]*)"|'([^']*)')"#, options: .caseInsensitive)

func attribute(_ regex: NSRegularExpression, in tag: String) -> String? {
    let source = tag as NSString
    guard let match = regex.firstMatch(in: tag, range: NSRange(location: 0, length: source.length)) else {
        return nil
    }
    let doubleRange = match.range(at: 1)
    if doubleRange.location != NSNotFound {
        return source.substring(with: doubleRange)
    }
    let singleRange = match.range(at: 2)
    return singleRange.location != NSNotFound ? source.substring(with: singleRange) : nil
}

func hiddenForm(_ text: String) -> (action: String, fields: Fields)? {
    guard var nextClose = text.range(of: "</form>", options: .caseInsensitive) else {
        return nil
    }
    let source = text as NSString
    for match in formOpenRegex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
        guard let bodyStart = Range(match.range, in: text)?.upperBound else { continue }
        if bodyStart > nextClose.lowerBound {
            guard let found = text.range(of: "</form>", options: .caseInsensitive, range: bodyStart..<text.endIndex)
            else { break }
            nextClose = found
        }
        let attributes = source.substring(with: match.range(at: 1))
        guard let action = attribute(actionAttrRegex, in: attributes), !action.isEmpty else { continue }
        let body = String(text[bodyStart..<nextClose.lowerBound])
        var fields: Fields = []
        var fieldIndex: [String: Int] = [:]
        let bodyNS = body as NSString
        for tagMatch in inputTagRegex.matches(in: body, range: NSRange(location: 0, length: bodyNS.length)) {
            let tag = bodyNS.substring(with: tagMatch.range)
            if let name = attribute(nameAttrRegex, in: tag), !name.isEmpty {
                assign(&fields, &fieldIndex, name, attribute(valueAttrRegex, in: tag) ?? "")
            }
        }
        return (action, fields)
    }
    return nil
}

func consentFields(_ text: String) throws -> Fields {
    let blocks = groups(#"data:\s*\{([^{}]*)\}\s*,\s*url:"#, text)
    guard !blocks.isEmpty else { throw Failure.unrecognized }
    var firstParsed: Fields?
    for match in blocks {
        var fields: Fields = []
        var fieldIndex: [String: Int] = [:]
        var valid = true
        for rawLine in match[0].split(whereSeparator: \.isNewline) {
            for rawEntry in rawLine.split(separator: ",") {
                let entry = rawEntry.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !entry.isEmpty else { continue }
                if entry.hasPrefix("//") { break }
                guard let pair = groups(#"^'(\w+)'\s*:\s*(.+)$"#, entry).first else {
                    valid = false
                    break
                }
                let value = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
                if value == "device" {
                    assign(&fields, &fieldIndex, pair[0], "pc")
                } else if value.count > 1, let quote = value.first, value.last == quote,
                    "\"'".contains(quote), !value.dropFirst().dropLast().contains(quote)
                {
                    assign(&fields, &fieldIndex, pair[0], String(value.dropFirst().dropLast()))
                } else {
                    valid = false
                    break
                }
            }
            if !valid { break }
        }
        guard valid, !fields.isEmpty else { continue }
        if lookup(fields, "firstflag") == "starbucks" {
            return fields
        }
        if firstParsed == nil {
            firstParsed = fields
        }
    }
    guard let firstParsed else { throw Failure.unrecognized }
    return firstParsed
}

func online(_ reply: Response) -> Bool {
    reply.status == 200 && reply.text.contains("Success")
}

func consentOutcome(_ reply: Response) -> Outcome {
    let bodyWithoutBOM = reply.body.starts(with: [0xEF, 0xBB, 0xBF]) ? Data(reply.body.dropFirst(3)) : reply.body
    let textWithoutBOM = reply.text.hasPrefix("\u{FEFF}") ? String(reply.text.dropFirst()) : reply.text
    let json = (try? JSONSerialization.jsonObject(with: bodyWithoutBOM))
        ?? (try? JSONSerialization.jsonObject(with: Data(textWithoutBOM.utf8)))
    let rawCode = (json as? [String: Any])?["result_cd"] as? String
    let isOKStatus = (200...299).contains(reply.status)
    let validCode: String? = rawCode.flatMap { value in
        guard !value.isEmpty,
            value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") })
        else { return nil }
        return String(value.prefix(32))
    }
    if validCode == "0000" && isOKStatus {
        return Outcome(ok: true, text: "authorized")
    }
    if let code = validCode, code != "0000" {
        return Outcome(ok: false, text: "consent rejected (\(code))")
    }
    return Outcome(ok: false, text: "consent rejected (\(isOKStatus ? "unreadable" : "HTTP \(reply.status)"))")
}

func authenticate(_ session: Session, _ entry: String, _ claimed: () -> Bool) throws -> Outcome {
    guard claimed() else { return Outcome(ok: false, text: "network changed") }
    let entryReply = try session.request(entry)
    guard (200...299).contains(entryReply.status) else { throw Failure.unrecognized }
    guard let branch = groups(branchLink, entryReply.text).first?[0] else {
        throw Failure.unrecognized
    }
    guard claimed() else { return Outcome(ok: false, text: "network changed") }
    let branchReply = try session.request(branch, referer: entry)
    guard (200...299).contains(branchReply.status) else { throw Failure.unrecognized }
    let text = branchReply.text
    guard let form = hiddenForm(text) else {
        if text.contains(welcomeMark) {
            return Outcome(ok: true, text: "already authorized")
        }
        throw Failure.unrecognized
    }
    let page = join(branch, form.action)
    guard claimed() else { return Outcome(ok: false, text: "network changed") }
    let pageReply = try session.request(page, data: form.fields, referer: branch)
    guard (200...299).contains(pageReply.status) else { throw Failure.unrecognized }
    let consent = try consentFields(pageReply.text)
    guard lookup(consent, "firstflag") == "starbucks" else { throw Failure.unrecognized }
    if (lookup(consent, "ssid") ?? "").lowercased().contains("secure")
        && (lookup(consent, "secure_id") ?? "").isEmpty
    {
        throw Failure.unrecognized
    }
    guard claimed() else { return Outcome(ok: false, text: "network changed") }
    let reply: Response
    do {
        reply = try session.request(join(page, consentPage), data: consent, referer: page, scripted: true)
    } catch Failure.network {
        session.trace("no response to consent request")
        return Outcome(ok: true, text: "authorized")
    }
    return consentOutcome(reply)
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
        if now() - started < openWait && claimed() {
            Thread.sleep(forTimeInterval: 0.5)
        }
    }
    return nil
}

func process(_ ifindex: UInt32, _ trace: @escaping (String) -> Void, _ claimed: () -> Bool) throws -> Outcome {
    let session = Session(ifindex, trace: trace)
    let reply = try session.request(probeURL)
    if online(reply) {
        return Outcome(ok: true, text: "already online")
    }
    guard (300...399).contains(reply.status), let location = reply.header("Location").first, !location.isEmpty else {
        throw Failure.unrecognized
    }
    let outcome = try authenticate(session, join(probeURL, location), claimed)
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
    var stillClaimed = true
    func active() -> Bool {
        if stillClaimed && !claimed() {
            stillClaimed = false
        }
        return stillClaimed
    }
    var trace: [String] = []
    var outcome: Outcome
    while true {
        trace = []
        do {
            outcome = try process(ifindex, { trace.append($0) }, active)
        } catch Failure.network(let reason) {
            trace.append("failed: \(reason)")
            outcome = Outcome(ok: false, text: "network unreachable")
            if active() && now() - started < retryWindow {
                Thread.sleep(forTimeInterval: 1)
                if active() { continue }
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
    if !active() {
        return false
    }
    if !outcome.ok {
        let isOnline = probeOnline(ifindex)
        if !active() {
            return false
        }
        if !isOnline {
            if execute("/usr/bin/open", [probeURL]).ok {
                log("opened portal in browser")
            } else {
                log("cannot open portal in browser")
            }
            return true
        }
        log("online anyway")
    }
    if !CNMarkPortalOnline(interface as CFString) {
        log("cannot mark portal online")
    }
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

func execute(
    _ path: String, _ arguments: [String], environment: [String: String]? = nil
) -> (ok: Bool, output: Data) {
    let child = Process()
    let output = Pipe()
    child.executableURL = URL(fileURLWithPath: path)
    child.arguments = arguments
    if let environment {
        child.environment = environment
    }
    child.standardInput = FileHandle.nullDevice
    child.standardOutput = output
    child.standardError = FileHandle.nullDevice
    guard (try? child.run()) != nil else { return (false, Data()) }
    let data = (try? output.fileHandleForReading.readToEnd()) ?? Data()
    child.waitUntilExit()
    return (child.terminationReason == .exit && child.terminationStatus == 0, data)
}

func brewEnvironment(
    from base: [String: String] = ProcessInfo.processInfo.environment
) -> [String: String] {
    var env = base
    if (env["HOME"] ?? "").isEmpty {
        let home = NSHomeDirectory()
        if !home.isEmpty {
            env["HOME"] = home
        }
    }
    env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
    env["HOMEBREW_API_UPDATED"] = "1"
    env["HOMEBREW_NO_ANALYTICS"] = "1"
    env["HOMEBREW_NO_ENV_HINTS"] = "1"
    env.removeValue(forKey: "HOMEBREW_FORCE_API_AUTO_UPDATE")
    env.removeValue(forKey: "HOMEBREW_ANALYTICS_DEBUG")
    return env
}

func brewExecutable(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    executablePath: String = CommandLine.arguments[0]
) -> (path: String, prefix: [String]) {
    var candidates = (environment["PATH"] ?? "")
        .split(separator: ":")
        .map { "\($0)/brew" }
    if executablePath.contains("/") {
        let sibling = URL(fileURLWithPath: executablePath)
            .deletingLastPathComponent()
            .appendingPathComponent("brew")
            .path
        candidates.append(sibling)
    }
    candidates += ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
    for candidate in candidates {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: candidate, isDirectory: &isDirectory),
            !isDirectory.boolValue, FileManager.default.isExecutableFile(atPath: candidate)
        {
            return (candidate, [])
        }
    }
    return ("/usr/bin/env", ["brew"])
}

func brewService(_ arguments: String...) -> (ok: Bool, output: Data) {
    let brew = brewExecutable()
    return execute(brew.path, brew.prefix + ["services"] + arguments, environment: brewEnvironment())
}

func fail(_ message: String) -> Int32 {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    return 1
}

func serviceInfo(_ data: Data) -> [String: Any]? {
    guard let services = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
        return nil
    }
    return services.first
}

func serviceStatus(from data: Data) -> String? {
    guard let service = serviceInfo(data),
        service["running"] is Bool || service["loaded"] is Bool || service["registered"] is Bool
    else { return nil }
    if service["running"] as? Bool == true {
        if service["registered"] as? Bool == false {
            return "freepass-wifi is on (not set to start at login)"
        }
        return "freepass-wifi is on"
    }
    if service["loaded"] as? Bool == true {
        return "freepass-wifi is on but not running"
    }
    if service["registered"] as? Bool == true {
        return "freepass-wifi is off (still set to start at login)"
    }
    return "freepass-wifi is off"
}

func report() -> Int32 {
    let result = brewService("info", serviceName, "--json")
    guard result.ok, let status = serviceStatus(from: result.output) else {
        return fail("cannot read service status")
    }
    print(status)
    return 0
}

func commandOn() -> Int32 {
    let info = brewService("info", serviceName, "--json")
    if info.ok, let service = serviceInfo(info.output),
        service["loaded"] as? Bool == true, service["registered"] as? Bool == false
    {
        guard brewService("stop", serviceName).ok, brewService("start", serviceName).ok else {
            return fail("cannot start service")
        }
        return report()
    }
    return brewService("restart", serviceName).ok ? report() : fail("cannot start service")
}

func commandOff() -> Int32 {
    brewService("stop", serviceName).ok ? report() : fail("cannot stop service")
}

@MainActor
func commandRun() -> Int32 {
    guard let created = SCDynamicStoreCreate(
        nil, serviceName as CFString,
        { _, changedKeys, _ in
            MainActor.assumeIsolated {
                if CFArrayGetCount(changedKeys) == 0 {
                    settled.removeAll()
                    if !CNSetSupportedSSIDs(ssids as CFArray) {
                        log("cannot claim SSIDs")
                        exit(1)
                    }
                }
                react()
            }
        }, nil),
        SCDynamicStoreSetNotificationKeys(created, nil, [stageKeys] as CFArray),
        SCDynamicStoreSetDispatchQueue(created, .main)
    else {
        log("cannot watch captive network stage")
        return 1
    }
    store = created
    guard CNSetSupportedSSIDs(ssids as CFArray) else {
        log("cannot claim SSIDs")
        return 1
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
