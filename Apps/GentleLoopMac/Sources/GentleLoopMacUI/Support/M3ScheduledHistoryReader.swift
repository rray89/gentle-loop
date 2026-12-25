import Darwin
import Foundation
import GentleLoopCore

/// One recorded interval of a scheduled-breaks day, as History shows it.
struct M3ScheduledHistoryInterval: Equatable, Sendable {
    let executionID: UUID
    let kind: M3ActualKind
    let start: Date
    let end: Date
    /// The current interval of the run the executor is carrying on now,
    /// shown up to the time it was read, or to where the run will close it
    /// (its kernel boundary, a pause or a handoff) if that came first.
    let isOpen: Bool
    /// The day's run that recorded it; 0 for time recorded while reminders
    /// were paused, when no run was open.
    let generation: Int
    /// Idle because reminders were paused for the day, not a gap in the plan.
    var remindersPaused = false
    /// The run's own record of it, for Today; nil for paused time.
    var source: M3ActualInterval? = nil
}

/// The run the scheduled executor in this process is carrying on now: open,
/// not closing or handed off, and its producer still acting on it. It is the
/// executor's own state in memory; nothing is read from or written to disk.
struct M3ScheduledExecutingRun: Equatable, Sendable {
    let run: M3IsolatedLegacyHandover.RunName
    /// The run acts no later than this: a pause closes it at the end of the
    /// block in progress, a handoff at the end of the Rest in progress.
    let endsBy: Date?
}

/// What scheduled breaks recorded against one local day's workday, from every
/// run that recorded it: the day's own runs and an earlier day's run that
/// followed into it. Intervals are ordered and do not overlap: where a later
/// run recorded time an earlier run already recorded, the earlier run's
/// record is kept.
struct M3ScheduledHistoryDay: Equatable, Sendable {
    let dayKey: String
    let intervals: [M3ScheduledHistoryInterval]
    /// The span of the workdays the intervals were recorded against.
    let workdayStart: Date?
    let workdayEnd: Date?
    /// Runs that could not be read and may hold the day's records: the day's
    /// own, and the last earlier day's run when no run opened since. Their
    /// time is missing.
    let unreadableRunCount: Int
    /// Intervals with no recorded end that are not their open run's current
    /// interval: a run that was stopped, force-quit or not taken over, or an
    /// interval a running run left behind. Each is shown only up to the last
    /// time its run recorded it open, if after its start; the rest has no
    /// evidence and is left out, not counted.
    let omittedOpenIntervalCount: Int
    /// The answers its Ask First prompts got, or that they got none.
    var outcomes: [M3AskFirstOutcomeEvent] = []

    var hasRecords: Bool { !intervals.isEmpty }
    /// History shows the day from these records: it has some, or a run left
    /// time on it with no evidence, which is shown as incomplete rather than
    /// hidden. A day with nothing recorded, or whose records Clear History
    /// removed, is not.
    var isShownInHistory: Bool { hasRecords || omittedOpenIntervalCount > 0 }
    var isIncomplete: Bool { unreadableRunCount > 0 || omittedOpenIntervalCount > 0 }

    func duration(of kind: M3ActualKind) -> TimeInterval {
        intervals.filter { $0.kind == kind }.reduce(0) { $0 + $1.end.timeIntervalSince($1.start) }
    }

    /// The part of Idle for which reminders were paused.
    var remindersPausedDuration: TimeInterval {
        intervals.filter(\.remindersPaused).reduce(0) { $0 + $1.end.timeIntervalSince($1.start) }
    }

    var trackedDuration: TimeInterval {
        intervals.reduce(0) { $0 + $1.end.timeIntervalSince($1.start) }
    }
}

/// Reads the actual intervals scheduled breaks recorded, from the per-day run
/// stores beside the calendar, for History and Today. It never writes.
///
/// Every run is opened as a `.command` peer: no owner lock, a shared call gate
/// and a shared attachment lock, each taken without waiting and released
/// before the read returns, and a read-only SQLite store. It is MainActor
/// isolated like the executor, so a read never runs while an executor command
/// is in progress in this process. Runs being retired by Clear History, and
/// days already retired, are not read.
///
/// An interval with no recorded end reaches the time of the read only while
/// it is the current interval of the run the executor is carrying on now
/// (`executingRun`: its producer still acts, so a blocked run or one waiting
/// for its detach to be retried does not count), whose owner lock is held
/// (probed with a shared lock taken without waiting, on a descriptor of its
/// own, and released at once) and which has no stop record. Otherwise it ends
/// at the last time its run's own commits recorded it open.
@MainActor
final class M3ScheduledHistoryReader {
    typealias RunName = M3IsolatedLegacyHandover.RunName

