import Foundation

/// Which live data a bundle owns. The founder edition is the maintainer's daily-use
/// bundle: it keeps its own data folder, scheduled-break folder, executor lock
/// and bundle identifier, so test and review bundles never open that data.
/// Only the bundle's own Info.plist selects it: tests and a standalone CLI stay
/// standard, while the plan CLI inside the founder bundle plans the founder data.
public enum GentleLoopDataEdition: Equatable, Sendable {
    case standard
    case founder

    static let infoKey = "GLDataEdition"
    static let founderBundleIdentifier = "com.gentleloop.mac.founder"

    public static let current: Self = edition(info: Bundle.main.infoDictionary)

    static func edition(info: [String: Any]?) -> Self {
        info?[infoKey] as? String == "founder" ? .founder : .standard
    }

    var dataFolderName: String {
        switch self {
        case .standard: "Gentle Loop"
        case .founder: "Gentle Loop Founder"
        }
    }

    var scheduledBreaksFolderName: String { dataFolderName + " Scheduled Breaks" }

    /// Debug lab folders: the standard edition keeps its existing names.
    func labFolderName(_ base: String) -> String {
        switch self {
        case .standard: base
        case .founder: base + "Founder"
        }
    }

    /// Whether a Debug test store is its own data: not either edition's live
    /// data, and holding no symbolic link or multiply-linked file anywhere that
    /// could lead a lock, SQLite or marker open into other data.
    public static func isIsolatedTestStore(_ url: URL, applicationSupportDirectory: URL) -> Bool {
        guard !isLiveData(url, applicationSupportDirectory: applicationSupportDirectory) else { return false }
        var info = stat()
        if lstat(url.path, &info) != 0 { return errno == ENOENT }
        guard info.st_mode & S_IFMT == S_IFDIR else { return false }
        guard let entries = FileManager.default.enumerator(atPath: url.path) else { return false }
        for case let relative as String in entries {
            guard lstat(url.appending(path: relative).path, &info) == 0 else { return false }
            switch info.st_mode & S_IFMT {
            case S_IFDIR: continue
            case S_IFREG: if info.st_nlink != 1 { return false }
            default: return false
            }
        }
        return true
    }

    /// Whether `url` is, or lies inside, either edition's live data or
    /// scheduled-breaks folder. Debug test stores must never name one. A
    /// location is identified by its nearest existing ancestor's device and
    /// inode plus the missing components, so aliases (symlinks, the Data-volume
    /// firmlink, case) match even before the live folder exists.
    public static func isLiveData(_ url: URL, applicationSupportDirectory: URL) -> Bool {
        let protected = [Self.standard, .founder].flatMap { edition in
            [edition.dataFolderName, edition.scheduledBreaksFolderName]
        }.compactMap { location(applicationSupportDirectory.appending(path: $0, directoryHint: .isDirectory)) }
        // Both the spelled path and its physical path (the nearest existing
        // ancestor with every link resolved) are walked up to the root.
        let spelled = url.standardizedFileURL.pathComponents
        for chain in [spelled, physical(spelled)].compactMap({ $0 }) {
            var components = chain
            while !components.isEmpty {
                if let key = location(components), protected.contains(key) { return true }
                components.removeLast()
            }
        }
        return false
    }

    private static func physical(_ components: [String]) -> [String]? {
        var existing = components
        var missing: [String] = []
        while !existing.isEmpty {
            if let resolved = realpath(NSString.path(withComponents: existing), nil) {
                defer { free(resolved) }
                return URL(fileURLWithPath: String(cString: resolved)).pathComponents + missing
            }
            guard errno == ENOENT || errno == ENOTDIR else { return nil }
            missing.insert(existing.removeLast(), at: 0)
        }
        return nil
    }

    private struct Location: Equatable {
        let device: dev_t
        let inode: ino_t
        let missing: [String]
    }

    private static func location(_ url: URL) -> Location? {
        location(url.standardizedFileURL.pathComponents)
    }

