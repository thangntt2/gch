import Foundation

public struct HTTPRequest: Sendable, Equatable {
    public var method: String
    public var path: String
    /// Percent-decoded path components, e.g. ["v1", "sources", "claude", "items"].
    public var segments: [String]
    public var query: [String: String]
    /// Header names lowercased.
    public var headers: [String: String]
    public var body: Data
}

public struct HTTPResponse: Sendable, Equatable {
    public var status: Int
    public var body: Data
    public var contentType = "application/json"

    public init(status: Int, body: Data, contentType: String = "application/json") {
        self.status = status
        self.body = body
        self.contentType = contentType
    }

    public static func json<T: Encodable>(_ status: Int, _ value: T) -> HTTPResponse {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let body = (try? encoder.encode(value)) ?? Data("{}".utf8)
        return HTTPResponse(status: status, body: body + Data("\n".utf8))
    }

    public static func ok() -> HTTPResponse { json(200, ["ok": true]) }

    public static func error(_ status: Int, _ message: String) -> HTTPResponse {
        json(status, ["error": message])
    }

    public func serialized() -> Data {
        let reason = HTTPURLResponse.localizedString(forStatusCode: status).capitalized
        let head = "HTTP/1.1 \(status) \(reason)\r\n"
            + "Content-Type: \(contentType)\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Connection: close\r\n\r\n"
        return Data(head.utf8) + body
    }
}

/// Minimal HTTP/1.1 request parser for the local push API (no chunked encoding, no keep-alive).
public enum HTTPParser {
    public static let maxBodySize = 1 << 20
    static let maxHeaderSize = 32 << 10

    /// Returns nil until the buffer holds a complete request.
    public static func parse(_ buffer: Data) throws -> HTTPRequest? {
        let buffer = Data(buffer)  // re-base indices at 0
        guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            if buffer.count > maxHeaderSize { throw GchError("request headers too large") }
            return nil
        }
        let head = String(decoding: buffer[..<headerEnd.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { throw GchError("malformed request line") }

        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            throw GchError("chunked request bodies are not supported; send Content-Length")
        }

        let length = Int(headers["content-length"] ?? "0") ?? -1
        guard length >= 0 else { throw GchError("invalid Content-Length") }
        guard length <= maxBodySize else { throw GchError("request body too large (max 1 MB)") }
        let bodyStart = headerEnd.upperBound
        guard buffer.count - bodyStart >= length else { return nil }

        let target = String(requestLine[1])
        let components = URLComponents(string: target)
        let path = components?.path ?? target
        var query: [String: String] = [:]
        for item in components?.queryItems ?? [] { query[item.name] = item.value ?? "" }
        let segments = (components?.percentEncodedPath ?? path)
            .split(separator: "/")
            .map { $0.removingPercentEncoding ?? String($0) }

        return HTTPRequest(
            method: String(requestLine[0]).uppercased(),
            path: path,
            segments: segments,
            query: query,
            headers: headers,
            body: buffer.subdata(in: bodyStart..<(bodyStart + length)))
    }
}
