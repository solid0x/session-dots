// Session Dots: a small capsule of dots, one for each Claude Code session, which
// opens into a list of them on hover. A dot turns blue when its session has
// finished and orange when it needs you.
//
// Fully event-driven, no timers or polling:
//   * a kqueue vnode source on the sessions directory fires when the hook adds
//     or removes a session file;
//   * the same on Claude Code's own status files, which list the sessions and
//     change at once on the two events no hook reports: a permission approved,
//     and Esc;
//   * a kqueue process source per session fires when its `claude` process
//     exits, so crashed/killed sessions are dropped too.
//
// Only working sessions move, and Core Animation turns their spinners, so the
// app itself stays idle.

import AppKit

let statusDir: String = ProcessInfo.processInfo.environment["SESSION_DOTS_STATUS_DIR"]
    ?? (NSHomeDirectory() as NSString).appendingPathComponent(".claude/sessions")

let sessionsDir: String = ProcessInfo.processInfo.environment["SESSION_DOTS_DIR"]
    ?? (NSHomeDirectory() as NSString).appendingPathComponent(".claude/session-dots/sessions")

/// What Claude Code itself says about a running session, from
/// ~/.claude/sessions/<pid>.json. That file is internal to Claude Code, so
/// everything still works from the hooks alone when it is missing.
struct SessionStatus {
    let id: String
    let pid: pid_t
    let busy: Bool
    let blocked: Bool  // stopped on a question, such as a permission prompt
    let name: String?  // the session's name, or else its folder's

    init?(contentsOf path: String) {
        guard let data = FileManager.default.contents(atPath: path),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              json["kind"] as? String == "interactive",
              let id = json["sessionId"] as? String,
              let pid = json["pid"] as? Int,
              let status = json["status"] as? String
        else { return nil }
        self.id = id
        self.pid = pid_t(pid)
        // "shell": the turn has ended, but a background command or monitor is
        // still running and will wake Claude again.
        busy = status == "busy" || status == "shell"
        blocked = status == "waiting"
        let own = (json["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        name = own ?? (json["cwd"] as? String).map { ($0 as NSString).lastPathComponent }
    }
}

/// Whether the user has switched the plugin off. Its hooks stop then, but the
/// app would otherwise carry on from Claude Code's status files.
func pluginDisabled() -> Bool {
    let claudeDir = (statusDir as NSString).deletingLastPathComponent
    let path = (claudeDir as NSString).appendingPathComponent("settings.json")
    guard let data = FileManager.default.contents(atPath: path),
          let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let enabled = json["enabledPlugins"] as? [String: Any]
    else { return false }
    // It is named for where it came from: "@session-dots" from this repo's
    // marketplace, "@synced" from Claude's directory.
    let ours = enabled.filter { $0.key.hasPrefix("session-dots@") }.compactMap { $0.value as? Bool }
    return ours.contains(false) && !ours.contains(true)
}

enum State {
    case ready, working, done, needsYou

    var label: String {
        switch self {
        case .ready: return "Ready"
        case .working: return "Working"
        case .done: return "Done"
        case .needsYou: return "Needs you"
        }
    }

    var colour: NSColor {
        switch self {
        case .ready, .working: return .white  // told apart by ring and spinner
        case .done: return .systemBlue
        case .needsYou: return .systemOrange
        }
    }

    /// The word beside a name in the list. Where the dot has no colour of its
    /// own, the word is dimmed so that it doesn't read as part of the name.
    var textColour: NSColor {
        colour == .white ? NSColor.white.withAlphaComponent(0.5) : colour
    }
}

struct Session: Equatable {
    let id: String
    let name: String
    let state: State
}

final class Island: NSObject {
    var quit: () -> Void = { NSApp.terminate(nil) }
    let widget: Widget
    private var appSource: DispatchSourceFileSystemObject?
    private var dirSource: DispatchSourceFileSystemObject?
    private var watchers: [String: (pid: pid_t, source: DispatchSourceProcess)] = [:]
    /// Sessions seen working. One that stops is done even if no hook says so,
    /// while one that was only just opened is merely ready.
    private var worked = Set<String>()
    private var statusSource: DispatchSourceFileSystemObject?
    /// Keyed by file name. `last` outlives a read that catches a half-written file.
    private var statusFiles: [String: (source: DispatchSourceFileSystemObject, last: SessionStatus?)] = [:]

    init(defaults: UserDefaults = .standard) {
        widget = Widget(defaults: defaults)
        super.init()
    }

    func start() {
        try? FileManager.default.createDirectory(atPath: sessionsDir, withIntermediateDirectories: true)
        dirSource = changes(to: sessionsDir)
        watchForRemoval()
        statusSource = changes(to: statusDir)  // nil if this Claude Code has no status files
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.widget.place() }
        refresh()
    }

    /// Uninstalling the plugin deletes the folder the app was built into.
    private func watchForRemoval() {
        guard let path = Bundle.main.executablePath else { return }
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .delete, queue: .main)
        src.setEventHandler { [weak self] in self?.quit() }
        src.setCancelHandler { close(fd) }
        src.resume()
        appSource = src
    }

