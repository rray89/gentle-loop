import Foundation

import GentleLoopDesign

// Writes the packaged application iconset (always the light Rhythm ring) from
// the same artwork code the running app uses for its Dock tile. Packaging
// converts the result with `iconutil`; no generated icon is committed.
//
// usage: GentleLoopIconGenerator <output>.iconset
// The output must not exist yet; nothing already on disk is replaced.

let arguments = CommandLine.arguments
guard arguments.count == 2 else {
    FileHandle.standardError.write(
        Data("usage: GentleLoopIconGenerator <output>.iconset\n".utf8)
    )
    exit(2)
}

let destination = URL(fileURLWithPath: arguments[1], isDirectory: true)
do {
    try GentleLoopAppIconSet.write(to: destination)
    print(
        "Wrote \(GentleLoopAppIconSet.entries.count) "
            + "\(GentleLoopAppIconSet.packagedStyle.rawValue) icon images to "
            + destination.path
    )
} catch {
    FileHandle.standardError.write(
        Data("Icon generation failed: \(error)\n".utf8)
    )
    exit(1)
}
