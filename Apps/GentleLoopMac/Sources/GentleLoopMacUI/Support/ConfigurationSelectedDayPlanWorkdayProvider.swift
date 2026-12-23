import Foundation

import GentleLoopCore

/// Resolves a selected day's plan boundary from the persisted configuration at
/// commit time, so Schedule callers cannot validate a plan against invented or
/// stale Workday values.
struct ConfigurationSelectedDayPlanWorkdayProvider:
    SelectedDayPlanWorkdayProviding,
    Sendable
{
    private let loadConfiguration:
        @Sendable () throws -> GentleLoopConfiguration

    init(configurationStore: any GentleLoopConfigurationStoring) {
        loadConfiguration = {
            guard let configuration = try configurationStore.load() else {
                throw ConfigurationSelectedDayPlanWorkdayProviderError
                    .missingConfiguration
            }
            return configuration
        }
    }

    func workday(for date: SelectedDayPlanDate) throws
        -> SelectedDayPlanWorkday
    {
        try loadConfiguration().workday(for: date)
    }
}

enum ConfigurationSelectedDayPlanWorkdayProviderError: Error, Equatable {
    case invalidDate
    case missingConfiguration
    case missingWorkday
}
