#if DEBUG
import Darwin
import Foundation
import GentleLoopCore

enum LegacyMigrationLabError: Error {
    case unsafeExample, verificationFailed, busy, retryUnavailable
}

struct LegacyMigrationLabEvidence: Equatable, Sendable {
    let plannedCount: Int
    let actualCount: Int
    let quarantinedCount: Int
    let backupCount: Int
}

/// The only inputs are built-in synthetic examples. No URL or production store
/// can be supplied. The source and import copy live in one fresh owned temp root.
final class LegacyMigrationLabScenario {
    enum Example: Sendable { case clean, malformedHistory, brokenLinkage }

    let root: URL
    let sourceURL: URL
    let copyURL: URL
    private let ownershipToken = UUID().uuidString
    private let example: Example
    private let expectedFiles: [String: Data]
    private var removed = false
    private(set) var canRetry = false

    static let start = Date(timeIntervalSince1970: 1_789_376_400)
    static func id(_ number: Int) -> UUID {
        UUID(uuidString: String(format: "B3020000-0000-0000-0000-%012d", number))!
    }

    init(example: Example = .clean) throws {
        self.example = example
        expectedFiles = try Self.fixtureFiles(example: example)
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        root = temporary.appending(path: "GentleLoopLegacyMigrationLab-\(UUID().uuidString)")
        sourceURL = root.appending(path: "synthetic-source")
        copyURL = root.appending(path: "working-copy")
        // A fresh UUID directory must not preexist, and no caller chooses it.
        guard Darwin.mkdir(root.path, S_IRWXU) == 0 else {
            throw LegacyMigrationLabError.unsafeExample
        }
        do {
            try Data(ownershipToken.utf8).write(to: root.appending(path: ".lab-owner"))
            try FileManager.default.createDirectory(at: sourceURL, withIntermediateDirectories: false)
            for (name, bytes) in expectedFiles {
                let url = sourceURL.appending(path: name)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                       withIntermediateDirectories: true)
                try bytes.write(to: url)
            }
            try FileManager.default.copyItem(at: sourceURL, to: copyURL)
        } catch {
            try? clear()
            throw error
        }
    }

    deinit { try? clear() }

    /// This is the shipping JSON import path; fault injection only interrupts
    /// the existing path immediately before adoption, never after it.
    func migrate(failBeforeAdoption: Bool = false) throws -> LegacyMigrationLabEvidence {
        canRetry = false
        try validateOwnedTree()
        try verifySources()
        do {
            let opened = try M3DataBootstrap.open(
                dataRootURL: copyURL, now: Self.start.addingTimeInterval(660),
                fallbackTimeZone: TimeZone(secondsFromGMT: 0)!, makeID: UUID.init,
                fault: failBeforeAdoption ? .beforeAdoption : .none
            )
            let snapshot: M3DataSnapshot
            do {
                try opened.repository.validate()
                snapshot = try opened.repository.loadSnapshot()
                try verifyImported(snapshot)
                try opened.repository.shutdown()
            } catch {
                try? opened.repository.shutdown()
                throw error
            }
            guard let migration = opened.migration else {
                throw LegacyMigrationLabError.verificationFailed
            }
            let reopened = try M3DataBootstrap.open(
                dataRootURL: copyURL, now: Self.start.addingTimeInterval(720),
                fallbackTimeZone: TimeZone(secondsFromGMT: 0)!, makeID: UUID.init
            )
            do {
                guard reopened.migration == nil,
                      try reopened.repository.loadSnapshot() == snapshot else {
                    throw LegacyMigrationLabError.verificationFailed
                }
                try reopened.repository.shutdown()
            } catch {
                try? reopened.repository.shutdown()
                throw error
            }
            try verifySources()
            let backups = try verifiedBackupCount()
            guard migration.quarantinedRecordCount == snapshot.quarantine.count else {
                throw LegacyMigrationLabError.verificationFailed
            }
            return LegacyMigrationLabEvidence(
                plannedCount: snapshot.plannedOccurrences.count,
                actualCount: snapshot.actualIntervals.count,
                quarantinedCount: snapshot.quarantine.count, backupCount: backups
            )
        } catch M3DataBootstrapError.injectedFailure where failBeforeAdoption {
            // Retry is offered only after proving rollback and unchanged copies.
            try verifySources()
            try verifyNoAdoption()
            guard try verifiedBackupCount() > 0 else {
                throw LegacyMigrationLabError.verificationFailed
            }
            canRetry = true
            throw M3DataBootstrapError.injectedFailure
        }
    }

    func retry() throws -> LegacyMigrationLabEvidence {
        guard canRetry else { throw LegacyMigrationLabError.retryUnavailable }
        return try migrate()
    }

    func clear() throws {
        guard !removed else { return }
        try validateOwnedTree()
        try FileManager.default.removeItem(at: root)
        removed = true
        canRetry = false
    }

    func verifySources() throws {
        try validateOwnedTree()
        guard try Self.files(in: sourceURL) == expectedFiles else {
            throw LegacyMigrationLabError.unsafeExample
        }
        for (name, bytes) in expectedFiles {
            guard try Data(contentsOf: copyURL.appending(path: name)) == bytes else {
                throw LegacyMigrationLabError.unsafeExample
            }
        }
        // Only this fixed sample is supported. Unknown source/retention evidence
        // must never be silently ignored by a Lab demonstration.
        let allowed = Set(expectedFiles.keys.compactMap { $0.split(separator: "/").first.map(String.init) })
            .union(["legacy-json-backups", ".selected-day-plans-v1.lock", ".gentle-loop-v1.lock",
                    M3DataBootstrap.storeFilename, M3DataBootstrap.authorityMarkerFilename])
        let names = try FileManager.default.contentsOfDirectory(atPath: copyURL.path)
        guard names.allSatisfy({ allowed.contains($0) }) else {
            throw LegacyMigrationLabError.unsafeExample
        }
        let planRoot = copyURL.appending(path: "selected-day-plans-v1")
        let expectedPlans = expectedFiles.reduce(into: [String: Data]()) { result, entry in
            if entry.key.hasPrefix("selected-day-plans-v1/") {
                result[String(entry.key.dropFirst("selected-day-plans-v1/".count))] = entry.value
            }
        }
        guard try Self.files(in: planRoot) == expectedPlans else {
            throw LegacyMigrationLabError.unsafeExample
        }
    }

    func verifyNoAdoption() throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: copyURL.path)
        guard !names.contains(M3DataBootstrap.storeFilename),
              !names.contains(M3DataBootstrap.authorityMarkerFilename),
              !names.contains(where: { $0.contains(".migration-") }) else {
            throw LegacyMigrationLabError.verificationFailed
        }
    }

    private func verifiedBackupCount() throws -> Int {
        let backups = try FileManager.default.contentsOfDirectory(
            at: copyURL.appending(path: "legacy-json-backups"), includingPropertiesForKeys: nil
        )
        for backup in backups {
            guard try Self.files(in: backup) == expectedFiles else {
                throw LegacyMigrationLabError.verificationFailed
            }
        }
        return backups.count
    }

    private func validateOwnedTree() throws {
        guard !removed, root.resolvingSymlinksInPath().path == root.path,
              root.deletingLastPathComponent().path == FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path,
              root.lastPathComponent.hasPrefix("GentleLoopLegacyMigrationLab-") else {
            throw LegacyMigrationLabError.unsafeExample
        }
        // Check symlinks before any read, import or recursive removal.
        _ = try Self.files(in: root)
        guard try Data(contentsOf: root.appending(path: ".lab-owner")) == Data(ownershipToken.utf8) else {
            throw LegacyMigrationLabError.unsafeExample
        }
    }

    private static func files(in directory: URL) throws -> [String: Data] {
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey]
        let values = try directory.resourceValues(forKeys: keys)
        guard values.isSymbolicLink != true, values.isDirectory == true else {
            throw LegacyMigrationLabError.unsafeExample
        }
        var result: [String: Data] = [:]
        for child in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) {
            let properties = try child.resourceValues(forKeys: keys)
            guard properties.isSymbolicLink != true else { throw LegacyMigrationLabError.unsafeExample }
            if properties.isDirectory == true {
                for (name, data) in try files(in: child) { result[child.lastPathComponent + "/" + name] = data }
            } else {
                guard properties.isRegularFile == true else { throw LegacyMigrationLabError.unsafeExample }
                result[child.lastPathComponent] = try Data(contentsOf: child)
            }
        }
        return result
    }

    private func verifyImported(_ snapshot: M3DataSnapshot) throws {
        let decoder = JSONDecoder()
        let sourceSession = try FileSessionSnapshotStore.decodeSnapshot(
            from: Self.fixtureFiles(example: .clean)["session-v1.json"]!
        )
        guard snapshot.plannedOccurrences.sorted(by: { $0.startsAt < $1.startsAt }) == Self.plan.blocks.map({
            M3PlannedOccurrence(occurrenceID: $0.id, dateKey: "2026-09-14", planRevision: 1,
                                kind: $0.kind == .focus ? .focus : .rest,
                                startsAt: Self.start.addingTimeInterval(Double($0.startMinute - 540) * 60),
                                endsAt: Self.start.addingTimeInterval(Double($0.endMinute - 540) * 60),
                                anchorTimeZoneIdentifier: "GMT")
        }), snapshot.planDocuments.count == 1,
        try decoder.decode(SelectedDayPlan.self, from: snapshot.planDocuments[0].payload) == Self.plan,
        let runtime = snapshot.runtime,
        try decoder.decode(GentleLoopConfiguration.self, from: runtime.configuration) == Self.configuration,
        let sessionData = runtime.session,
        try decoder.decode(SessionSnapshot.self, from: sessionData).state.activeIntent == sourceSession.state.activeIntent,
        runtime.activeExecutionID == Self.id(3), snapshot.deviceIdentities.map(\.deviceID) == [runtime.deviceID],
        snapshot.actualIntervals.contains(where: { $0.executionID == Self.id(3) && $0.startedAt == Self.start.addingTimeInterval(600) && $0.endedAt == nil }),
        snapshot.actualIntervals.count == (example == .malformedHistory ? 1 : 2),
        snapshot.quarantine.count == (example == .malformedHistory ? 1 : 0),
        snapshot.retentionState == nil else { throw LegacyMigrationLabError.verificationFailed }
        if example == .clean {
            guard try decoder.decode(SessionSnapshot.self, from: sessionData) == sourceSession,
                  snapshot.actualIntervals.contains(where: { $0.executionID == Self.id(4) && $0.startedAt == Self.start.addingTimeInterval(60) && $0.endedAt == Self.start.addingTimeInterval(300) }) else {
                throw LegacyMigrationLabError.verificationFailed
            }
        }
    }

    static var configuration: GentleLoopConfiguration {
        GentleLoopConfiguration(workdayRules: Weekday.allCases.map {
            WorkdayRule(id: id(10 + $0.rawValue), revision: 0, weekday: $0, enabled: true,
                        localStartTime: LocalTime(hour: 9, minute: 0), localEndTime: LocalTime(hour: 17, minute: 0))
        }, routineCadence: .recommended, scheduleRules: [])
    }

    static var plan: SelectedDayPlan {
        SelectedDayPlan(date: .init(year: 2026, month: 9, day: 14), revision: 1, blocks: [
            .init(id: id(1), kind: .focus, startMinute: 540, endMinute: 570, note: "Example Focus"),
            .init(id: id(2), kind: .rest, startMinute: 570, endMinute: 575, note: "Example Rest"),
        ])
    }

    private static func fixtureFiles(example: Example) throws -> [String: Data] {
        let active = Intent(id: id(3), kind: .focus, source: .manual,
                            clockAnchor: anchor(offset: 600, duration: 1_200),
                            workdayInstanceID: nil,
                            routineOccurrenceID: example == .brokenLinkage ? id(99) : nil)
        let completed = CompletedIntent(intent: Intent(id: id(4), kind: .focus, source: .manual,
                                                       clockAnchor: anchor(offset: 60, duration: 240)),
                                        endedAt: start.addingTimeInterval(300), reason: .completed)
        let reading = ClockReading(wallTime: start.addingTimeInterval(660),
                                   continuousTime: .init(scopeID: id(5), seconds: 660))
        let session = SessionSnapshot(
            state: SessionState(activeIntent: active, automation: .running, completedIntents: [completed],
                                routineCompletedFocusCount: 0, commandResultsByID: [:]),
            lastDurableObservation: reading, greatestTrustedWallTime: reading.wallTime,
            processLifecycle: .running, timeZoneIdentifier: "GMT"
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let sessionEncoder = JSONEncoder()
        sessionEncoder.outputFormatting = [.sortedKeys]
        sessionEncoder.dateEncodingStrategy = .millisecondsSince1970
        var sessionBytes = try sessionEncoder.encode(session)
        if example == .malformedHistory {
            var object = try JSONSerialization.jsonObject(with: sessionBytes) as! [String: Any]
            var state = object["state"] as! [String: Any]
            state["completedIntents"] = [["malformed": true]]
            object["state"] = state
            sessionBytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        }
        return ["configuration-v1.json": try encoder.encode(configuration),
                "session-v1.json": sessionBytes,
                "selected-day-plans-v1/selected-day-2026-09-14.json": try encoder.encode(LegacyPlanDocument(
                    schemaVersion: FileSelectedDayPlanStore.currentSchemaVersion, plan: plan
                ))]
    }

    private struct LegacyPlanDocument: Encodable {
        let schemaVersion: Int
        let plan: SelectedDayPlan
    }

    private static func anchor(offset: Double, duration: Double) -> IntentClockAnchor {
        IntentClockAnchor(wallStartedAt: start.addingTimeInterval(offset),
                          continuousStartedAt: .init(scopeID: id(5), seconds: offset), plannedDuration: duration)
    }
}
#endif
