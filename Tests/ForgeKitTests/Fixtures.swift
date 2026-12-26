import Foundation
import XCTest

struct Fixture: Decodable {
    struct Request: Decodable {
        let method: String
        let path: String
    }

    struct Response: Decodable {
        let status: Int
        fileprivate let body: JSON
    }

    let request: Request
    let response: Response
    let legacy: Response?
    fileprivate let expected: JSON

    private static let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures", isDirectory: true)

    static func names() throws -> Set<String> {
        let files = try XCTUnwrap(FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]))
        return Set(files.compactMap { entry in
            guard let url = entry as? URL, url.pathExtension == "json" else { return nil }
            return url.deletingLastPathComponent().lastPathComponent + "/" +
                url.deletingPathExtension().lastPathComponent
        })
    }

    static func load(_ name: String) throws -> Fixture {
        let url = directory.appendingPathComponent(name + ".json")
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    var data: Data {
        get throws { try JSONEncoder().encode(response.body) }
    }

    static func stub(_ name: String) throws {
        try load(name).stub()
    }

    func stub(_ answer: Response? = nil) throws {
        let answer = answer ?? response
        let path = try XCTUnwrap(URLComponents(string: request.path)).percentEncodedPath
        StubURLProtocol.stub(method: request.method, path: path, status: answer.status,
                             body: String(decoding: try JSONEncoder().encode(answer.body), as: UTF8.self))
    }

    func assertModel(_ actual: any Encodable, name: String) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let value = try JSONDecoder().decode(JSON.self, from: encoder.encode(actual))
        let actual = value.projected(onto: expected)
        if actual != expected {
            encoder.outputFormatting = [.sortedKeys]
            let found = String(decoding: try encoder.encode(actual), as: UTF8.self)
            let wanted = String(decoding: try encoder.encode(expected), as: UTF8.self)
            XCTFail("\(name) expected \(wanted), got \(found)")
        }
    }
}

private enum JSON: Codable, Equatable {
    case object([String: JSON]), array([JSON]), string(String), number(Double), bool(Bool), null

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let bool = try? value.decode(Bool.self) { self = .bool(bool) }
        else if let number = try? value.decode(Double.self) { self = .number(number) }
        else if let text = try? value.decode(String.self) { self = .string(text) }
        else if let array = try? value.decode([JSON].self) { self = .array(array) }
        else { self = .object(try value.decode([String: JSON].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .object(let fields): try value.encode(fields)
        case .array(let rows): try value.encode(rows)
        case .string(let text): try value.encode(text)
        case .number(let number): try value.encode(number)
        case .bool(let bool): try value.encode(bool)
        case .null: try value.encodeNil()
        }
    }

    // Expected fields select the assertions. Arrays still have to match in size and order.
    func projected(onto expected: JSON) -> JSON {
        switch (self, expected) {
        case (.object(let actual), .object(let fields)):
            var selected: [String: JSON] = [:]
            for (name, shape) in fields {
                selected[name] = actual[name]?.projected(onto: shape)
            }
            return .object(selected)
        case (.array(let actual), .array(let rows)) where actual.count == rows.count:
            return .array(zip(actual, rows).map { $0.projected(onto: $1) })
        default:
            return self
        }
    }
}
