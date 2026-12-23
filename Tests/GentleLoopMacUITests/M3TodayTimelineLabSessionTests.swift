#if DEBUG
import Foundation
import Testing
@testable import GentleLoopMacUI

@MainActor
struct M3TodayTimelineLabSessionTests {
    @Test("Each A21 example owns a detached private store and renders only its cached snapshot")
    func isolatedExamples() throws {
        var paths = Set<String>()
        for example in M3TodayTimelineLabSession.Example.allCases {
            let session = try M3TodayTimelineLabSession.openIsolated(example: example)
            defer { try? FileManager.default.removeItem(at: URL(fileURLWithPath: session.storePath).deletingLastPathComponent()) }
            #expect(paths.insert(session.storePath).inserted)
            #expect(session.storePath.contains("gentle-loop-a21-"))
            #expect(session.storePath.hasSuffix("a21-timeline.sqlite"))
            #expect(session.snapshotReadCount == 1)
            #expect(session.projectionCount == 1)
            if example == .missingEvidence {
                #expect(session.projection == nil)
                #expect(session.errorMessage == M3TodayTimelineError.incompleteCoverage.localizedDescription)
            } else {
                let projection = try #require(session.projection)
                let before = session.snapshot
                let original = try Data(contentsOf: URL(fileURLWithPath: session.storePath))
                for second in 0..<60 {
                    _ = projection.presentation(at: session.observedAt.addingTimeInterval(Double(second)))
                }
                #expect(session.snapshot == before)
                #expect(try Data(contentsOf: URL(fileURLWithPath: session.storePath)) == original)
                #expect(session.snapshotReadCount == 1)
                #expect(session.projectionCount == 1)
                let reopened = try CoreDataM3DataRepository.open(storeURL: URL(fileURLWithPath: session.storePath))
                defer { try? reopened.shutdown() }
                #expect(try reopened.loadSnapshot() == before)
            }
        }
    }

    @Test("Running playback catches up after hidden sampling stops; only explicit pause freezes it")
    func visibilityClock() {
        let origin = Date(timeIntervalSince1970: 1000)
        var clock = M3TodayTimelineLabClock(origin: origin)
        #expect(clock.now(uptime: 10) == origin)
        clock.setPlaying(true, uptime: 10)
        #expect(clock.now(uptime: 15) == origin.addingTimeInterval(5))
        // Hide at uptime 15. The view cancels its task without touching playback;
        // no clock sample occurs until the view is shown again at uptime 1020.
        #expect(clock.isPlaying)
        #expect(clock.now(uptime: 1020) == origin.addingTimeInterval(1010))
        clock.setPlaying(true, uptime: 1020)
        #expect(clock.now(uptime: 1021) == origin.addingTimeInterval(1011))

        // An explicit pause is different from hiding, including while hidden.
        clock.setPlaying(false, uptime: 1022)
        #expect(!clock.isPlaying)
        #expect(clock.elapsed == 1012)
        #expect(clock.now(uptime: 2022) == origin.addingTimeInterval(1012))
        clock.setPlaying(false, uptime: 2022)
        clock.setPlaying(true, uptime: 2030)
        #expect(clock.now(uptime: 2031) == origin.addingTimeInterval(1013))
    }

    @Test("Hidden playback catch-up updates the cached endpoint without rewriting completed facts")
    func hiddenEndpointCatchUp() throws {
        let session = try M3TodayTimelineLabSession.openIsolated(example: .extendedFocus)
        defer { try? FileManager.default.removeItem(at: URL(fileURLWithPath: session.storePath).deletingLastPathComponent()) }
        let projection = try #require(session.projection)
        var clock = M3TodayTimelineLabClock(origin: session.observedAt)
        clock.setPlaying(true, uptime: 10)
        let shown = try #require(projection.presentation(at: clock.now(uptime: 15)).openSegment)
        let caughtUp = try #require(projection.presentation(at: clock.now(uptime: 45)).openSegment)
        #expect(caughtUp.recordID == shown.recordID)
        #expect(caughtUp.source == shown.source)
        #expect(caughtUp.start == shown.start)
        #expect(caughtUp.end == shown.end.addingTimeInterval(30))
        #expect(projection.completedActual == session.projection?.completedActual)
        #expect(session.snapshotReadCount == 1 && session.projectionCount == 1)
        clock.setPlaying(false, uptime: 45)
        #expect(projection.presentation(at: clock.now(uptime: 1000)).openSegment == caughtUp)
    }
}
#endif
