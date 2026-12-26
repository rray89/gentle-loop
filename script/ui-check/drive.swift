// Looks at and operates the running app from outside, as a person would: it
// finds elements by accessibility identifier or name and posts mouse events.
import AppKit
import ApplicationServices

let arguments = Array(CommandLine.arguments.dropFirst())
func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}
func argument(_ index: Int) -> String {
    guard arguments.count > index else { fail("missing argument \(index)") }
    return arguments[index]
}

// MARK: Elements

func value(_ element: AXUIElement, _ name: String) -> AnyObject? {
    var result: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success ? result : nil
}
func text(_ element: AXUIElement, _ name: String) -> String {
    let found = value(element, name)
    return found as? String ?? (found as? NSNumber)?.stringValue ?? ""
}
func frame(_ element: AXUIElement) -> CGRect {
    var origin = CGPoint.zero, size = CGSize.zero
    if let found = value(element, kAXPositionAttribute) { AXValueGetValue(found as! AXValue, .cgPoint, &origin) }
    if let found = value(element, kAXSizeAttribute) { AXValueGetValue(found as! AXValue, .cgSize, &size) }
    return CGRect(origin: origin, size: size)
}
func names(_ element: AXUIElement) -> [String] {
    let names = ["AXIdentifier", kAXTitleAttribute, kAXDescriptionAttribute].map { text(element, $0) }
    // Plain text on screen is that element's value.
    return text(element, kAXRoleAttribute) == kAXStaticTextRole ? names + [text(element, kAXValueAttribute)] : names
}

/// Every element of the app except its main menu, with its depth.
func elements(of pid: pid_t) -> [(element: AXUIElement, depth: Int)] {
    let app = AXUIElementCreateApplication(pid)
    let menu = value(app, kAXMenuBarAttribute)
    var roots = value(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
    if let extras = value(app, "AXExtrasMenuBar") { roots.append(extras as! AXUIElement) }
    var found: [(AXUIElement, Int)] = []
    func visit(_ element: AXUIElement, _ depth: Int) {
        found.append((element, depth))
        guard depth < 40 else { return }
        for child in value(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] { visit(child, depth + 1) }
    }
    for root in roots where menu == nil || !CFEqual(root, menu!) { visit(root, 0) }
    return found
}

/// `key` is an identifier or a name; `key*` matches a beginning. SwiftUI gives
/// a container's identifier to its children, so some have only a name.
func find(_ key: String, in pid: pid_t) -> AXUIElement? {
    elements(of: pid).map(\.element).first { element in
        guard text(element, kAXRoleAttribute) != "AXWindow", frame(element).width > 0 else { return false }
        return key.hasSuffix("*")
            ? names(element).contains { $0.hasPrefix(key.dropLast()) }
            : names(element).contains(key)
    }
}
func wait(_ seconds: Double, until isTrue: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    repeat {
        if isTrue() { return true }
        usleep(100_000)
    } while Date() < end
    return false
}
func waited(for key: String, in pid: pid_t, _ seconds: Double = 10) -> AXUIElement {
    var element: AXUIElement?
    guard wait(seconds, until: { element = find(key, in: pid); return element != nil }) else {
        fail("not found after \(Int(seconds)) s: \(key)")
    }
    return element!
}

// MARK: Windows and displays

func windows(of pid: pid_t) -> [(name: String, layer: Int, bounds: CGRect)] {
    let all = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    return all.filter { $0[kCGWindowOwnerPID as String] as? Int32 == pid }.map {
        ($0[kCGWindowName as String] as? String ?? "", $0[kCGWindowLayer as String] as? Int ?? 0,
         CGRect(dictionaryRepresentation: $0[kCGWindowBounds as String] as! CFDictionary) ?? .zero)
    }
}
func displays() -> [CGRect] {
    var ids = [CGDirectDisplayID](repeating: 0, count: 8), count: UInt32 = 0
    CGGetActiveDisplayList(8, &ids, &count)
    return ids.prefix(Int(count)).map(CGDisplayBounds)
}

func click(_ point: CGPoint) {
    let source = CGEventSource(stateID: .hidSystemState)
    for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
        let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
        if type != .mouseMoved { event?.setIntegerValueField(.mouseEventClickState, value: 1) }
        event?.post(tap: .cghidEventTap)
        usleep(type == .mouseMoved ? 200_000 : 60_000)
    }
}