    /// Refreshes whenever the file or directory at `path` changes.
    private func changes(to path: String) -> DispatchSourceFileSystemObject? {
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .delete, .rename], queue: .main)
        src.setEventHandler { [weak self, weak src] in
            // A replaced file is a new file: forget this one so it gets reopened.
            if let src, !src.data.isDisjoint(with: [.delete, .rename]) {
                self?.forget(src)
            }
            self?.refresh()
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        return src
    }

    private func forget(_ source: DispatchSourceFileSystemObject) {
        for (name, file) in statusFiles where file.source === source {
            source.cancel()
            statusFiles[name] = nil
        }
    }

    /// The live sessions Claude Code reports, watching each file for changes.
    private func readStatuses() -> [String: SessionStatus] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: statusDir)) ?? [])
            .filter { $0.hasSuffix(".json") }
        for (name, file) in statusFiles where !names.contains(name) {
            file.source.cancel()
            statusFiles[name] = nil
        }
        var statuses: [String: SessionStatus] = [:]
        for name in names {
            let path = (statusDir as NSString).appendingPathComponent(name)
            // Watch before reading, so a change in between isn't lost.
            guard let source = statusFiles[name]?.source ?? changes(to: path) else { continue }
            let status = SessionStatus(contentsOf: path) ?? statusFiles[name]?.last
            statusFiles[name] = (source, status)
            if let status, kill(status.pid, 0) == 0 || errno != ESRCH {
                statuses[status.id] = status
            }
        }
        return statuses
    }

    /// Re-reads both directories and updates watchers and the widget.
    func refresh() {
        if pluginDisabled() { return quit() }
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: sessionsDir)) ?? []).filter { !$0.hasPrefix(".") }
        var marked: [String: pid_t] = [:]  // the hooks say these are waiting
        for name in names {
            let path = (sessionsDir as NSString).appendingPathComponent(name)
            let raw = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
            let pid = pid_t(raw.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            if pid > 0 && kill(pid, 0) != 0 && errno == ESRCH {
                try? fm.removeItem(atPath: path)  // owner died while we weren't watching
                continue
            }
            marked[name] = pid
        }
        let statuses = readStatuses()
        worked.formUnion(statuses.values.filter(\.busy).map(\.id))
        worked.formIntersection(statuses.keys)

        let ids = Set(statuses.keys).union(marked.keys)
        var pids: [String: pid_t] = [:]
        for id in ids {
            let pid = statuses[id]?.pid ?? marked[id] ?? 0
            guard pid > 0 else { continue }
            pids[id] = pid
            if watchers[id]?.pid != pid { watch(id, pid: pid, path: (sessionsDir as NSString).appendingPathComponent(id)) }
        }
        for (id, w) in watchers where pids[id] == nil {
            w.source.cancel()
            watchers[id] = nil
        }

        let sessions = ids.map { id -> Session in
            let status = statuses[id]
            let state: State
            // Claude's status wins while it says busy; otherwise either source will do.
            if status?.busy == true {
                state = .working
            } else if status?.blocked == true {
                state = .needsYou
            } else if marked[id] != nil || worked.contains(id) {
                state = .done
            } else {
                state = .ready
            }
            return Session(id: id, name: status?.name ?? "Claude", state: state)
        }
        widget.show(sessions.sorted { ($0.name, $0.id) < ($1.name, $1.id) })
    }

    private func watch(_ name: String, pid: pid_t, path: String) {
        watchers[name]?.source.cancel()
        let src = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        src.setEventHandler { [weak self] in
            // Only remove the file if it still belongs to the exited process.
            let raw = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
            if pid_t(raw.trimmingCharacters(in: .whitespacesAndNewlines)) == pid {
                try? FileManager.default.removeItem(atPath: path)
            }
            self?.refresh()
        }
        src.resume()
        watchers[name] = (pid, src)
    }

}

