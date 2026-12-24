import Foundation
import CoreFoundation
import GentleLoopCore

/// Pure byte inspection. No file store load, fallback, migration or write path.
/// The conservative round-trip field check rejects ignored unknown fields,
/// including nested ones that a normal Codable decoder would silently discard.
enum M3RetentionPayloadInspection {
    enum Failure: Error { case unsupported }
    static let maximumBytes = 8 * 1_024 * 1_024

    static func validDate(_ date: String) -> Bool { SelectedDayPlanDate(iso8601Date: date) != nil }

    /// Operation-content validation is deliberately stricter than the existing
    /// observational envelope classifier: retained primitive values must round
    /// trip exactly through the specified producer codec. No codec is guessed.
    static func strictDecode<T: Codable>(_ type: T.Type, from bytes: Data,
                                         milliseconds: Bool = false) throws -> T {
        try inspectOriginalTokens(bytes)
        let decoder = JSONDecoder(), encoder = JSONEncoder()
        if milliseconds {
            decoder.dateDecodingStrategy = .millisecondsSince1970
            encoder.dateEncodingStrategy = .millisecondsSince1970
        }
        let value = try decoder.decode(type, from: bytes)
        // The same bytes passed the token inspection above.
        try compareFields(bytes, encoded: encoder.encode(value), session: type == SessionSnapshot.self)
        return value
    }

    static func strictFields(_ original: Data, encoded: Data, session: Bool = false) throws {
        try inspectOriginalTokens(original)
        try compareFields(original, encoded: encoded, session: session)
    }

    private static func compareFields(_ original: Data, encoded: Data, session: Bool) throws {
        let source = try normalized(JSONSerialization.jsonObject(with: original, options: [.fragmentsAllowed]), session: session)
        let target = try normalized(JSONSerialization.jsonObject(with: encoded, options: [.fragmentsAllowed]), session: session)
        guard exactlyCovered(source, by: target) else { throw Failure.unsupported }
    }

    /// Only this schema-defined dictionary is unordered. All other arrays retain
    /// their positional comparison. Reject duplicate UUIDs before Codable can
    /// discard them, and still compare every nested key and primitive value.
    private static func normalized(_ value: Any, session: Bool) throws -> Any {
        guard session else { return value }
        guard var document = value as? [String: Any], var state = document["state"] as? [String: Any],
              let pairs = state["commandResultsByID"] as? [Any], pairs.count.isMultiple(of: 2) else {
            throw Failure.unsupported
        }
        var seen = Set<UUID>(), results: [String: Any] = [:]
        for offset in stride(from: 0, to: pairs.count, by: 2) {
            guard let key = pairs[offset] as? String, let id = UUID(uuidString: key), seen.insert(id).inserted else {
                throw Failure.unsupported
            }
            results[key] = pairs[offset + 1]
        }
        state["commandResultsByID"] = results.keys.sorted().flatMap { [$0, results[$0]!] }
        document["state"] = state
        return document
    }

    static func inspectOriginalTokens(_ bytes: Data) throws {
        guard bytes.count <= maximumBytes else { throw Failure.unsupported }
        try bytes.withUnsafeBytes { raw in
            guard let start = raw.baseAddress else { throw Failure.unsupported }
            var keys = JSONKeys(bytes: start, count: raw.count)
            try keys.inspect()
        }
    }

    private static func exactlyCovered(_ source: Any, by target: Any) -> Bool {
        if let source = source as? [String: Any] {
            guard let target = target as? [String: Any] else { return false }
            return source.allSatisfy { key, value in target[key].map { exactlyCovered(value, by: $0) } ?? false }
        }
        if let source = source as? [Any] {
            guard let target = target as? [Any], source.count == target.count else { return false }
            return zip(source, target).allSatisfy { exactlyCovered($0, by: $1) }
        }
        if let source = source as? NSNumber, let target = target as? NSNumber {
            return (CFGetTypeID(source) == CFBooleanGetTypeID()) == (CFGetTypeID(target) == CFBooleanGetTypeID())
                && source == target
        }
        if let source = source as? String, let target = target as? String { return source == target }
        return source is NSNull && target is NSNull
    }