    let calendarDirectory: URL
    /// The calendar the runs must be linked from. Nil accepts any calendar.
    let calendar: StorageRootStamp?
    /// Clear History's persisted cutoff. A read that cannot learn it shows nothing.
    private let historyCutoff: @MainActor () throws -> Date?
    /// The run the executor in this process is carrying on now, if any.
    private let executingRun: @MainActor () -> M3ScheduledExecutingRun?
    /// The time reminders were paused, as of a moment.
    private let pauses: @MainActor (Date) -> [RemindersPauseInterval]
    private var cache: [String: CachedRun] = [:]

    private struct FileKey: Equatable {
        let device: Int32, inode: UInt64, size: Int64
        let modified: Int, modifiedNanos: Int, changed: Int, changedNanos: Int
    }

    private struct CachedRun {
        let link: FileKey
        let store: FileKey
        let record: RunRecord
    }

    /// What one run recorded, as read from its store.
    private struct RunRecord {
        let destination: M3NativeRootIdentity
        let intervals: [M3ActualInterval]
        let outcomes: [M3AskFirstOutcomeEvent]
        /// The last time each interval was recorded open by a commit of the run.
        let lastOpenAt: [UUID: Date]
        /// The interval the run's latest commit left open.
        let current: UUID?
        /// Where the run's own kernel closes that interval: its block's end,
        /// a Rest's extended end, or another edge of the kernel's choosing.
        /// Only while the run is interactive, and never for Away or
        /// Unavailable, which last until presence changes.
        let currentEndsBy: Date?

        init(destination: M3NativeRootIdentity, snapshot: M3DataSnapshot) {
            self.destination = destination
            intervals = snapshot.actualIntervals
            // Only explains the day in Today: an unreadable one is left out.
            outcomes = ((try? M3AskFirstOutcomeEvent.all(in: snapshot.actionEvents)) ?? []).map(\.1)
            var lastOpenAt: [UUID: Date] = [:]
            var latest: (ordinal: Int, open: UUID?)?
            for event in snapshot.actionEvents where event.kind == M3NativeWire.commitKind {
                guard let payload = event.payload,
                      let commit = try? M3NativeWire.decode(M3NativeSessionCommit.self, payload) else { continue }
                let checkpoint = commit.checkpoint
                if let open = checkpoint.openExecutionID {
                    lastOpenAt[open] = max(lastOpenAt[open] ?? checkpoint.at, checkpoint.at)
                }
                if latest.map({ commit.ordinal > $0.ordinal }) ?? true {
                    latest = (commit.ordinal, checkpoint.openExecutionID)
                }
            }
            self.lastOpenAt = lastOpenAt
            current = latest?.open
            var bound: Date?
            if let open = snapshot.actualIntervals.first(where: { $0.executionID == latest?.open && $0.endedAt == nil }),
               open.kind != .away, open.kind != .unavailable,
               let audit = try? M3NativeReceiptAuthority.audit(snapshot),
               audit.latest.checkpoint.openExecutionID == open.executionID,
               audit.latest.lifecycleState?.mode == .interactive {
                bound = try? M3NativeTemporalFrontier.boundary(snapshot, prior: audit.latest, context: audit.context)
            }
            currentEndsBy = bound
        }
    }

    #if DEBUG
    /// How many run stores were opened, for tests of the cache.
    private(set) var storeReadsForTesting = 0
    #endif

    init(calendarDirectory: URL, calendar: StorageRootStamp?,
         historyCutoff: @escaping @MainActor () throws -> Date?,
         executingRun: @escaping @MainActor () -> M3ScheduledExecutingRun?,
         pauses: @escaping @MainActor (Date) -> [RemindersPauseInterval] = { _ in [] }) {
        self.calendarDirectory = calendarDirectory
        self.calendar = calendar
        self.historyCutoff = historyCutoff
        self.executingRun = executingRun
        self.pauses = pauses
    }

    /// The local days, by storage key, with a linked run, a record of one or paused time.
    func recordedDayKeys() -> Set<String> {
        let runs = linkedRuns()
        return Set(runs.map(\.key)).union(runs.compactMap(record(of:)).flatMap {
            $0.intervals.compactMap { $0.workdaySnapshot?.localDayKey }
        }).union(pauses(.distantPast).map(\.dayKey))
    }