/// The floating widget: a capsule with a dot per session, which opens into the
/// list while the pointer is over it. It can be dragged anywhere and stays
/// there, on every desktop.
final class Widget: NSPanel {
    private(set) var sessions: [Session] = []
    private(set) var summary = ""
    private(set) var isOpen = false
    /// Where the pointer is, on the screen.
    var pointer: () -> NSPoint = { NSEvent.mouseLocation }
    private var destination = NSRect.zero  // where the current shape is headed
    private var grip: NSSize?  // where the pointer took hold, while the button is down
    private var dragged = false
    private var monitors: [Any] = []  // follow the pointer while the list is open
    /// A change of shape on its way, and the clock that draws it.
    private var morph: (from: NSRect, to: NSRect, fromRadius: CGFloat, toRadius: CGFloat, start: CFTimeInterval)?
    private var clock: CADisplayLink?
    private static let morphTime: CFTimeInterval = 0.36

    private static let height: CGFloat = 32  // closed; the ends are half circles
    private static let row: CGFloat = 28
    private static let padding: CGFloat = 8  // above and below the rows
    private static let listWidth: CGFloat = 250
    private static let margin: CGFloat = 14  // from the screen's edges, to start with
    private static let mostDots = 8

    private let defaults: UserDefaults
    private let surface = Surface()
    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        super.init(contentRect: NSRect(x: 0, y: 0, width: 100, height: Widget.height),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .statusBar
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        appearance = NSAppearance(named: .darkAqua)  // white text on black, whatever the system's look
        contentView = surface
        surface.onHover = { [weak self] _ in self?.pointerMoved() }
        // Dragged by hand: AppKit's performDrag returns before the window has
        // moved, so where it was let go couldn't be remembered.
        surface.onPress = { [weak self] in
            guard let self else { return }
            self.finishMorph()  // hold a shape that has stopped changing
            let at = self.pointer()
            self.grip = NSSize(width: at.x - self.frame.minX, height: at.y - self.frame.minY)
        }
        surface.onDrag = { [weak self] in
            guard let self, let grip = self.grip else { return }
            let at = self.pointer()
            self.dragged = true
            self.setFrameOrigin(NSPoint(x: at.x - grip.width, y: at.y - grip.height))
        }
        surface.onRelease = { [weak self] in
            guard let self else { return }
            self.grip = nil
            guard self.dragged else { return }
            self.dragged = false
            self.moved(to: self.frame)
            self.destination = self.frame
        }
    }

