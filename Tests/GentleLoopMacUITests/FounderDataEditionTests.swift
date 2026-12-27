#if DEBUG
import Foundation
import Testing
@testable import GentleLoopMacUI

@Suite("The founder edition keeps its own live data")
struct FounderDataEditionTests {
    @Test func onlyTheBundleKeySelectsTheFounderEdition() {
        #expect(GentleLoopDataEdition.edition(info: nil) == .standard)
        #expect(GentleLoopDataEdition.edition(info: [:]) == .standard)
        #expect(GentleLoopDataEdition.edition(info: ["GLDataEdition": "Founder"]) == .standard)
        #expect(GentleLoopDataEdition.edition(info: ["GLDataEdition": true]) == .standard)
        #expect(GentleLoopDataEdition.edition(info: ["GLDataEdition": "founder"]) == .founder)
        // Test processes never run as the founder edition.
        #expect(GentleLoopDataEdition.current == .standard)
    }

    @Test func editionsUseDisjointFoldersAndLocks() {
        let support = URL(fileURLWithPath: "/Users/example/Library/Application Support", isDirectory: true)
        let standard = LiveDataStoreRoot.resolve(applicationSupportDirectory: support, edition: .standard)
        let founder = LiveDataStoreRoot.resolve(applicationSupportDirectory: support, edition: .founder)
        #expect(standard.path == support.path + "/Gentle Loop")
        #expect(founder.path == support.path + "/Gentle Loop Founder")
        #expect(LiveDataStoreRoot.resolve(applicationSupportDirectory: support).path == standard.path)
        #expect(GentleLoopDataEdition.standard.scheduledBreaksFolderName == "Gentle Loop Scheduled Breaks")
        #expect(GentleLoopDataEdition.founder.scheduledBreaksFolderName == "Gentle Loop Founder Scheduled Breaks")
        #expect(GentleLoopDataEdition.standard.executorDirectoryPath(userDirectory: "/u") == "/u/com.gentleloop.executor")
        #expect(GentleLoopDataEdition.founder.executorDirectoryPath(userDirectory: "/u") == "/u/com.gentleloop.founder")
    }

    /// macOS deletes files in its temporary folders after a few days, even while
    /// the app that made them runs. Without its lock file the app stops the plan.
    @Test func theLaunchLockIsNotInAFolderMacOSCleans() throws {
        let userDirectory = try #require(GentleLoopDataEdition.userDirectory())
        var info = stat()
        #expect(stat(userDirectory, &info) == 0 && info.st_uid == geteuid() && info.st_mode & S_IFMT == S_IFDIR)
        let launch = try M3ExecutorLaunchScope.resolve(arguments: []).directory.path
        #expect(launch == GentleLoopDataEdition.standard.executorDirectoryPath(userDirectory: userDirectory))
        let cleaned = ["/tmp", "/private/tmp", "/var/tmp", "/private/var/tmp", NSTemporaryDirectory(),
                       FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.path ?? "/tmp"]
        for folder in cleaned {
            #expect(!launch.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/"), "\(folder)")
        }
        // The activation socket in it is named by 16 hexadecimal digits and ".s".
        for edition in [GentleLoopDataEdition.standard, .founder] {
            let socket = edition.executorDirectoryPath(userDirectory: userDirectory) + "/0123456789abcdef.s"
            #expect(socket.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path))
        }
    }

    @Test func labFoldersStaySeparateWhileTheStandardNamesAreKept() {
        #expect(GentleLoopDataEdition.standard.labFolderName("GentleLoopTemporalLab") == "GentleLoopTemporalLab")
        #expect(GentleLoopDataEdition.founder.labFolderName("GentleLoopTemporalLab") == "GentleLoopTemporalLabFounder")
        #expect(GentleLoopDataEdition.founder.labFolderName("GentleLoopA17LifecycleLab") == "GentleLoopA17LifecycleLabFounder")
    }

    @Test func liveDataOfEitherEditionIsRecognizedThroughAliases() throws {
        let support = FileManager.default.temporaryDirectory
            .appending(path: "gentle-loop-founder-edition-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: support) }
        let founder = support.appending(path: "Gentle Loop Founder", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: founder, withIntermediateDirectories: true)
        let alias = support.appending(path: "alias", directoryHint: .isDirectory)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: founder)
        for live in ["Gentle Loop", "Gentle Loop Founder", "gentle loop founder", "Gentle Loop Founder/data",
                     "Gentle Loop Scheduled Breaks", "Gentle Loop Founder Scheduled Breaks/x", "Gentle Loop/../Gentle Loop Founder"] {
            #expect(GentleLoopDataEdition.isLiveData(support.appending(path: live), applicationSupportDirectory: support), "\(live)")
        }
        #expect(GentleLoopDataEdition.isLiveData(alias, applicationSupportDirectory: support))
        for other in ["Gentle Loop Founders", "GentleLoopTemporalLab", "gentle-loop-cli"] {
            #expect(!GentleLoopDataEdition.isLiveData(support.appending(path: other), applicationSupportDirectory: support), "\(other)")
        }
        #expect(!GentleLoopDataEdition.isLiveData(URL(fileURLWithPath: "/dev/null/calendar"), applicationSupportDirectory: support))
    }

