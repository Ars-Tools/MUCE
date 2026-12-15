import Foundation

/// JSON extension fields, tool arguments and schemas. No Foundation object graph or transport.
public enum Value: Codable, Sendable, Equatable {
    case null, bool(Bool), integer(Int64), number(Decimal), string(String)
    case array([Value]), object([String: Value])

    public var string: String? { if case .string(let s) = self { return s }; return nil }
    public var object: [String: Value]? { if case .object(let o) = self { return o }; return nil }
    public var array: [Value]? { if case .array(let a) = self { return a }; return nil }
    public subscript(key: String) -> Value? { object?[key] }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let i = try? c.decode(Int64.self) { self = .integer(i) }
        else if let n = try? c.decode(Decimal.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([Value].self) { self = .array(a) }
        else { self = .object(try c.decode([String: Value].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .integer(let i): try c.encode(i)
        case .number(let n): try c.encode(n)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    public init(encoding value: some Encodable) throws {
        self = try JSONDecoder().decode(Self.self, from: JSONEncoder().encode(value))
    }

    public func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try JSONDecoder().decode(type, from: JSONEncoder().encode(self))
    }
}

extension Value: ExpressibleByStringLiteral, ExpressibleByDictionaryLiteral, ExpressibleByArrayLiteral,
                 ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int64) { self = .integer(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(arrayLiteral elements: Value...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, Value)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
}

public enum ID: Codable, Sendable, Equatable, Hashable {
    case integer(Int), string(String)

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let id = try? c.decode(Int.self) { self = .integer(id) }
        else { self = .string(try c.decode(String.self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .integer(let id): try c.encode(id)
        case .string(let id): try c.encode(id)
        }
    }
}

public struct Fault: Error, Codable, Equatable, Sendable {
    public var code: Int
    public var message: String
    public var data: Value?
    public init(code: Int, message: String, data: Value? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }
    public static let methodNotFound = Fault(code: -32601, message: "Method not found")
    public static let invalidParams = Fault(code: -32602, message: "Invalid params")
}

/// One JSON-RPC 2.0 object. No record delimiters, HTTP headers or stream state.
public enum Packet: Sendable, Equatable, Codable {
    case request(id: ID, method: String, params: Value? = nil)
    case notification(method: String, params: Value? = nil)
    case response(id: ID, result: Value)
    case failure(id: ID?, error: Fault)

    public init(decode data: Data) throws {
        self = try JSONDecoder().decode(Self.self, from: data)
    }

    public func encode() throws -> Data {
        try JSONEncoder().encode(self)
    }

    private enum Key: String, CodingKey { case jsonrpc, id, method, params, result, error }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        let invalid = DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid JSON-RPC 2.0 packet"))
        guard try c.decode(String.self, forKey: .jsonrpc) == "2.0" else { throw invalid }
        let id = try c.decodeIfPresent(ID.self, forKey: .id)
        if c.contains(.method) {
            guard !c.contains(.result), !c.contains(.error) else { throw invalid }
            let method = try c.decode(String.self, forKey: .method)
            let params = c.contains(.params) ? try c.decode(Value.self, forKey: .params) : nil
            if let params, params.object == nil && params.array == nil { throw invalid }
            if let id { self = .request(id: id, method: method, params: params) }
            else if !c.contains(.id) { self = .notification(method: method, params: params) }
            else { throw invalid }
        } else {
            guard c.contains(.id), !c.contains(.params), c.contains(.result) != c.contains(.error) else { throw invalid }
            if c.contains(.error) { self = .failure(id: id, error: try c.decode(Fault.self, forKey: .error)) }
            else if let id { self = .response(id: id, result: try c.decode(Value.self, forKey: .result)) }
            else { throw invalid }
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        try c.encode("2.0", forKey: .jsonrpc)
        switch self {
        case .request(_, let method, let params), .notification(let method, let params):
            if case .request(let id, _, _) = self { try c.encode(id, forKey: .id) }
            if let params, params.object == nil && params.array == nil { throw Fault.invalidParams }
            try c.encode(method, forKey: .method)
            try c.encodeIfPresent(params, forKey: .params)
        case .response(let id, let result):
            try c.encode(id, forKey: .id)
            try c.encode(result, forKey: .result)
        case .failure(let id, let error):
            try c.encode(id, forKey: .id)
            try c.encode(error, forKey: .error)
        }
    }
}

public struct Method<Params: Codable & Sendable, Result: Codable & Sendable>: Sendable {
    public let name: String
    public init(_ name: String) { self.name = name }
    public func request(id: ID, _ params: Params) throws -> Packet {
        .request(id: id, method: name, params: try Value(encoding: params))
    }
    public func parameters(_ value: Value?) throws -> Params {
        try (value ?? [:]).decode(Params.self)
    }
    public func response(id: ID, _ result: Result) throws -> Packet {
        .response(id: id, result: try Value(encoding: result))
    }
    public func result(_ value: Value) throws -> Result { try value.decode(Result.self) }
}

public struct Notification<Params: Codable & Sendable>: Sendable {
    public let name: String
    public init(_ name: String) { self.name = name }
    public func packet(_ params: Params) throws -> Packet {
        .notification(method: name, params: try Value(encoding: params))
    }
    public func parameters(_ value: Value?) throws -> Params {
        try (value ?? [:]).decode(Params.self)
    }
}