    /// Lists these sessions, appearing or going away as needed.
    func show(_ new: [Session]) {
        let old = sessions
        guard new != old else { return }
        sessions = new
        summary = Widget.summarize(new)
        if new.isEmpty {
            follow(false)
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.2
                animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                guard let self, self.sessions.isEmpty else { return }  // back again
                self.orderOut(nil)
            })
            return
        }
        redraw()
        if old.isEmpty {
            isOpen = false
            redraw()
            alphaValue = 0
            orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.3
                animator().alphaValue = 1
            }
        } else if new.contains(where: { s in
            (s.state == .done || s.state == .needsYou) && old.first { $0.id == s.id }?.state != s.state
        }) {
            hop()
        }
    }

    private var pointerIsOver: Bool { destination.insetBy(dx: -2, dy: -2).contains(pointer()) }

    /// Opens or closes according to where the pointer is. What AppKit reports
    /// about it coming and going is only a prompt to look: resizing the window
    /// under a still pointer reports both, which once kept the list opening and
    /// closing for ever.
    func pointerMoved() {
        guard grip == nil else { return }  // no resizing while it is being held
        setOpen(destination.insetBy(dx: -2, dy: -2).contains(pointer()))
    }

    /// An exit can go unreported, so while open the pointer is also followed.
    private func follow(_ on: Bool) {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        guard on else { return }
        monitors = [
            NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in self?.pointerMoved() },
            NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
                self?.pointerMoved()
                return event
            },
        ].compactMap { $0 }
    }

    func setOpen(_ open: Bool) {
        guard open != isOpen, !sessions.isEmpty else { return }
        isOpen = open
        follow(open)
        redraw(animated: !reduceMotion)
    }

    /// The most pressing thing, in a few words.
    private static func summarize(_ sessions: [Session]) -> String {
        func count(_ state: State) -> Int { sessions.filter { $0.state == state }.count }
        if count(.needsYou) > 0 { return "\(count(.needsYou)) \(count(.needsYou) == 1 ? "needs" : "need") you" }
        if count(.done) > 0 { return "\(count(.done)) done" }
        if count(.working) > 0 { return "\(count(.working)) working" }
        return "Ready"
    }

    // MARK: Place

    /// The corner that stays put as the widget grows: the one nearest the
    /// screen's own corner.
    private var anchor: NSPoint {
        if let saved = defaults.string(forKey: "anchor") { return NSPointFromString(saved) }
        let visible = NSScreen.screens.first?.visibleFrame ?? .zero
        return NSPoint(x: visible.maxX - Widget.margin, y: visible.minY + Widget.margin)
    }

    func moved(to frame: NSRect) {
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: frame.midX, y: frame.midY)) })
                ?? NSScreen.screens.first else { return }
        let corner = NSPoint(x: frame.midX > screen.frame.midX ? frame.maxX : frame.minX,
                             y: frame.midY > screen.frame.midY ? frame.maxY : frame.minY)
        defaults.set(NSStringFromPoint(corner), forKey: "anchor")
        place()
    }

    /// Where a widget of this size goes: at the anchor, kept on a screen.
    /// `right` and `top` say which of its corners is the fixed one.
    private func home(_ size: NSSize) -> (frame: NSRect, right: Bool, top: Bool) {
        let corner = anchor
        guard let screen = NSScreen.screens.first(where: { $0.frame.insetBy(dx: -1, dy: -1).contains(corner) })
                ?? NSScreen.screens.first else { return (NSRect(origin: frame.origin, size: size), true, false) }
        let right = corner.x > screen.frame.midX, top = corner.y > screen.frame.midY
        var origin = NSPoint(x: right ? corner.x - size.width : corner.x,
                             y: top ? corner.y - size.height : corner.y)
        let visible = screen.visibleFrame
        origin.x = max(visible.minX, min(origin.x, visible.maxX - size.width))
        origin.y = max(visible.minY, min(origin.y, visible.maxY - size.height))
        return (NSRect(origin: origin, size: size), right, top)
    }

    /// Moves the widget back to its anchor.
    func place() {
        finishMorph()
        setFrame(home(frame.size).frame, display: true)
        invalidateShadow()
    }

    /// One small hop: a session finished, or one needs you.
    private func hop() {
        guard !reduceMotion, !isOpen else { return }
        finishMorph()  // hop from where it was headed, not from half way
        let end = frame
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.15
            animator().setFrame(end.offsetBy(dx: 0, dy: 8), display: true)
        }, completionHandler: {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.25
                self.animator().setFrame(end, display: true)
            }
        })
    }

    // MARK: Contents

    private func redraw(animated: Bool = false) {
        let (views, size) = isOpen ? list() : capsule()
        let target = home(size)
        let radius = isOpen ? 18 : Widget.height / 2
        destination = target.frame
        // News arriving mid-change carries on from here rather than snapping.
        let animated = animated || morph != nil
        surface.show(views, size: size, right: target.right, top: target.top, animated: animated)
        guard animated else {
            setFrame(target.frame, display: true)
            surface.radius = radius
            return invalidateShadow()
        }
        morph = (frame, target.frame, surface.radius, radius, CACurrentMediaTime())
        guard clock == nil else { return }
        // In step with the screen, up to 120 times a second on ProMotion.
        clock = surface.displayLink(target: self, selector: #selector(tick))
        clock?.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        clock?.add(to: .main, forMode: .common)
    }

    @objc private func tick() {
        guard let morph else { return finishMorph() }
        draw(morph, at: min(1, (CACurrentMediaTime() - morph.start) / Widget.morphTime))
    }

    private func finishMorph() {
        if let morph { draw(morph, at: 1) }
    }

    /// The shape and contents `t` of the way through a change, from 0 to 1. It
    /// follows a damped spring: a gentle start and a long, soft landing.
    private func draw(_ morph: (from: NSRect, to: NSRect, fromRadius: CGFloat, toRadius: CGFloat, start: CFTimeInterval),
                      at t: Double) {
        let p = t < 1 ? CGFloat(1 - (1 + 10 * t) * exp(-10 * t)) : 1
        // Each value moves by whole points, so the fixed edges don't shimmer.
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { t < 1 ? a + ((b - a) * p).rounded() : b }
        let x = mix(morph.from.minX, morph.to.minX), y = mix(morph.from.minY, morph.to.minY)
        setFrame(NSRect(x: x, y: y, width: mix(morph.from.maxX, morph.to.maxX) - x,
                        height: mix(morph.from.maxY, morph.to.maxY) - y), display: true)
        surface.radius = morph.fromRadius + (morph.toRadius - morph.fromRadius) * p
        surface.fade(t)
        invalidateShadow()  // the shadow keeps the shape all the way
        guard t == 1 else { return }
        self.morph = nil
        clock?.invalidate()
        clock = nil
    }

    private func capsule() -> ([NSView], NSSize) {
        let mid = Widget.height / 2
        var views: [NSView] = sessions.prefix(Widget.mostDots).enumerated().map { i, session in
            dot(session.state, at: NSPoint(x: 14 + CGFloat(i) * 15, y: mid - 4.5), size: 9)
        }
        let start = 14 + CGFloat(views.count) * 15 + 3
        let text = label(summary, size: 12, weight: .medium, colour: .white)
        text.setFrameOrigin(NSPoint(x: start, y: (mid - text.frame.height / 2).rounded()))
        views.append(text)
        return (views, NSSize(width: start + text.frame.width + 14, height: Widget.height))
    }

    private func list() -> ([NSView], NSSize) {
        let size = NSSize(width: max(Widget.listWidth, capsule().1.width),
                          height: 2 * Widget.padding + CGFloat(sessions.count) * Widget.row)
        var views: [NSView] = []
        for (i, session) in sessions.enumerated() {
            let mid = size.height - Widget.padding - (CGFloat(i) + 0.5) * Widget.row
            let state = label(session.state.label, size: 11, weight: .regular, colour: session.state.textColour)
            state.setFrameOrigin(NSPoint(x: size.width - state.frame.width - 14,
                                         y: (mid - state.frame.height / 2).rounded()))
            let name = label(session.name, size: 12, weight: .regular, colour: .white)
            name.lineBreakMode = .byTruncatingTail
            name.frame = NSRect(x: 32, y: (mid - name.frame.height / 2).rounded(),
                                width: min(name.frame.width, state.frame.minX - 32 - 8), height: name.frame.height)
            views += [dot(session.state, at: NSPoint(x: 14, y: mid - 4), size: 8), name, state]
        }
        return (views, size)
    }

    private func label(_ text: String, size: CGFloat, weight: NSFont.Weight, colour: NSColor) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = colour
        field.sizeToFit()
        return field
    }

    private func dot(_ state: State, at origin: NSPoint, size: CGFloat) -> NSView {
        let view = Dot(frame: NSRect(origin: origin, size: NSSize(width: size, height: size)))
        view.state = state
        return view
    }
}