// MARK: Commands

let command = argument(0)
if command == "ready" {
    guard AXIsProcessTrusted(), CGPreflightScreenCaptureAccess() else {
        fail("this machine does not allow accessibility control and screen capture")
    }
    print("displays: \(displays())")
    exit(0)
}
guard let pid = pid_t(argument(1)) else { fail("not a process: \(argument(1))") }
switch command {
case "click":
    // A popover or a sheet may still be moving into place.
    var bounds = frame(waited(for: argument(2), in: pid)), still = 0
    _ = wait(5) {
        let now = find(argument(2), in: pid).map(frame) ?? .zero
        still = now == bounds ? still + 1 : 0
        bounds = now
        return still == 3
    }
    guard bounds.width > 0 else { fail("gone before the click: \(argument(2))") }
    click(CGPoint(x: bounds.midX, y: bounds.midY))
case "has":
    _ = waited(for: argument(2), in: pid, Double(argument(3)) ?? 10)
case "gone":
    guard wait(Double(argument(3)) ?? 10, until: { find(argument(2), in: pid) == nil }) else {
        fail("still there: \(argument(2))")
    }
case "scroll": // `scroll <pid> <key> <lines>`: the wheel over that element
    let bounds = frame(waited(for: argument(2), in: pid))
    let point = CGPoint(x: bounds.midX, y: bounds.midY)
    CGWarpMouseCursorPosition(point)
    usleep(200_000)
    for _ in 0..<abs(Int32(argument(3)) ?? 0) {
        CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                wheel1: (Int32(argument(3)) ?? 0).signum(), wheel2: 0, wheel3: 0)?.post(tap: .cghidEventTap)
        usleep(30_000)
    }
case "close": // a window, by its close button
    let app = AXUIElementCreateApplication(pid)
    guard let window = (value(app, kAXWindowsAttribute) as? [AXUIElement])?.first(where: { text($0, kAXTitleAttribute) == argument(2) }),
          let button = value(window, kAXCloseButtonAttribute),
          AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString) == .success
    else { fail("could not close the window \(argument(2))") }
case "quit": // as the Quit menu item does, so that the app saves first
    guard let app = NSRunningApplication(processIdentifier: pid), app.terminate(),
          wait(15, until: { kill(pid, 0) != 0 })
    else { fail("the app did not quit within 15 s") }
case "add-block": // clicks today's column of the week view, just after now
    let all = elements(of: pid).map(\.element)
    guard let day = all.first(where: { text($0, kAXDescriptionAttribute).contains(", Today, ") }),
          let now = all.first(where: { text($0, kAXValueAttribute).hasPrefix("Current time") })
    else { fail("the week view does not show today") }
    click(CGPoint(x: frame(day).midX, y: frame(now).midY + 3))
case "covers": // `covers <pid> <n>`: the break screen fills each of n displays
    let expected = Int(argument(2)) ?? 0
    var covers: [CGRect] = [], screens: [CGRect] = []
    guard wait(10, until: {
        covers = windows(of: pid).filter { $0.name == "Gentle Loop Break" }.map(\.bounds)
        screens = expected == 0 ? [] : displays()
        return covers.count == expected && screens.count == expected && screens.allSatisfy(covers.contains)
    }) else { fail("break screens \(covers), displays \(displays())") }
case "tree":
    for window in windows(of: pid) { print("window '\(window.name)' layer \(window.layer) \(window.bounds)") }
    for (element, depth) in elements(of: pid) {
        print(String(repeating: " ", count: depth) + ([text(element, kAXRoleAttribute)] + names(element)
            + [String(text(element, kAXValueAttribute).prefix(80)), "\(frame(element))"]).joined(separator: " | "))
    }
default:
    fail("unknown command: \(command)")
}
