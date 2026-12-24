import Foundation
import Testing
@testable import GentleLoopMacUI

/// The duplicate-key scan reads bytes in place for speed. It must accept and
/// refuse exactly what the plain scan it replaced did.
@Suite("Retention token inspection")
struct RetentionTokenInspectionTests {
    private static let documents = [
        #"{}"#, #"[]"#, "\"\"", #"null"#, #"-12.5e3"#, #"  { "a" : [ 1 , { "b" : null } ] , "c" : "x" }  "#,
        #"{"a":1,"a":2}"#, #"{"a":1,"\u0061":2}"#, #"{"a":{"b":1,"b":1}}"#, #"{"a":[{"k":1},{"k":2}]}"#,
        #"{"a\"b":1,"a\\":2,"":3}"#, #"{"":1,"":2}"#, #"{"é":1,"é":2}"#, "{\"\u{E9}\":1,\"e\u{301}\":2}",
        #"{"\ud83d\ude00":1,"😀":2}"#, #"{"\ud83d":1}"#, #"{"a\qb":1}"#, "{\"a\u{1}\":1}", "{\"a\u{7F}\":1,\"a\":2}",
        #"{"a" 1}"#, #"{"a":}"#, #"{"a":1,}"#, #"{1:2}"#, #"{"a":1"#, #"["a""#, #"[1 2]"#, #""open"#, #""end\"#, #"{} {}"#, "", " ",
        String(repeating: "[", count: 128) + "1" + String(repeating: "]", count: 128),
        String(repeating: "[", count: 129) + "1" + String(repeating: "]", count: 129),
    ].map { Data($0.utf8) }

    @Test("Duplicate and malformed keys are refused, including escaped equivalents")
    func knownAnswers() {
        #expect(accepts(#"{"a":1,"b":{"a":2}}"#))
        #expect(accepts(#"{"a\"b":1,"a":2}"#))
        #expect(!accepts(#"{"a":1,"a":2}"#))
        #expect(!accepts(#"{"a":1,"\u0061":2}"#))
        #expect(!accepts("{\"\u{E9}\":1,\"\\u00e9\":2}"))
        #expect(!accepts(#"{"a":[{"b":1,"b":1}]}"#))
        #expect(!accepts(#"{"a":1"#))
        #expect(!accepts(""))
    }

    @Test("Every document and every single-byte change gets the plain scan's answer")
    func matchesPlainScan() {
        let replacements: [UInt8] = [0, 9, 32, 34, 44, 58, 91, 92, 93, 97, 123, 125, 127, 0x80, 0xC3, 0xFF]
        var refused = 0, accepted = 0
        for document in Self.documents {
            var variants = [document]
            for index in document.indices where document.count < 100 {
                variants += replacements.map { var copy = document; copy[index] = $0; return copy }
                var shorter = document; shorter.remove(at: index); variants.append(shorter)
            }
            for bytes in variants {
                let expected = (try? PlainScan.inspect(bytes)) != nil
                let actual = (try? M3RetentionPayloadInspection.inspectOriginalTokens(bytes)) != nil
                #expect(actual == expected, "\(Array(bytes))")
                if expected { accepted += 1 } else { refused += 1 }
            }
        }
        #expect(accepted > 100 && refused > 100)
    }

    @Test("A slice of a larger buffer is read from its own start")
    func slice() throws {
        let slice = Data(#"xx{"a":1,"b":2}{"a":1}"#.utf8)[2..<15]
        try M3RetentionPayloadInspection.inspectOriginalTokens(slice)
    }

    private func accepts(_ json: String) -> Bool {
        (try? M3RetentionPayloadInspection.inspectOriginalTokens(Data(json.utf8))) != nil
    }

    /// The original scan, kept as the reference.
    private struct PlainScan {
        struct Refused: Error {}
        let bytes: [UInt8]
        var offset = 0

        static func inspect(_ data: Data) throws {
            var scan = PlainScan(bytes: Array(data))
            try scan.value(depth: 0); scan.whitespace()
            guard scan.offset == scan.bytes.count else { throw Refused() }
        }

        private mutating func value(depth: Int) throws {
            guard depth <= 128 else { throw Refused() }
            whitespace()
            guard offset < bytes.count else { throw Refused() }
            switch bytes[offset] {
            case 123:
                offset += 1; whitespace()
                if consume(125) { return }
                var seen = Set<String>()
                while true {
                    whitespace()
                    let token = try stringToken()
                    guard let key = try JSONSerialization.jsonObject(with: token, options: [.fragmentsAllowed]) as? String,
                          seen.insert(key).inserted else { throw Refused() }
                    whitespace(); guard consume(58) else { throw Refused() }
                    try value(depth: depth + 1); whitespace()
                    if consume(125) { return }
                    guard consume(44) else { throw Refused() }
                }
            case 91:
                offset += 1; whitespace()
                if consume(93) { return }
                while true {
                    try value(depth: depth + 1); whitespace()
                    if consume(93) { return }
                    guard consume(44) else { throw Refused() }
                }
            case 34:
                _ = try stringToken()
            default:
                let start = offset
                while offset < bytes.count, ![9, 10, 13, 32, 44, 93, 125].contains(bytes[offset]) { offset += 1 }
                guard offset > start else { throw Refused() }
            }
        }

        private mutating func stringToken() throws -> Data {
            let start = offset
            guard consume(34) else { throw Refused() }
            while offset < bytes.count {
                let byte = bytes[offset]; offset += 1
                if byte == 34 { return Data(bytes[start..<offset]) }
                if byte == 92 {
                    guard offset < bytes.count else { throw Refused() }
                    offset += 1
                }
            }
            throw Refused()
        }

        private mutating func whitespace() {
            while offset < bytes.count, [9, 10, 13, 32].contains(bytes[offset]) { offset += 1 }
        }

        private mutating func consume(_ byte: UInt8) -> Bool {
            guard offset < bytes.count, bytes[offset] == byte else { return false }
            offset += 1; return true
        }
    }
}