/// A session's dot, in the system's colours so that it suits light and dark.
/// A working one is a small spinner, turned by Core Animation.
final class Dot: NSView {
    var state = State.ready {
        didSet { if state == .working && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { spin() } }
    }
    private var spinning = false

    private func spin() {
        spinning = true
        layer = CALayer()
        wantsLayer = true
        let arc = CAShapeLayer()
        arc.bounds = bounds.insetBy(dx: -1, dy: -1)  // a touch larger than a dot, to read as a ring
        arc.position = CGPoint(x: bounds.midX, y: bounds.midY)
        arc.path = CGPath(ellipseIn: arc.bounds.insetBy(dx: 1, dy: 1), transform: nil)
        arc.fillColor = nil
        arc.strokeColor = NSColor.white.cgColor  // as its "Working" label
        arc.lineWidth = 1.8
        arc.lineCap = .round
        arc.strokeEnd = 0.68
        let turn = CABasicAnimation(keyPath: "transform.rotation.z")
        turn.fromValue = 0
        turn.toValue = -2 * Double.pi
        turn.duration = 0.9
        turn.repeatCount = .infinity
        // A start in the past, so that redrawing the widget doesn't jerk it back.
        turn.beginTime = .leastNonzeroMagnitude
        turn.isRemovedOnCompletion = false
        turn.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
        arc.add(turn, forKey: "spin")
        layer?.addSublayer(arc)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !spinning else { return }
        state.colour.set()
        if state == .ready {
            let ring = NSBezierPath(ovalIn: bounds.insetBy(dx: 0.75, dy: 0.75))
            ring.lineWidth = 1.5
            ring.stroke()
        } else {
            NSBezierPath(ovalIn: bounds).fill()
        }
    }
}