    static func inspect(_ bytes: Data, role: M3RetentionCopyRole,
                        date: String?, proposalID: UUID? = nil) throws -> M3RetentionCopyEntry.Payload? {
        do {
            guard bytes.count <= maximumBytes else { throw Failure.unsupported }
            if [.configuration, .onboarding, .plan, .entitlement, .diagnostics,
                .legacySession, .authorityMarker, .proposal, .reminderLedger].contains(role) {
                // Dictionary-based decoders discard duplicate keys before a
                // round-trip check can see their hidden payload. Inspect the
                // original tokens first; escaped-equivalent keys count too.
                try inspectOriginalTokens(bytes)
            }
            switch role {
            case .configuration:
                try checkFields(bytes, value: FileGentleLoopConfigurationStore.decodeConfiguration(from: bytes))
            case .onboarding:
                try checkFields(bytes, value: FileOnboardingProgressStore.decodeProgress(from: bytes))
            case .plan:
                guard let date, let day = SelectedDayPlanDate(iso8601Date: date) else { throw Failure.unsupported }
                _ = try FileSelectedDayPlanStore.decodePlan(from: bytes, expectedDate: day)
                let document = try JSONDecoder().decode(PlanDocument.self, from: bytes)
                try checkFields(bytes, value: document)
            case .entitlement:
                let value = try JSONDecoder().decode(EntitlementLedger.self, from: bytes)
                guard value.schemaVersion == EntitlementLedger.currentSchemaVersion else { throw Failure.unsupported }
                try EntitlementLedgerValidator.validate(value)
                try checkFields(bytes, value: value)
            case .diagnostics:
                let value = try JSONDecoder().decode([LocalDiagnosticEntry].self, from: bytes)
                guard value.allSatisfy({ validDate($0.dayBucket) }) else { throw Failure.unsupported }
                try checkFields(bytes, value: value)
            case .legacySession:
                // Decode with the real legacy milliseconds codec, never the
                // repository's default-date encoding. No retention is performed.
                let value = try FileSessionSnapshotStore.decodeSnapshot(from: bytes)
                try checkFields(bytes, value: value, milliseconds: true)
                return .supportedHistoryAndRuntime
            case .proposal:
                guard let proposalID else { throw Failure.unsupported }
                let encoded = try PlanProposalService.inspectStoredEnvelope(from: bytes, expectedID: proposalID)
                try checkFields(bytes, encoded: encoded)
                // Request, proposed blocks and before/after summaries retain
                // nested authored copies. Recognition does not classify their
                // history or prove a proposal hash/receipt or current authority.
                return .supportedHistoryAndRuntime
            case .reminderLedger:
                guard let date, let day = SelectedDayPlanDate(iso8601Date: date) else { throw Failure.unsupported }
                let document = try FileSelectedDayPlanReminderOccurrenceStore.decodeDocument(from: bytes)
                var transitions = Set<[UUID]>()
                for occurrence in document.occurrences {
                    guard occurrence.date == day,
                          (0..<Int.max).contains(occurrence.planRevision),
                          occurrence.sourceBlockID != occurrence.nextBlockID,
                          transitions.insert([occurrence.sourceBlockID, occurrence.nextBlockID]).inserted,
                          (1...1_439).contains(occurrence.reminderGraceMinutes),
                          occurrence.latestMinute.map({ (0..<1_440).contains($0) }) ?? true
                    else { throw Failure.unsupported }
                    let status = occurrence.transitionStatus
                    let expectedCurrent = status == .startedNext ? occurrence.nextBlockID : occurrence.sourceBlockID
                    guard occurrence.currentBlockID == expectedCurrent else { throw Failure.unsupported }
                    switch occurrence.phase {
                    case .headsUpDelivered:
                        guard status == .headsUpDelivered else { throw Failure.unsupported }
                    case .pending:
                        guard status == .pending else { throw Failure.unsupported }
                    case .finalDelivered:
                        guard status == .pendingAfterFinalReminder else { throw Failure.unsupported }
                    case .resolved:
                        guard [.startedNext, .skippedNext, .continuedByUser].contains(status) else { throw Failure.unsupported }
                    }
                }
                try checkFields(bytes, value: document)
                // Matching a saved plan, transition timing, stale revisions and
                // nested runtime/history retention remain independent proofs.
                return .supportedHistoryAndRuntime
            case .authorityMarker:
                let value = try JSONDecoder().decode(AuthorityMarker.self, from: bytes)
                guard value.schemaVersion == 1, value.storeFilename == "gentle-loop-v1.sqlite" else { throw Failure.unsupported }
                try checkFields(bytes, value: value)
            case .lock:
                guard bytes.isEmpty else { throw Failure.unsupported }
                return .coordination
            default:
                // Reset/retention envelopes and all SQLite
                // pages still need independent validation/provenance. A plausible
                // filename or JSON header is deliberately insufficient.
                return nil
            }
            return .supportedPreservedData
        } catch { throw Failure.unsupported }
    }

    private struct PlanDocument: Codable { let schemaVersion: Int; let plan: SelectedDayPlan }
    private struct AuthorityMarker: Codable { let schemaVersion: Int; let storeFilename: String }

    private static func checkFields<T: Encodable>(_ original: Data, value: T, milliseconds: Bool = false) throws {
        let encoder = JSONEncoder()
        if milliseconds { encoder.dateEncodingStrategy = .millisecondsSince1970 }
        let encoded = try encoder.encode(value)
        try checkFields(original, encoded: encoded, session: value is SessionSnapshot)
    }

