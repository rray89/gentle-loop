import Foundation

enum FixtureStoreRoot {
    static func prepare(_ url: URL) throws -> URL {
        guard isSafe(url) else {
            throw UITestConfigurationError.unsafeTemporaryStore
        }
        let standardizedURL = url.standardizedFileURL
        if
            FileManager.default.fileExists(atPath: standardizedURL.path),
            (
                try standardizedURL.resourceValues(
                    forKeys: [.isSymbolicLinkKey]
                )
            ).isSymbolicLink == true
        {
            throw UITestConfigurationError.unsafeTemporaryStore
        }
        try FileManager.default.createDirectory(
            at: standardizedURL,
            withIntermediateDirectories: true
        )
        return standardizedURL
    }

    static func isSafe(_ url: URL) -> Bool {
        guard
            url.lastPathComponent.hasPrefix("gentle-loop-"),
            !url.lastPathComponent.isEmpty
        else {
            return false
        }
        let parentPath = url
            .deletingLastPathComponent()
            .standardizedFileURL
            .path
        let allowedParentPaths = Set([
            URL(fileURLWithPath: "/private/tmp")
                .standardizedFileURL
                .path,
            URL(fileURLWithPath: "/tmp")
                .standardizedFileURL
                .path,
            FileManager.default.temporaryDirectory
                .standardizedFileURL
                .path,
        ])
        return allowedParentPaths.contains(parentPath)
    }
}