/// The widget's black body. It reports the pointer coming and going, and
/// drags, without the app needing to be the active one.
final class Surface: NSView {
    var onHover: ((Bool) -> Void)?
    var onPress: (() -> Void)?
    var onDrag: (() -> Void)?
    var onRelease: (() -> Void)?
    private let content = NSView()
    /// What is showing now; an older page may still be fading out beneath it.
    private var page = NSView()
    private var leaving: NSView?
    var radius: CGFloat {
        get { layer?.cornerRadius ?? 0 }
        set { layer?.cornerRadius = newValue }
    }
    var pages: Int { content.subviews.count }
    var dots: [Dot] { page.subviews.compactMap { $0 as? Dot } }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true  // nothing pokes past the corners mid-change
        content.wantsLayer = true
        content.layer?.masksToBounds = true
        content.autoresizingMask = [.width, .height]
        addSubview(content)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Swaps in a new page of `size`. It stays against the corner named by
    /// `right` and `top` while the window grows or shrinks around it.
    func show(_ views: [NSView], size: NSSize, right: Bool, top: Bool, animated: Bool) {
        if !animated {
            frame = NSRect(origin: .zero, size: size)
            content.frame = bounds
        }
        leaving?.removeFromSuperview()
        leaving = animated ? page : nil
        page = NSView(frame: NSRect(x: right ? content.bounds.width - size.width : 0,
                                    y: top ? content.bounds.height - size.height : 0,
                                    width: size.width, height: size.height))
        page.subviews = views
        page.autoresizingMask = [right ? .minXMargin : .maxXMargin, top ? .minYMargin : .maxYMargin]
        if animated {
            page.alphaValue = 0
            content.addSubview(page)
        } else {
            content.subviews = [page]
        }
    }

    /// The old page goes before the new one comes, so their words don't overlap.
    func fade(_ t: Double) {
        leaving?.alphaValue = max(0, 1 - t / 0.2)
        page.alphaValue = min(1, max(0, (t - 0.1) / 0.45))
        if t >= 1 {
            leaving?.removeFromSuperview()
            leaving = nil
        }
    }

    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }  // not the labels
    override func mouseDown(with event: NSEvent) { onPress?() }
    override func mouseDragged(with event: NSEvent) { onDrag?() }
    override func mouseUp(with event: NSEvent) { onRelease?() }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let island = Island()
island.start()
app.run()
