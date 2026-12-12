import AppKit

enum DisplayScope: RawRepresentable, Equatable {
    case all, external, display(UUID)

    init?(rawValue: String) {
        switch rawValue {
        case "all": self = .all
        case "external": self = .external
        default:
            guard let id = UUID(uuidString: rawValue) else { return nil }
            self = .display(id)
        }
    }

    var rawValue: String {
        switch self {
        case .all: "all"
        case .external: "external"
        case let .display(uuid): uuid.uuidString
        }
    }

    static func uuid(of display: CGDirectDisplayID) -> UUID? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue()
        else { return nil }
        return UUID(uuidString: CFUUIDCreateString(nil, uuid) as String)
    }

    func matches(_ display: CGDirectDisplayID) -> Bool {
        guard case let .display(uuid) = self else { return true }
        return Self.uuid(of: display) == uuid
    }
}

enum OtherScreenShade: String {
    case off, builtin, dim, black
}

struct DisplaySettings: Equatable {
    var scope: DisplayScope = .all
    var shade: OtherScreenShade = .builtin

    static func read() -> Self {
        Self(scope: read("displays", default: .all), shade: read("shade", default: .builtin))
    }

    static func read<Value: RawRepresentable>(_ key: String, default fallback: Value) -> Value
        where Value.RawValue == String
    {
        guard let url = subsystemSupportURL(key),
              let text = try? String(contentsOf: url, encoding: .utf8)
        else { return fallback }
        return Value(rawValue: text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? fallback
    }
}

enum ManualDisplayDim {
    static let percentRange = 1 ... 95

    static var url: URL? { subsystemSupportURL("display-dim.json") }

    static func write(_ settings: [UUID: Int], to url: URL) throws {
        if settings.isEmpty {
            do {
                try FileManager.default.removeItem(at: url)
            } catch CocoaError.fileNoSuchFile {
                return
            }
            return
        }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
        )
        try JSONEncoder().encode(settings).write(to: url, options: .atomic)
    }

    static func read(from url: URL) throws -> [UUID: Int] {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return [:]
        }
        let settings = try JSONDecoder().decode([UUID: Int].self, from: data)
        return settings.filter { percentRange.contains($0.value) }
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

@MainActor
final class PlaybackDisplays: NSObject {
    private var manualDim: [UUID: Int] = [:]
    private var connectedExternalDisplays: Set<UUID>?
    private var ignoredManualFile: Data?
    private var playbackShade: OtherScreenShade = .off
    private var playbackDisplay: CGDirectDisplayID?
    private var panels: [CGDirectDisplayID: NSPanel] = [:]
    var onManualReset: (() -> Void)?

    func effectiveDisplaySettings() -> DisplaySettings {
        var settings = DisplaySettings.read()
        if !manualDim.isEmpty {
            settings.shade = .off
        }
        return settings
    }

    /// AX and Core Graphics use global coordinates from the top left.
    /// NSScreen.frame, used to position the panels below, uses AppKit coordinates.
    static func externalDisplay(containing point: CGPoint) -> CGDirectDisplayID? {
        for screen in NSScreen.screens {
            guard let id = screen.displayID,
                  CGDisplayBounds(id).contains(point),
                  CGDisplayIsBuiltin(id) == 0,
                  CGDisplayIsInMirrorSet(id) == 0,
                  CGDisplayIsInHWMirrorSet(id) == 0
            else { continue }
            return id
        }
        return nil
    }

    /// Dock can miss the entry event when Houdini starts inside a fullscreen Space.
    /// The Spaces preference is undocumented. Only accept a matching *visible*
    /// window ID and owner; stale, incomplete or unfamiliar records are ignored.
    static func externalFullscreenWindow(of pid: pid_t) -> CGDirectDisplayID? {
        guard let configuration = CFPreferencesCopyAppValue(
                  "SpacesDisplayConfiguration" as CFString, "com.apple.spaces" as CFString,
              ) as? [String: Any],
              let management = configuration["Management Data"] as? [String: Any],
              let monitors = management["Monitors"] as? [[String: Any]]
        else { return nil }

        var fullscreenIDs = Set<CGWindowID>()
        for monitor in monitors {
            guard let spaces = monitor["Spaces"] as? [[String: Any]] else { continue }
            for space in spaces where space["type"] as? Int == 4 && space["pid"] as? pid_t == pid {
                if let id = space["fs_wid"] as? CGWindowID {
                    fullscreenIDs.insert(id)
                }
            }
        }
        guard !fullscreenIDs.isEmpty,
              let windows = CGWindowListCopyWindowInfo(
                  [.optionOnScreenOnly, .excludeDesktopElements],
                  kCGNullWindowID,
              ) as? [[String: Any]]
        else { return nil }

        let screens = NSScreen.screens.compactMap(\.displayID).map { CGDisplayBounds($0) }
        var precedingWindows: [CGRect] = []
        for window in windows where window[kCGWindowOwnerPID as String] as? pid_t == pid
            && window[kCGWindowLayer as String] as? Int == 0
        {
            guard let id = window[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds),
                  screens.contains(where: { !$0.intersection(rect).isEmpty }),
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > 0
            else { continue }
            if fullscreenIDs.contains(id) {
                let center = CGPoint(x: rect.midX, y: rect.midY)
                guard let display = externalDisplay(containing: center) else { return nil }
                // Chromium has separate toolbar windows above its fullscreen window.
                // A foreground document on another screen makes the target ambiguous.
                let displayBounds = CGDisplayBounds(display)
                guard !precedingWindows.contains(where: { frame in
                    frame.contains(center) || screens
                        .contains { $0 != displayBounds && !$0.intersection(frame).isEmpty }
                }) else { return nil }
                return display
            }
            precedingWindows.append(rect)
        }
        return nil
    }

