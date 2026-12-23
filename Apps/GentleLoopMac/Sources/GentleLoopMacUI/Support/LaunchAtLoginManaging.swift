import ServiceManagement

@MainActor
public protocol LaunchAtLoginManaging: AnyObject {
    var isEnabled: Bool { get }
    func setEnabled(_ enabled: Bool) throws
}

@MainActor
public final class SystemLaunchAtLoginManager:
    LaunchAtLoginManaging
{
    public init() {}

    public var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    public func setEnabled(_ enabled: Bool) throws {
        if enabled {
            guard SMAppService.mainApp.status != .enabled else {
                return
            }
            try SMAppService.mainApp.register()
        } else {
            guard SMAppService.mainApp.status == .enabled else {
                return
            }
            try SMAppService.mainApp.unregister()
        }
    }
}

@MainActor
public final class VolatileLaunchAtLoginManager:
    LaunchAtLoginManaging
{
    public private(set) var isEnabled: Bool

    public init(isEnabled: Bool = false) {
        self.isEnabled = isEnabled
    }

    public func setEnabled(_ enabled: Bool) throws {
        isEnabled = enabled
    }
}

public enum LaunchAtLogin {
    /// The manager for an ordinary live launch. A Debug acceptance launch
    /// against an isolated data root gets a volatile manager, so finishing
    /// its onboarding never registers or removes the real login item.
    @MainActor
    public static func live(
        _ requested: any LaunchAtLoginManaging,
        arguments: [String] = CommandLine.arguments
    ) -> any LaunchAtLoginManaging {
        LiveDataStoreRoot.isProductionHistoryCheck(arguments: arguments)
            ? VolatileLaunchAtLoginManager() : requested
    }
}
