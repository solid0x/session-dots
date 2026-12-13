#!/bin/sh
# What the widget lists, from hook marker files and Claude's status files.
# Runs the real app code (minus its last lines) against scratch directories.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/markers" "$tmp/status"

sed '/^let app = NSApplication.shared$/,$d' "$root/SessionDots.swift" > "$tmp/main.swift"
cat >> "$tmp/main.swift" <<'SWIFT'

extension Widget {
    var pages: Int { surface.pages }
    var radius: CGFloat { surface.layer!.cornerRadius }
}
extension Widget {
    func report(hover over: Bool) { surface.onHover?(over) }
    func press() { surface.onPress?() }
    func drag() { surface.onDrag?() }
    func release() { surface.onRelease?() }
    /// The colour of the first spinner showing.
    var spinnerColour: CGColor? {
        surface.dots.flatMap { $0.layer?.sublayers ?? [] }
            .compactMap { ($0 as? CAShapeLayer)?.strokeColor }.first
    }
    /// For each dot showing, whether it spins without end.
    var spinning: [Bool] {
        surface.dots.map { dot in
            (dot.layer?.sublayers ?? []).contains { $0.animation(forKey: "spin")?.repeatCount == .infinity }
        }
    }
}
var failed = false
func pump() { RunLoop.main.run(until: Date().addingTimeInterval(0.4)) }
func report(_ name: String, _ ok: Bool, _ got: String = "") {
    if ok { print("ok   \(name)") } else { print("FAIL \(name) \(got)"); failed = true }
}
let me = getpid(), other = getppid()
func status(_ s: String, id: String = "a", atomically: Bool = false, pid: pid_t = me,
            name: String? = nil, cwd: String = "/code/my-app") {
    let named = name.map { ",\"name\":\"\($0)\"" } ?? ""
    let json = "{\"pid\":\(pid),\"sessionId\":\"\(id)\",\"kind\":\"interactive\",\"status\":\"\(s)\",\"cwd\":\"\(cwd)\"\(named)}"
    try! json.write(toFile: "\(statusDir)/\(pid).json", atomically: atomically, encoding: .utf8)
}
func gone(_ pid: pid_t = me) { try! FileManager.default.removeItem(atPath: "\(statusDir)/\(pid).json") }
func mark(_ id: String = "a") { try! "\(me)".write(toFile: "\(sessionsDir)/\(id)", atomically: true, encoding: .utf8) }
func unmark(_ id: String = "a") { try? FileManager.default.removeItem(atPath: "\(sessionsDir)/\(id)") }

NSApplication.shared.setActivationPolicy(.accessory)
let suite = "session-dots-test-\(me)"
let island = Island(defaults: UserDefaults(suiteName: suite)!)
defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
let widget = island.widget
var quits = 0
island.quit = { quits += 1 }
func listed(_ name: String, _ expected: [String]) {
    pump()
    let got = widget.sessions.map { "\($0.name): \($0.state.label)" }
    report(name, got == expected, "\(got)")
}
func says(_ name: String, _ expected: String) { pump(); report(name, widget.summary == expected, widget.summary) }

island.start()
listed("no sessions", [])
report("with no sessions there is no widget", !widget.isVisible)
status("idle");                    listed("a session that was just opened is ready", ["my-app: Ready"])
report("the widget is showing", widget.isVisible && widget.alphaValue == 1)
says("ready", "Ready")
status("busy");                    listed("working", ["my-app: Working"])
says("one working", "1 working")
status("waiting"); mark();         listed("permission prompt", ["my-app: Needs you"])
says("needs you", "1 needs you")
status("busy");                    listed("approved, tool still running", ["my-app: Working"])
unmark();                          listed("tool finished", ["my-app: Working"])
status("idle", atomically: true);  listed("interrupted: no hook fires", ["my-app: Done"])
says("done", "1 done")
status("busy", atomically: true);  listed("working again", ["my-app: Working"])
mark(); status("shell");           listed("background command or monitor still running", ["my-app: Working"])
status("idle");                    listed("background work finished", ["my-app: Done"])
try! "{\"pid\":".write(toFile: "\(statusDir)/\(me).json", atomically: false, encoding: .utf8)
listed("half-written status file keeps the last value", ["my-app: Done"])
status("idle", name: "fix the login"); listed("a session's own name is shown", ["fix the login: Done"])

