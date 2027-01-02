import COwnTermBridge
import Foundation

/// An error the bridge reported.
public struct BridgeError: Error, Equatable, Sendable, CustomStringConvertible {
    public let message: String
    public var description: String { message }
}

/// How Swift calls the bridge: every function blocks and most return a JSON document in a
/// C string that the caller frees.
enum BridgeCall {
    /// A reply that carries nothing but a possible error.
    struct ErrorOnly: Decodable, Sendable {
        let error: String?
    }

    /// A reply that names a new connection or channel.
    struct Identifier: Decodable, Sendable {
        let id: Int64?
        let error: String?
    }

    /// Runs a bridge call on `queue`, off the cooperative pool, and decodes its reply.
    static func decode<T: Decodable & Sendable>(
        _ type: T.Type, on queue: DispatchQueue, _ call: @escaping @Sendable () -> UnsafeMutablePointer<CChar>?
    ) async -> Result<T, BridgeError> {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: parse(type, call()))
            }
        }
    }

    /// Runs a bridge call that returns nothing on `queue`.
    static func run(on queue: DispatchQueue, _ call: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                call()
                continuation.resume()
            }
        }
    }

    /// A request as the JSON text the bridge reads.
    static func encode(_ value: some Encodable) -> String {
        // The requests are plain structs of strings and numbers: encoding cannot fail.
        String(decoding: (try? JSONEncoder().encode(value)) ?? Data("{}".utf8), as: UTF8.self)
    }

    static func parse<T: Decodable>(_ type: T.Type, _ pointer: UnsafeMutablePointer<CChar>?) -> Result<T, BridgeError> {
        guard let pointer else { return .failure(BridgeError(message: "the bridge returned nothing")) }
        defer { ownterm_bridge_free(pointer) }
        let data = Data(bytes: pointer, count: strlen(pointer))
        return parse(type, data)
    }

    static func parse<T: Decodable>(_ type: T.Type, _ data: Data) -> Result<T, BridgeError> {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            // Go writes RFC 3339 with up to nanosecond precision.
            let text = try decoder.singleValueContainer().decode(String.self)
            let strategies: [Date.ISO8601FormatStyle] = [.iso8601.year().month().day().time(includingFractionalSeconds: true).timeZone(separator: .omitted),
                                                         .iso8601]
            for strategy in strategies {
                if let date = try? Date(text, strategy: strategy) { return date }
            }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not an RFC 3339 date: \(text)"))
        }
        do {
            return .success(try decoder.decode(type, from: data))
        } catch {
            return .failure(BridgeError(message: "unreadable reply from the bridge: \(error)"))
        }
    }
}