    @Test func absentLiveRootsAreRecognizedThroughAnAliasedParent() throws {
        let parent = FileManager.default.temporaryDirectory
            .appending(path: "gentle-loop-founder-absent-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: parent) }
        let support = parent.appending(path: "support", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        // Stands in for /System/Volumes/Data/Users/...: another spelling of the same directory.
        let alias = parent.appending(path: "data-volume", directoryHint: .isDirectory)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: support)
        for live in ["Gentle Loop", "Gentle Loop Founder", "GENTLE LOOP FOUNDER/data/x",
                     "Gentle Loop Founder Scheduled Breaks", "Gentle Loop/data"] {
            #expect(!FileManager.default.fileExists(atPath: support.appending(path: live).path))
            #expect(GentleLoopDataEdition.isLiveData(alias.appending(path: live), applicationSupportDirectory: support), "\(live)")
            #expect(!GentleLoopDataEdition.isIsolatedTestStore(alias.appending(path: live), applicationSupportDirectory: support))
        }
        #expect(GentleLoopDataEdition.isIsolatedTestStore(alias.appending(path: "gentle-loop-cli"), applicationSupportDirectory: support))
    }

    @Test func aLinkedParentInsideLiveDataIsRecognized() throws {
        let parent = FileManager.default.temporaryDirectory
            .appending(path: "gentle-loop-founder-parent-link-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: parent) }
        let support = parent.appending(path: "support", directoryHint: .isDirectory)
        for root in ["Gentle Loop", "Gentle Loop Founder"] {
            let backup = support.appending(path: root).appending(path: "backup", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: backup.appending(path: "existing"), withIntermediateDirectories: true)
            let alias = parent.appending(path: "alias-\(root.count)", directoryHint: .isDirectory)
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: backup)
            for child in ["existing", "absent", "absent/deeper"] {
                #expect(GentleLoopDataEdition.isLiveData(alias.appending(path: child), applicationSupportDirectory: support),
                        "\(root)/\(child)")
                #expect(!GentleLoopDataEdition.isIsolatedTestStore(alias.appending(path: child), applicationSupportDirectory: support))
            }
        }
        let outside = parent.appending(path: "outside", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let outsideAlias = parent.appending(path: "outside-alias", directoryHint: .isDirectory)
        try FileManager.default.createSymbolicLink(at: outsideAlias, withDestinationURL: outside)
        #expect(GentleLoopDataEdition.isIsolatedTestStore(outsideAlias.appending(path: "child"), applicationSupportDirectory: support))
    }

    @Test func aTestStoreMayNotLinkIntoOtherData() throws {
        let parent = FileManager.default.temporaryDirectory
            .appending(path: "gentle-loop-founder-links-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: parent) }
        let support = parent.appending(path: "support", directoryHint: .isDirectory)
        let founder = support.appending(path: "Gentle Loop Founder", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: founder.appending(path: "plans"), withIntermediateDirectories: true)
        for name in [".gentle-loop-v1.lock", "gentle-loop-v1.sqlite", "plans/day.json"] {
            try Data("live".utf8).write(to: founder.appending(path: name))
        }
        func store(_ name: String) throws -> URL {
            let url = parent.appending(path: name, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: url.appending(path: "plans"), withIntermediateDirectories: true)
            try Data("own".utf8).write(to: url.appending(path: "configuration-v1.json"))
            return url
        }
        let fresh = try store("fresh")
        #expect(GentleLoopDataEdition.isIsolatedTestStore(fresh, applicationSupportDirectory: support))
        #expect(GentleLoopDataEdition.isIsolatedTestStore(parent.appending(path: "absent"), applicationSupportDirectory: support))
        #expect(!GentleLoopDataEdition.isIsolatedTestStore(founder, applicationSupportDirectory: support))
        for (index, name) in [".gentle-loop-v1.lock", "gentle-loop-v1.sqlite", "plans/day.json"].enumerated() {
            let linked = try store("symlink-\(index)")
            try FileManager.default.createSymbolicLink(at: linked.appending(path: name),
                                                       withDestinationURL: founder.appending(path: name))
            #expect(!GentleLoopDataEdition.isIsolatedTestStore(linked, applicationSupportDirectory: support), "\(name)")
            let hard = try store("hardlink-\(index)")
            try FileManager.default.linkItem(at: founder.appending(path: name), to: hard.appending(path: name))
            #expect(!GentleLoopDataEdition.isIsolatedTestStore(hard, applicationSupportDirectory: support), "\(name)")
        }
        let linkedDirectory = try store("linked-directory")
        try FileManager.default.createSymbolicLink(at: linkedDirectory.appending(path: "selected-day-plans-v1"),
                                                   withDestinationURL: founder.appending(path: "plans"))
        #expect(!GentleLoopDataEdition.isIsolatedTestStore(linkedDirectory, applicationSupportDirectory: support))
    }

    @Test func bothEditionsAreGentleLoopNeverAProtectedApp() {
        #expect(ProtectedApplicationSelection.isGentleLoop("com.gentleloop.mac"))
        #expect(ProtectedApplicationSelection.isGentleLoop("com.gentleloop.mac.founder"))
        #expect(!ProtectedApplicationSelection.isGentleLoop("com.gentleloop.mac.other"))
        let founder = ProtectedApplicationSelection(bundleIdentifier: "com.gentleloop.mac.founder",
                                                    displayName: "Gentle Loop Founder")
        #expect(!founder.isValid)
        #expect(throws: ProtectedApplicationSelectionError.gentleLoop) {
            try ProtectedApplicationSelectionEditor.adding(founder, to: [])
        }
        #expect(M3NativeFrontmostCategory.classify("com.gentleloop.mac.founder",
                                                   selectedIDs: ["com.gentleloop.mac.founder"]) == .neutral)
    }
}
#endif
