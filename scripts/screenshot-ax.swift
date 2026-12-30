// Drives one copy of Solitude, by process ID, for scripts/screenshot.sh.
// Accessibility by PID, never AppleScript: that finds apps by name, so it
// would reach the installed Solitude instead.
//
// Usage: swiftc scripts/screenshot-ax.swift -o ax; ./ax <pid> <command> [args]
//   prep W H   activate the app, size and place its window, print its CGWindowID
//   caret N    put the caret at UTF-16 offset N in the editor
import AppKit
import ApplicationServices

let args = CommandLine.arguments
let pid = pid_t(args[1])!
let app = AXUIElementCreateApplication(pid)

func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
    var v: AnyObject?
    AXUIElementCopyAttributeValue(e, name as CFString, &v)
    return v
}

func find(_ e: AXUIElement, role: String) -> [AXUIElement] {
    var out: [AXUIElement] = []
    if attr(e, kAXRoleAttribute) as? String == role { out.append(e) }
    for c in (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { out += find(c, role: role) }
    return out
}

NSRunningApplication(processIdentifier: pid)?.activate()
Thread.sleep(forTimeInterval: 0.8)
guard let window = (attr(app, kAXWindowsAttribute) as? [AXUIElement])?.first else {
    print("no window"); exit(1)
}

switch args[2] {
case "prep":
    var size = CGSize(width: Double(args[3])!, height: Double(args[4])!)
    var pos = CGPoint(x: 120, y: 80)
    AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &pos)!)
    AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &size)!)
    Thread.sleep(forTimeInterval: 0.5)
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String: Any]]
    for w in list where (w[kCGWindowOwnerPID as String] as? pid_t) == pid && (w[kCGWindowLayer as String] as? Int) == 0 {
        print(w[kCGWindowNumber as String]!)
    }
case "caret":
    let areas = find(window, role: kAXTextAreaRole)
    guard let area = areas.first else { exit(1) }
    AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
    AXUIElementSetAttributeValue(area, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    var range = CFRange(location: Int(args[3])!, length: 0)
    let err = AXUIElementSetAttributeValue(area, kAXSelectedTextRangeAttribute as CFString, AXValueCreate(.cfRange, &range)!)
    if err != .success { print("couldn't set the caret: \(err.rawValue)"); exit(1) }
default:
    print("unknown command \(args[2])"); exit(2)
}