    func day(_ key: String, observedAt now: Date) -> M3ScheduledHistoryDay? {
        days([key], observedAt: now)[key]
    }

    /// The days among `keys` that scheduled breaks ran or recorded, with what
    /// they recorded. Records are grouped by the workday they were recorded
    /// against, not by the day their run opened on: a run opened on a day
    /// without a workday executes the next workday, so a day's records may be
    /// in an earlier day's run. A run never records a day before its own, and
    /// it has stopped recording before a run of a later day opens, so runs
    /// opened before the last day a run opened on before these days hold none
    /// of their records.
    func days(_ keys: some Sequence<String>, observedAt now: Date) -> [String: M3ScheduledHistoryDay] {
        let wanted = Set(keys)
        guard let first = wanted.min(), let last = wanted.max() else { return [:] }
        let linked = linkedRuns()
        let floor = linked.map(\.key).filter { $0 < first }.max()
        let runs = linked.filter { run in run.key <= last && floor.map { run.key >= $0 } ?? true }
        let paused = pauses(now).filter { wanted.contains($0.dayKey) }
        guard !runs.isEmpty || !paused.isEmpty else { return [:] }
        let cutoff: Date?
        do { cutoff = try historyCutoff() } catch { return [:] }
        let recorded = runs.isEmpty ? [:]
            : read(wanted, runs: runs, cutoff: cutoff, executing: executingRun(), now: now)
        return Self.adding(paused, to: recorded, cutoff: cutoff, now: now)
    }

    /// Adds the time reminders were paused. A run records none of it: it
    /// closed before, and the next one can only record that it was not there
    /// (Unavailable or Unknown). The pause's own record takes that place;
    /// anything else a run recorded is kept.
    private static func adding(_ pauses: [RemindersPauseInterval], to days: [String: M3ScheduledHistoryDay],
                               cutoff: Date?, now: Date) -> [String: M3ScheduledHistoryDay] {
        var result = days
        for (key, entries) in Dictionary(grouping: pauses, by: \.dayKey) {
            let shown = entries.compactMap { entry -> M3ScheduledHistoryInterval? in
                let isCurrent = entry.state == .open && entry.end >= now
                if !isCurrent, let cutoff, entry.end <= cutoff { return nil }
                let start = max(entry.start, entry.workday.start), end = min(entry.end, entry.workday.end, now)
                guard start < end else { return nil }
                return .init(executionID: entry.id, kind: entry.kind, start: start, end: end,
                             isOpen: isCurrent && end == now, generation: 0, remindersPaused: entry.kind == .idle)
            }
            guard !shown.isEmpty else { continue }
            let day = days[key]
            let gaps = (day?.intervals ?? []).filter { $0.kind == .unavailable || $0.kind == .unknown }
            let kept = (day?.intervals ?? []).filter { $0.kind != .unavailable && $0.kind != .unknown }
            let added = shown.flatMap { subtracting(kept, from: $0) }
            let intervals = kept + added + gaps.flatMap { subtracting(added, from: $0) }
            result[key] = .init(dayKey: key, intervals: intervals.sorted { $0.start < $1.start },
                workdayStart: entries.map(\.workday.start).reduce(day?.workdayStart) { min($0 ?? $1, $1) },
                workdayEnd: entries.map(\.workday.end).reduce(day?.workdayEnd) { max($0 ?? $1, $1) },
                unreadableRunCount: day?.unreadableRunCount ?? 0,
                omittedOpenIntervalCount: day?.omittedOpenIntervalCount ?? 0,
                outcomes: day?.outcomes ?? [])
        }
        return result
    }

    // MARK: - Runs

