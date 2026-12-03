import Foundation

public struct GchError: Error, CustomStringConvertible, LocalizedError, Equatable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
    public var errorDescription: String? { message }
}

/// Parses source output. Accepted shapes:
///   {"items": [...]}   — canonical
///   [...]              — bare array of items
///   {...}              — a single item
///   (empty output)     — no items
public enum Snapshot {
    public static func items(from data: Data) throws -> [Item] { try decode(data) }
    public static func patches(from data: Data) throws -> [ItemPatch] { try decode(data) }

    private struct Envelope<T: Decodable>: Decodable { var items: [T] }

    static func decode<T: Decodable>(_ data: Data) throws -> [T] {
        let isBlank = !data.contains { !(($0 == 0x20) || ($0 >= 0x09 && $0 <= 0x0D)) }
        if isBlank { return [] }

        let json: Any
        do {
            json = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw GchError("output is not valid JSON: \(preview(data))")
        }

        let decoder = JSONDecoder()
        do {
            if let object = json as? [String: Any] {
                if object["items"] != nil {
                    return try decoder.decode(Envelope<T>.self, from: data).items
                }
                return [try decoder.decode(T.self, from: data)]
            }
            if json is [Any] {
                return try decoder.decode([T].self, from: data)
            }
        } catch let error as DecodingError {
            throw GchError(describe(error))
        }
        throw GchError("expected {\"items\": [...]}, an array of items, or a single item")
    }

    public static func describe(_ error: DecodingError) -> String {
        let context: DecodingError.Context
        switch error {
        case .dataCorrupted(let c), .keyNotFound(_, let c), .typeMismatch(_, let c), .valueNotFound(_, let c):
            context = c
        @unknown default:
            return "\(error)"
        }
        let path = context.codingPath
            .map { $0.intValue.map { "[\($0)]" } ?? ".\($0.stringValue)" }
            .joined()
        return "invalid item at \(path.isEmpty ? "root" : path): \(context.debugDescription)"
    }

    public static func preview(_ data: Data, limit: Int = 300) -> String {
        let text = String(decoding: data.prefix(limit), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return data.count > limit ? text + "…" : text
    }
}