status("busy", id: "b", pid: other, name: "api"); pump()
status("waiting", id: "b", pid: other, name: "api")
listed("two sessions, in name order", ["api: Needs you", "fix the login: Done"])
says("the most pressing state leads", "1 needs you")

// Only a working session's dot moves.
let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
status("busy", id: "b", pid: other, name: "api"); pump()
report("working spins, done stays still", widget.spinning == [!still, false], "\(widget.spinning)")
widget.setOpen(true); pump()
report("in the list too", widget.spinning == [!still, false], "\(widget.spinning)")
func texts(_ view: NSView) -> [NSTextField] {
    ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap(texts)
}
let dim = NSColor.white.withAlphaComponent(0.5)
let word = texts(widget.contentView!).first { $0.stringValue == "Working" }
report("the Working label is dim, to set it apart from the name", word?.textColor == dim,
       "\(String(describing: word?.textColor))")
report("and smaller than the name", word?.font == NSFont.systemFont(ofSize: 11, weight: .regular),
       "\(String(describing: word?.font))")
report("and so is its spinner", still || widget.spinnerColour == NSColor.white.cgColor,
       "\(String(describing: widget.spinnerColour))")
widget.setOpen(false); pump()
status("waiting", id: "b", pid: other, name: "api"); pump()
report("needing you stops the spinner", widget.spinning == [false, false], "\(widget.spinning)")

// Only the quiet states' words are dimmed: names, dots and the capsule stay white.
report("ready and working dots are white", State.ready.colour == .white && State.working.colour == .white)
unmark("b"); status("idle", id: "b", pid: other, name: "api"); pump()
func dimmed() -> [String] { texts(widget.contentView!).filter { $0.textColor == dim }.map(\.stringValue) }
report("nothing is dim in the capsule", dimmed().isEmpty, "\(dimmed())")
status("busy", id: "b", pid: other, name: "api")
widget.setOpen(true); pump()
report("in the list only Ready and Working are dim",
       dimmed() == ["Working"], "\(dimmed())")
report("names are white", texts(widget.contentView!).first { $0.stringValue == "api" }?.textColor == .white)
let weight = texts(widget.contentView!).first { $0.stringValue == "api" }?.font
report("session names are not bold", weight == NSFont.systemFont(ofSize: 12, weight: .regular), "\(String(describing: weight))")
widget.setOpen(false); pump()
status("waiting", id: "b", pid: other, name: "api"); pump()

// The capsule, and the list it opens into.
let screen = NSScreen.screens.first!
let small = widget.frame
report("a small capsule", small.height == 32 && small.width < 220, "\(small)")
report("starts at the bottom right, above the Dock",
       small.maxX == screen.visibleFrame.maxX - 14 && small.minY == screen.visibleFrame.minY + 14, "\(small)")
report("above ordinary windows, on every desktop",
       widget.level == .statusBar && widget.collectionBehavior.contains(.canJoinAllSpaces))
widget.setOpen(true)
RunLoop.main.run(until: Date().addingTimeInterval(0.08))
if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
    report("it opens gradually", widget.frame.height > small.height && widget.frame.height < 2 * 8 + 2 * 28,
           "\(widget.frame)")
}
if !still {
    report("its corners round off along the way", widget.radius > 16 && widget.radius < 18, "\(widget.radius)")
    let midway = widget.frame
    widget.show(widget.sessions.map { Session(id: $0.id, name: $0.name + "!", state: $0.state) })
    report("news arriving while it opens doesn't snap it open",
           widget.frame.height < 2 * 8 + 2 * 28 && widget.frame.height >= midway.height, "\(widget.frame)")
}
pump()
let opened = widget.frame
report("hover opens the list", opened.width >= 250 && opened.height == 2 * 8 + 2 * 28, "\(opened)")
report("the list grows from the same corner", opened.maxX == small.maxX && opened.minY == small.minY)
report("only the list is left once open", widget.pages == 1)
widget.setOpen(false); pump()
report("leaving closes it", widget.frame == small)

widget.moved(to: NSRect(x: screen.visibleFrame.minX + 40, y: screen.visibleFrame.maxY - 80,
                        width: small.width, height: 32))