    /// Every run whose link is in place, oldest first. A run whose link was
    /// moved into it is being retired by Clear History and is not read;
    /// `retired-history-*` and `retired-planning-seed-*` are not runs.
    private func linkedRuns() -> [RunName] {
        var info = stat()
        guard lstat(calendarDirectory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(),
              let names = try? FileManager.default.contentsOfDirectory(atPath: calendarDirectory.path) else { return [] }
        let present = Set(names)
        return names.compactMap { name -> RunName? in
            guard name.hasPrefix("native-day-"),
                  let run = RunName(suffix: String(name.dropFirst("native-day-".count))),
                  present.contains("native-link-" + run.linkName) else { return nil }
            return run
        }.sorted()
    }

    /// One day's records as they are gathered, run by run.
    private struct Gathered {
        var accepted: [M3ScheduledHistoryInterval] = []
        var seen = Set<UUID>()
        var workdays: [M3WorkdaySnapshot] = []
        var unreadable = 0, omitted = 0
        var outcomes: [M3AskFirstOutcomeEvent] = []
    }

    /// `runs` oldest first: a run opened on an earlier day is an earlier run.
    private func read(_ wanted: Set<String>, runs: [RunName], cutoff: Date?,
                      executing: M3ScheduledExecutingRun?, now: Date) -> [String: M3ScheduledHistoryDay] {
        var gathered: [String: Gathered] = [:]
        // A day a run opened on is shown even when it recorded nothing there.
        for run in runs where wanted.contains(run.key) { gathered[run.key] = gathered[run.key] ?? .init() }
        let opened = Set(runs.map(\.key)).sorted()
        for run in runs {
            guard let recorded = record(of: run) else {
                // Its records may be of its own day, or of later days until another run opened.
                let next = opened.first { $0 > run.key }
                for key in wanted where key >= run.key && next.map({ key < $0 }) ?? true {
                    gathered[key, default: .init()].unreadable += 1
                }
                continue
            }
            let carriedOn = executing?.run == run ? executing : nil
            var openByWriter: Bool?
            func writerHasItOpen() -> Bool {
                guard carriedOn != nil else { return false }
                if let openByWriter { return openByWriter }
                let value = isOpenByWriter(run, recorded)
                openByWriter = value
                return value
            }
            var fromRun: [String: [M3ScheduledHistoryInterval]] = [:]
            for interval in recorded.intervals.sorted(by: { $0.startedAt < $1.startedAt }) {
                guard let workday = interval.workdaySnapshot, wanted.contains(workday.localDayKey) else { continue }
                let key = workday.localDayKey
                if let cutoff, M3ActualDeletionRule.historyClear(cutoff: cutoff).authorizesRemoval(of: interval) { continue }
                let end: Date
                var isOpen = false
                if let ended = interval.endedAt {
                    end = ended
                } else if recorded.current == interval.executionID, let zone = TimeZone(identifier: workday.timeZoneIdentifier),
                          WorkdayCalendar.date(at: now, in: zone).storageKey == key,
                          writerHasItOpen() {
                    // The executing run's current interval, as far as it has gone.
                    // An end callback that runs late never takes it past where its kernel closes it.
                    end = min(now, workday.endsAt, carriedOn?.endsBy ?? now, recorded.currentEndsBy ?? now)
                    isOpen = true
                } else {
                    // Nothing carries it on: only the time its run recorded it open is shown.
                    gathered[key, default: .init()].omitted += 1
                    guard let lastOpen = recorded.lastOpenAt[interval.executionID] else { continue }
                    end = min(lastOpen, now, workday.endsAt)
                }
                guard interval.startedAt < end,
                      gathered[key, default: .init()].seen.insert(interval.executionID).inserted else { continue }
                gathered[key]?.workdays.append(workday)
                let candidate = M3ScheduledHistoryInterval(executionID: interval.executionID, kind: interval.kind,
                    start: interval.startedAt, end: end, isOpen: isOpen, generation: run.generation, source: interval)
                // An earlier run keeps the time it recorded.
                fromRun[key, default: []] += Self.subtracting(gathered[key]?.accepted ?? [], from: candidate)
            }
            for (key, intervals) in fromRun {
                gathered[key, default: .init()].accepted += intervals
                // An answer belongs to the day whose recorded workdays hold it.
                let workdays = gathered[key]?.workdays ?? []
                gathered[key]?.outcomes += recorded.outcomes.filter { outcome in
                    (cutoff.map { outcome.resolvedAt > $0 } ?? true)
                        && workdays.contains { $0.startsAt <= outcome.resolvedAt && outcome.resolvedAt <= $0.endsAt }
                }
            }
        }
        return gathered.reduce(into: [:]) { result, entry in
            let (key, day) = entry
            result[key] = .init(dayKey: key, intervals: day.accepted.sorted { $0.start < $1.start },
                workdayStart: day.workdays.map(\.startsAt).min(), workdayEnd: day.workdays.map(\.endsAt).max(),
                unreadableRunCount: day.unreadable, omittedOpenIntervalCount: day.omitted, outcomes: day.outcomes)
        }
    }

    private static func subtracting(_ earlier: [M3ScheduledHistoryInterval],
                                    from candidate: M3ScheduledHistoryInterval) -> [M3ScheduledHistoryInterval] {
        var pieces = [(candidate.start, candidate.end)]
        for covered in earlier {
            pieces = pieces.flatMap { piece -> [(Date, Date)] in
                guard covered.start < piece.1, covered.end > piece.0 else { return [piece] }
                var left: [(Date, Date)] = []
                if piece.0 < covered.start { left.append((piece.0, covered.start)) }
                if covered.end < piece.1 { left.append((covered.end, piece.1)) }
                return left
            }
        }
        return pieces.map {
            .init(executionID: candidate.executionID, kind: candidate.kind, start: $0.0, end: $0.1,
                  isOpen: candidate.isOpen && $0.1 == candidate.end, generation: candidate.generation,
                  remindersPaused: candidate.remindersPaused, source: candidate.source)
        }
    }

    /// Whether the run's own writer has it open now: its owner lock is held
    /// and it was not stopped. Joined as a peer, like a read. A run whose
    /// state cannot be learned counts as not open.
    private func isOpenByWriter(_ run: RunName, _ recorded: RunRecord) -> Bool {
        guard !abandonmentExists(run),
              let admission = try? StorageRootAdmission.join(at: run.dayURL(in: calendarDirectory), role: .command)
        else { return false }
        defer { try? admission.close() }
        return M3NativeRootIdentity(admission.stamp) == recorded.destination && admission.ownerIsPresent()
    }

    private func abandonmentExists(_ run: RunName) -> Bool {
        var info = stat()
        return lstat(calendarDirectory.appending(path: "native-abandoned-" + run.suffix + ".json").path, &info) == 0
    }

    // MARK: - One run, read-only

    /// What the run recorded, or nil when it cannot be read now. A run whose
    /// link and store are unchanged since it was last read is not reopened.
    private func record(of run: RunName) -> RunRecord? {
        let linkURL = run.linkURL(in: calendarDirectory)
        let root = run.dayURL(in: calendarDirectory)
        guard let linkKey = Self.fileKey(linkURL),
              let storeKey = Self.fileKey(root.appending(path: M3DataBootstrap.storeFilename)) else { return nil }
        if let cached = cache[run.suffix], cached.link == linkKey, cached.store == storeKey {
            return cached.record
        }
        cache[run.suffix] = nil
        do {
            let link: M3IsolatedLegacyHandover.Link = try Self.readLink(linkURL)
            guard link.day == run.key, Self.numbers(link, run) else { return nil }
            if let calendar {
                guard link.source.rootID == calendar.rootID, link.source.epoch == calendar.epoch,
                      link.source.generation <= calendar.generation else { return nil }
            }
            // A peer reader: no owner lock is taken, so the run's own writer is never excluded.
            guard let admission = try StorageRootAdmission.join(at: root, role: .command) else { return nil }
            defer { try? admission.close() }
            guard link.destination == M3NativeRootIdentity(admission.stamp) else { return nil }
            #if DEBUG
            storeReadsForTesting += 1
            #endif
            let record = RunRecord(destination: link.destination,
                snapshot: try CoreDataM3DataRepository.recordedCalendarSnapshot(admission: admission))
            // Cache only what was read from the store the key describes.
            if Self.fileKey(linkURL) == linkKey,
               Self.fileKey(root.appending(path: M3DataBootstrap.storeFilename)) == storeKey {
                cache[run.suffix] = .init(link: linkKey, store: storeKey, record: record)
            }
            return record
        } catch {
            return nil
        }
    }

    /// Version 1 links name only a day's first run; version 2 links carry the run's number.
    private static func numbers(_ link: M3IsolatedLegacyHandover.Link, _ run: RunName) -> Bool {
        switch link.version {
        case 1: link.generation == nil && run.generation == 0
        case 2: link.generation == run.generation
        default: false
        }
    }

    private struct UnreadableLink: Error {}

    private static func readLink<T: Codable>(_ url: URL) throws -> T {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw UnreadableLink() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, (1...4096).contains(info.st_size),
              let bytes = try handle.read(upToCount: 4097), bytes.count == info.st_size else {
            throw UnreadableLink()
        }
        return try M3NativeWire.decode(T.self, bytes)
    }

    private static func fileKey(_ url: URL) -> FileKey? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid() else { return nil }
        return .init(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                     modified: info.st_mtimespec.tv_sec, modifiedNanos: info.st_mtimespec.tv_nsec,
                     changed: info.st_ctimespec.tv_sec, changedNanos: info.st_ctimespec.tv_nsec)
    }
}