    private static func checkFields(_ original: Data, encoded: Data, session: Bool = false) throws {
        let source = try normalized(JSONSerialization.jsonObject(with: original, options: [.fragmentsAllowed]), session: session)
        let target = try normalized(JSONSerialization.jsonObject(with: encoded, options: [.fragmentsAllowed]), session: session)
        guard covered(source, by: target) else { throw Failure.unsupported }
    }

    private static func covered(_ source: Any, by target: Any) -> Bool {
        if let source = source as? [String: Any] {
            guard let target = target as? [String: Any] else { return false }
            return source.allSatisfy { key, value in target[key].map { covered(value, by: $0) } ?? false }
        }
        if let source = source as? [Any] {
            guard let target = target as? [Any], source.count == target.count else { return false }
            return zip(source, target).allSatisfy { covered($0, by: $1) }
        }
        // Primitive data remains inside a typed field validated by its codec.
        return !(target is [String: Any]) && !(target is [Any])
    }

    /// Only proves object-key uniqueness, not JSON/schema validity. Typed
    /// decoders and checkFields still validate the original bytes afterward.
    /// A bounded nesting depth also keeps adversarial inputs conservative.
    /// Every journal read scans every payload here, so it reads the bytes in
    /// place and allocates only for object keys.
    private struct JSONKeys {
        /// Valid for `count` bytes; every read is behind an offset check.
        let bytes: UnsafeRawPointer
        let count: Int
        var offset = 0

        init(bytes: UnsafeRawPointer, count: Int) {
            self.bytes = bytes
            self.count = count
        }

        private func byte(_ index: Int) -> UInt8 { bytes.load(fromByteOffset: index, as: UInt8.self) }

        mutating func inspect() throws {
            try value(depth: 0); whitespace()
            guard offset == count else { throw Failure.unsupported }
        }

        private mutating func value(depth: Int) throws {
            guard depth <= 128 else { throw Failure.unsupported }
            whitespace()
            guard offset < count else { throw Failure.unsupported }
            switch byte(offset) {
            case 123: // {
                offset += 1; whitespace()
                if consume(125) { return }
                var seen = Set<String>()
                while true {
                    whitespace()
                    guard try seen.insert(key()).inserted else { throw Failure.unsupported }
                    whitespace(); guard consume(58) else { throw Failure.unsupported }
                    try value(depth: depth + 1); whitespace()
                    if consume(125) { return }
                    guard consume(44) else { throw Failure.unsupported }
                }
            case 91: // [
                offset += 1; whitespace()
                if consume(93) { return }
                while true {
                    try value(depth: depth + 1); whitespace()
                    if consume(93) { return }
                    guard consume(44) else { throw Failure.unsupported }
                }
            case 34:
                _ = try stringToken()
            default:
                let start = offset
                scan: while offset < count {
                    switch byte(offset) {
                    case 9, 10, 13, 32, 44, 93, 125: break scan
                    default: offset += 1
                    }
                }
                guard offset > start else { throw Failure.unsupported }
            }
        }

        /// Escaped-equivalent keys must compare equal, so a key with an escape,
        /// or any byte outside printable ASCII, goes through the JSON parser.
        /// Any other key is exactly its own bytes.
        private mutating func key() throws -> String {
            let start = offset
            let literal = try stringToken()
            if literal {
                return String(decoding: UnsafeRawBufferPointer(start: bytes + start + 1, count: offset - start - 2),
                              as: UTF8.self)
            }
            let token = Data(bytes: bytes + start, count: offset - start)
            guard let key = try JSONSerialization.jsonObject(with: token, options: [.fragmentsAllowed]) as? String else {
                throw Failure.unsupported
            }
            return key
        }

        /// Moves past one string. True if it holds only printable ASCII and no
        /// escape.
        private mutating func stringToken() throws -> Bool {
            guard consume(34) else { throw Failure.unsupported }
            var literal = true
            while offset < count {
                let next = byte(offset); offset += 1
                if next == 34 { return literal }
                if next == 92 {
                    guard offset < count else { throw Failure.unsupported }
                    offset += 1 // Escaped quotes/backslashes are not structure.
                    literal = false
                } else if next < 32 || next > 126 {
                    literal = false
                }
            }
            throw Failure.unsupported
        }

        private mutating func whitespace() {
            while offset < count {
                switch byte(offset) {
                case 9, 10, 13, 32: offset += 1
                default: return
                }
            }
        }

        private mutating func consume(_ expected: UInt8) -> Bool {
            guard offset < count, byte(offset) == expected else { return false }
            offset += 1; return true
        }
    }
}