let top = widget.frame
report("dragged to the top left, it stays there", top.minX == screen.visibleFrame.minX + 40, "\(top)")
widget.setOpen(true); pump()
report("there it opens down and to the right", widget.frame.minX == top.minX && widget.frame.maxY == top.maxY)
widget.setOpen(false); pump()
widget.setOpen(true); widget.setOpen(false); widget.setOpen(true); pump()
report("flicking in and out ends in the right shape",
       widget.frame.height == opened.height && widget.pages == 1, "\(widget.frame)")
widget.setOpen(false); pump()
report("solid black, with the dark look's colours",
       widget.contentView!.layer!.backgroundColor == NSColor.black.cgColor
       && widget.appearance?.name == .darkAqua)
// Resizing under a still pointer makes AppKit say it left and came back. Only
// where the pointer really is may open or close the list.
var pointer = NSPoint(x: widget.frame.midX, y: widget.frame.midY)
widget.pointer = { pointer }
widget.report(hover: true); pump()
report("pointer over it: opens", widget.isOpen)
widget.report(hover: false); pump()
report("told it left while still on it: stays open", widget.isOpen)
pointer = NSPoint(x: widget.frame.minX - 60, y: widget.frame.midY)
widget.pointerMoved()
report("pointer moves away, with no exit reported: closes at once", !widget.isOpen)
pump()
widget.report(hover: true); pump()
report("told it came back while away: stays closed", !widget.isOpen)
// Dragged by the pointer: it follows, stays where it is let go, and is remembered.
widget.setOpen(false); pump()
let before = widget.frame
pointer = NSPoint(x: before.midX, y: before.midY)
widget.press()
pointer.x += 200; pointer.y -= 120
widget.drag()
let dragged = before.offsetBy(dx: 200, dy: -120)
report("it follows the pointer while dragged", widget.frame == dragged, "\(widget.frame)")
widget.release(); pointer = .zero; widget.pointerMoved(); pump()
report("it stays where it was let go", widget.frame == dragged, "\(widget.frame)")
widget.setOpen(true); pump(); widget.setOpen(false); pump()
report("opening and closing doesn't send it back", widget.frame == dragged, "\(widget.frame)")
widget.press(); widget.release()
report("a click alone doesn't move it", widget.frame == dragged)
report("the place is remembered", UserDefaults(suiteName: suite)!.string(forKey: "anchor") != nil)

gone(other);  listed("a closed session leaves the list", ["fix the login: Done"])
gone(); unmark(); listed("all closed", []); pump()
report("and the widget goes", !widget.isVisible)

mark("h");   listed("no status file: the hook alone lists it", ["Claude: Done"])
unmark("h"); listed("no status file: working again drops it", [])

func checkQuit(_ name: String, _ expected: Bool) {
    pump()
    report(name, (quits > 0) == expected)
    quits = 0
}
func enable(_ on: Bool) {
    try! "{\"enabledPlugins\":{\"session-dots@session-dots\":\(on)}}"
        .write(toFile: "\(statusDir)/../settings.json", atomically: true, encoding: .utf8)
}
func settings(_ plugins: String) {
    try! "{\"enabledPlugins\":{\(plugins)}}"
        .write(toFile: "\(statusDir)/../settings.json", atomically: true, encoding: .utf8)
}
// A copy installed from Claude's directory goes by another name.
settings("\"session-dots@synced\":false,\"session-dots@session-dots\":true")
status("busy");                  checkQuit("one copy disabled, another enabled: keeps running", false)
settings("\"session-dots-extra@x\":false")
status("idle");                  checkQuit("another plugin disabled: keeps running", false)
settings("\"session-dots@synced\":false")
status("busy");                  checkQuit("directory copy disabled: quits", true)
enable(true);   status("busy");  checkQuit("plugin enabled: keeps running", false)
enable(false);  status("idle");  checkQuit("plugin disabled: quits", true)
try! FileManager.default.removeItem(atPath: "\(statusDir)/../settings.json")
status("busy");                  checkQuit("no settings file: keeps running", false)
unlink(CommandLine.arguments[0]);  checkQuit("app deleted by uninstall: quits", true)
UserDefaults.standard.removePersistentDomain(forName: suite)
exit(failed ? 1 : 0)
SWIFT

swiftc -swift-version 5 "$tmp/main.swift" -o "$tmp/test"
SESSION_DOTS_DIR="$tmp/markers" SESSION_DOTS_STATUS_DIR="$tmp/status" "$tmp/test"
