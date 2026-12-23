import Foundation

import GentleLoopCore

public enum SchedulePreviewBlockKind:
    String,
    CaseIterable,
    Equatable,
    Sendable
{
    case focus
    case rest
}

public enum SchedulePreviewStartPolicy:
    String,
    CaseIterable,
    Equatable,
    Sendable
{
    case askFirst
    case automatic
}

public struct SchedulePreviewWorkday: Equatable, Sendable {
    public var enabled: Bool
    public var startMinute: Int
    public var endMinute: Int

    public init(
        enabled: Bool,
        startMinute: Int,
        endMinute: Int
    ) {
        self.enabled = enabled
        self.startMinute = startMinute
        self.endMinute = endMinute
    }

    public func contains(startMinute: Int, endMinute: Int) -> Bool {
        enabled
            && startMinute >= self.startMinute
            && endMinute <= self.endMinute
            && startMinute < endMinute
    }
}

public struct SchedulePreviewDay: Equatable, Identifiable, Sendable {
    public var id: Weekday { weekday }

    public let weekday: Weekday
    public let date: Date
    public var workday: SchedulePreviewWorkday

    public init(
        weekday: Weekday,
        date: Date,
        workday: SchedulePreviewWorkday
    ) {
        self.weekday = weekday
        self.date = date
        self.workday = workday
    }
}

public struct SchedulePreviewBlock: Equatable, Identifiable, Sendable {
    public let id: UUID
    public var weekday: Weekday
    public var kind: SchedulePreviewBlockKind?
    public var startMinute: Int
    public var endMinute: Int
    public var policy: SchedulePreviewStartPolicy
    public var graceMinutes: Int
    public var note: String

    public init(
        id: UUID,
        weekday: Weekday,
        kind: SchedulePreviewBlockKind?,
        startMinute: Int,
        endMinute: Int,
        policy: SchedulePreviewStartPolicy,
        graceMinutes: Int,
        note: String
    ) {
        self.id = id
        self.weekday = weekday
        self.kind = kind
        self.startMinute = startMinute
        self.endMinute = endMinute
        self.policy = policy
        self.graceMinutes = graceMinutes
        self.note = note
    }
}

public struct SchedulePreviewState: Equatable, Sendable {
    public var days: [SchedulePreviewDay]
    public var blocks: [SchedulePreviewBlock]
    public var selectedBlockID: UUID?

    public init(
        days: [SchedulePreviewDay],
        blocks: [SchedulePreviewBlock],
        selectedBlockID: UUID?
    ) {
        self.days = days
        self.blocks = blocks
        self.selectedBlockID = selectedBlockID
    }

    public var selectedBlock: SchedulePreviewBlock? {
        guard let selectedBlockID else {
            return nil
        }
        return blocks.first { $0.id == selectedBlockID }
    }

    @discardableResult
    public mutating func createDraft(
        on weekday: Weekday,
        at startMinute: Int,
        id: UUID = UUID()
    ) -> Bool {
        let endMinute = startMinute + 30
        guard
            startMinute.isMultiple(of: 15),
            let day = days.first(where: { $0.weekday == weekday }),
            day.workday.contains(
                startMinute: startMinute,
                endMinute: endMinute
            ),
            blocks.allSatisfy({ block in
                block.weekday != weekday
                    || startMinute < block.startMinute
                    || startMinute >= block.endMinute
            })
        else {
            return false
        }

        let block = SchedulePreviewBlock(
            id: id,
            weekday: weekday,
            kind: nil,
            startMinute: startMinute,
            endMinute: endMinute,
            policy: .askFirst,
            graceMinutes: 5,
            note: ""
        )
        blocks.append(block)
        selectedBlockID = id
        return true
    }

    public mutating func selectBlock(id: UUID) {
        guard blocks.contains(where: { $0.id == id }) else {
            return
        }
        selectedBlockID = id
    }

    @discardableResult
    public mutating func deleteSelectedBlock() -> Bool {
        guard
            let selectedBlockID,
            let index = blocks.firstIndex(where: {
                $0.id == selectedBlockID
            })
        else {
            return false
        }
        blocks.remove(at: index)
        self.selectedBlockID = nil
        return true
    }

    public static func m1Fixture() -> SchedulePreviewState {
        let weekdays: [Weekday] = [
            .monday,
            .tuesday,
            .wednesday,
            .thursday,
            .friday,
            .saturday,
            .sunday,
        ]
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let monday = calendar.date(from: DateComponents(
            year: 2026,
            month: 8,
            day: 10,
            hour: 12
        ))!
        let days = weekdays.enumerated().map { index, weekday in
            SchedulePreviewDay(
                weekday: weekday,
                date: calendar.date(
                    byAdding: .day,
                    value: index,
                    to: monday
                )!,
                workday: SchedulePreviewWorkday(
                    enabled: index < 5,
                    startMinute: 9 * 60,
                    endMinute: 20 * 60
                )
            )
        }
        let blocks = [
            fixtureBlock(
                suffix: "01",
                weekday: .monday,
                kind: .focus,
                start: 9 * 60 + 30,
                end: 11 * 60,
                policy: .askFirst,
                grace: 5,
                note: "Weekly planning"
            ),
            fixtureBlock(
                suffix: "02",
                weekday: .monday,
                kind: .rest,
                start: 12 * 60,
                end: 12 * 60 + 45,
                policy: .automatic,
                grace: 0,
                note: "Lunch"
            ),
            fixtureBlock(
                suffix: "03",
                weekday: .tuesday,
                kind: .focus,
                start: 13 * 60,
                end: 15 * 60,
                policy: .askFirst,
                grace: 10,
                note: "Project work"
            ),
            fixtureBlock(
                suffix: "04",
                weekday: .wednesday,
                kind: .rest,
                start: 15 * 60,
                end: 15 * 60 + 30,
                policy: .askFirst,
                grace: 5,
                note: "Walk"
            ),
            fixtureBlock(
                suffix: "05",
                weekday: .thursday,
                kind: .focus,
                start: 10 * 60,
                end: 12 * 60,
                policy: .automatic,
                grace: 0,
                note: "Deep work"
            ),
            fixtureBlock(
                suffix: "06",
                weekday: .friday,
                kind: .rest,
                start: 16 * 60,
                end: 16 * 60 + 30,
                policy: .askFirst,
                grace: 5,
                note: "Weekly close"
            ),
        ]

        return SchedulePreviewState(
            days: days,
            blocks: blocks,
            selectedBlockID: blocks.first?.id
        )
    }

    private static func fixtureBlock(
        suffix: String,
        weekday: Weekday,
        kind: SchedulePreviewBlockKind,
        start: Int,
        end: Int,
        policy: SchedulePreviewStartPolicy,
        grace: Int,
        note: String
    ) -> SchedulePreviewBlock {
        SchedulePreviewBlock(
            id: UUID(
                uuidString:
                    "00000000-0000-0000-0000-0000000000\(suffix)"
            )!,
            weekday: weekday,
            kind: kind,
            startMinute: start,
            endMinute: end,
            policy: policy,
            graceMinutes: grace,
            note: note
        )
    }
}