    static func listDisplays(includeBuiltIn: Bool) {
        for screen in NSScreen.screens {
            guard let id = screen.displayID,
                  includeBuiltIn || CGDisplayIsBuiltin(id) == 0,
                  let uuid = DisplayScope.uuid(of: id)
            else { continue }
            print("\(uuid.uuidString)  \(screen.localizedName)")
        }
    }

    func start() {
        NotificationCenter.default.addObserver(
            self, selector: #selector(screensDidChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil,
        )
        connectedExternalDisplays = Self.externalDisplayUUIDs()
        resetManualDim()
    }

    @objc private func screensDidChange() {
        let current = Self.externalDisplayUUIDs()
        let disconnected = connectedExternalDisplays.map { !$0.isSubset(of: current) } ?? false
        connectedExternalDisplays = current
        if disconnected, !manualDim.isEmpty {
            resetManualDim()
            onManualReset?()
        }
        render()
    }

    private static func externalDisplayUUIDs() -> Set<UUID> {
        Set(NSScreen.screens.compactMap { screen in
            guard let id = screen.displayID, CGDisplayIsBuiltin(id) == 0 else { return nil }
            return DisplayScope.uuid(of: id)
        })
    }

    private func resetManualDim() {
        manualDim = [:]
        guard let url = ManualDisplayDim.url else { return }
        // If a stale request cannot be removed, don't apply it on the next SIGHUP.
        ignoredManualFile = try? Data(contentsOf: url)
        do {
            try ManualDisplayDim.write([:], to: url)
            ignoredManualFile = nil
        } catch {
            warn("could not clear manual display dim settings: \(error)")
        }
    }

    func reloadManualDim() {
        if let url = ManualDisplayDim.url {
            do {
                if let ignoredManualFile, (try? Data(contentsOf: url)) == ignoredManualFile {
                    manualDim = [:]
                } else {
                    ignoredManualFile = nil
                    manualDim = try ManualDisplayDim.read(from: url)
                }
            } catch {
                manualDim = [:]
                warn("ignoring invalid manual display dim settings: \(error)")
            }
        }
    }

    func stop() {
        NotificationCenter.default.removeObserver(self)
        resetManualDim()
        update(shade: .off, playbackDisplay: nil)
    }

    func update(shade: OtherScreenShade, playbackDisplay: CGDirectDisplayID?) {
        playbackShade = shade
        self.playbackDisplay = playbackDisplay
        if manualDim.isEmpty {
            render()
        }
    }

    func render() {
        let screens = NSScreen.screens
        let manual = !manualDim.isEmpty
        let shade = !manual && playbackDisplay != nil
            && screens.contains { $0.displayID == playbackDisplay } ? playbackShade : .off
        var backlight: (display: CGDirectDisplayID, fraction: Float)?
        var active = Set<CGDirectDisplayID>()
        for screen in screens {
            guard let id = screen.displayID else { continue }

            let isBuiltIn = CGDisplayIsBuiltin(id) != 0
            let opacity: CGFloat
            if manual {
                guard CGDisplayIsInMirrorSet(id) == 0,
                      CGDisplayIsInHWMirrorSet(id) == 0,
                      let uuid = DisplayScope.uuid(of: id),
                      let percent = manualDim[uuid]
                else { continue }
                if isBuiltIn {
                    backlight = (id, Float(100 - percent) / 100)
                    continue
                }
                opacity = CGFloat(percent) / 100
            } else {
                guard shade != .off, id != playbackDisplay else { continue }
                if isBuiltIn, shade == .builtin || shade == .dim {
                    backlight = (id, 0.25)
                    continue
                }
                guard shade != .builtin else { continue }
                opacity = shade == .dim ? 0.75 : 1
            }
            active.insert(id)
            let panel: NSPanel
            if let existing = panels[id] {
                panel = existing
            } else {
                panel = NSPanel(
                    contentRect: screen.frame,
                    styleMask: [.borderless, .nonactivatingPanel],
                    backing: .buffered,
                    defer: false,
                )
                panel.backgroundColor = .black
                panel.hasShadow = false
                panel.hidesOnDeactivate = false
                panel.ignoresMouseEvents = true
                panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1)
                panel.collectionBehavior = [
                    .canJoinAllSpaces,
                    .fullScreenAuxiliary,
                    .stationary,
                    .ignoresCycle,
                ]
                panels[id] = panel
            }
            if panel.frame != screen.frame {
                panel.setFrame(screen.frame, display: true)
            }
            if panel.alphaValue != opacity {
                panel.alphaValue = opacity
            }
            if !panel.isVisible {
                panel.orderFrontRegardless()
            }
        }
        if let backlight {
            BuiltInBacklight.shared.dim(backlight.display, fraction: backlight.fraction)
        } else {
            BuiltInBacklight.shared.restore()
        }
        for id in panels.keys.filter({ !active.contains($0) }) {
            panels.removeValue(forKey: id)?.orderOut(nil)
        }
    }
}