    private static func location(_ components: [String]) -> Location? {
        var existing = components
        var missing: [String] = []
        while !existing.isEmpty {
            var info = stat()
            let path = NSString.path(withComponents: existing)
            if stat(path, &info) == 0 {
                return Location(device: info.st_dev, inode: info.st_ino, missing: missing)
            }
            guard errno == ENOENT || errno == ENOTDIR else { return nil }
            missing.insert(existing.removeLast().lowercased(), at: 0)
        }
        return nil
    }

    /// The folder of the launch lock and its socket. The app holds the lock for
    /// as long as it runs, so the folder must not be one macOS cleans, as it
    /// does /private/tmp. Its names are short because a socket's whole path is
    /// limited to 103 bytes.
    func executorDirectoryPath(userDirectory: String) -> String {
        switch self {
        case .standard: userDirectory + "/com.gentleloop.executor"
        case .founder: userDirectory + "/com.gentleloop.founder"
        }
    }

    /// macOS's own per-user folder for files that must last, unlike the
    /// temporary and cache folders beside it.
    static func userDirectory() -> String? {
        var bytes = [UInt8](repeating: 0, count: Int(PATH_MAX))
        let count = bytes.withUnsafeMutableBytes {
            confstr(_CS_DARWIN_USER_DIR, $0.bindMemory(to: CChar.self).baseAddress, $0.count)
        }
        guard count > 1, count <= bytes.count, bytes[0] == UInt8(ascii: "/") else { return nil }
        let path = String(decoding: bytes.prefix(count - 1), as: UTF8.self)
        return path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}

public enum LiveDataStoreRoot {
    public static func resolve(
        applicationSupportDirectory: URL,
        edition: GentleLoopDataEdition = .current
    ) -> URL {
        applicationSupportDirectory.appending(
            path: edition.dataFolderName,
            directoryHint: .isDirectory
        )
    }

    public static func defaultURL(
        fileManager: FileManager = .default
    ) throws -> URL {
        #if DEBUG
        if let check = try productionHistoryCheckURL(arguments: CommandLine.arguments) { return check }
        #endif
        let applicationSupportDirectory = try fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: false
        )
        return resolve(
            applicationSupportDirectory: applicationSupportDirectory
        )
    }

    /// Whether this launch redirects the live store to a Debug acceptance
    /// root. Release ignores the flag, exactly as `defaultURL` does.
    public static func isProductionHistoryCheck(arguments: [String]) -> Bool {
        #if DEBUG
        arguments.contains("--gl-history-production-check-root")
        #else
        false
        #endif
    }

    #if DEBUG
    /// Manual acceptance uses ordinary live bootstrap and Settings against one
    /// explicit isolated directory. This never seeds, creates, adopts or clears
    /// a folder; the normal production admission still decides whether to open.
    static func productionHistoryCheckURL(arguments: [String]) throws -> URL? {
        let indices = arguments.indices.filter { arguments[$0] == "--gl-history-production-check-root" }
        guard !indices.isEmpty else { return nil }
        guard indices.count == 1, let index = indices.first, index + 1 < arguments.count else {
            throw UITestConfigurationError.unsafeTemporaryStore
        }
        let path = arguments[index + 1]
        guard path.hasPrefix("/"),
              path.split(separator: "/").allSatisfy({ $0 != "." && $0 != ".." }) else {
            throw UITestConfigurationError.unsafeTemporaryStore
        }
        // Foundation standardization rewrites existing /private/tmp directories
        // to /tmp. Keep the explicit path that storage admission pinned at birth;
        // never change that identity merely because the directory now exists.
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let prefix = "gentle-loop-history-production-check-"
        guard FixtureStoreRoot.isSafe(url), url.lastPathComponent.hasPrefix(prefix),
              UUID(uuidString: String(url.lastPathComponent.dropFirst(prefix.count))) != nil,
              M3HistoryFiles.hasPhysicalPath(url.deletingLastPathComponent()) else {
            throw UITestConfigurationError.unsafeTemporaryStore
        }
        if FileManager.default.fileExists(atPath: url.path) {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true, M3HistoryFiles.hasPhysicalPath(url) else {
                throw UITestConfigurationError.unsafeTemporaryStore
            }
        }
        return url
    }
    #endif
}
