import AppKit
import Carbon.HIToolbox

private func keyRemapperTapCallback(
    proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let tap = Unmanaged<KeyRemapperTap>.fromOpaque(userInfo).takeUnretainedValue()

    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        MainActor.assumeIsolated { tap.reenable() }
        return Unmanaged.passUnretained(event)
    }

    guard event.getIntegerValueField(.eventSourceUserData) != KeyRemapperTap.syntheticTag else {
        return Unmanaged.passUnretained(event)
    }

    let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
    let isAutorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
    let flags = event.flags

    let decision = MainActor.assumeIsolated {
        tap.handle(type: type, keyCode: keyCode, flags: flags, isAutorepeat: isAutorepeat)
    }

    switch decision {
    case .pass:
        return Unmanaged.passUnretained(event)
    case .suppress:
        return nil
    case .rewrite(let newKeyCode, let newFlags):
        event.setIntegerValueField(.keyboardEventKeycode, value: Int64(newKeyCode))
        event.flags = newFlags
        return Unmanaged.passUnretained(event)
    }
}

/// HID-level remaps (Caps Lock → F18, Fn/Globe → Left Control) applied via `hidutil`.
private enum HIDKeyRemap {
    // Caps Lock (0x700000039) → F18 (0x70000006D)
    // Fn/Globe (0xFF00000003) → Left Control (0x7000000E0)
    private static let mappingOn =
        #"{"UserKeyMapping":[{"HIDKeyboardModifierMappingSrc":30064771129,"HIDKeyboardModifierMappingDst":30064771181},{"HIDKeyboardModifierMappingSrc":1095216660483,"HIDKeyboardModifierMappingDst":30064771296}]}"#
    private static let mappingOff = #"{"UserKeyMapping":[]}"#
    private static let queue = DispatchQueue(label: "com.tinycast.hid-remap", qos: .utility)

    static func enable() {
        queue.async { apply(mappingOn) }
    }

    static func disableBlocking() {
        apply(mappingOff)
    }

    private static func apply(_ mapping: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hidutil")
        process.arguments = ["property", "--set", mapping]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            NSLog("Tinycast: hidutil remap failed: %@", error.localizedDescription)
        }
    }
}

/// Replaces Karabiner-Elements directly inside Tinycast with zero IPC overhead.
@MainActor
final class KeyRemapperTap {
    enum Decision {
        case pass
        case suppress
        case rewrite(keyCode: Int, flags: CGEventFlags)
    }

    nonisolated static let syntheticTag: Int64 = 0x5459_524D  // 'TYRM'

    private static let hyperFlags: CGEventFlags = [
        .maskCommand, .maskControl, .maskAlternate, .maskShift
    ]
    private static let mainModMask: CGEventFlags = [
        .maskCommand, .maskControl, .maskAlternate, .maskShift
    ]

    var onTogglePalette: (() -> Void)?
    var onOpenNativeExtension: ((String) -> Void)?
    var onShowHUD: ((String) -> Void)?
    var onDismissHUD: (() -> Void)?

    private var tapPort: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var started = false

    // Chord / layer state
    private var cmdModeHold = false
    private var capsUsedWithOtherKey = false
    private var appPrefix = false
    private var appPrefixUsed = false
    private var pendingBrowserKeyUp = false
    private var windowPrefix = false
    private var resizeLayer = 0  // 0 = off, 1 = layout, 2 = split
    private var dictating = false
    private var suppressedKeyUps: Set<Int> = []

    func start() {
        guard !started else { return }
        started = true
        HIDKeyRemap.enable()
        installTap()
    }

    func prepareForTermination() {
        removeTap()
        if started {
            started = false
            HIDKeyRemap.disableBlocking()
        }
    }

    func reenable() {
        if let tapPort {
            CGEvent.tapEnable(tap: tapPort, enable: true)
        }
    }

    private func installTap() {
        guard tapPort == nil else { return }
        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard
            let port = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: keyRemapperTapCallback,
                userInfo: refcon)
        else {
            NSLog("Tinycast: KeyRemapperTap could not create CGEventTap (Accessibility required)")
            return
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        tapPort = port
        runLoopSource = source
    }

    private func removeTap() {
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        if let port = tapPort {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
            tapPort = nil
        }
    }

    // MARK: - Event handling

    func handle(type: CGEventType, keyCode: Int, flags: CGEventFlags, isAutorepeat: Bool)
        -> Decision
    {
        let mods = flags.intersection(Self.mainModMask)
        let isDown = (type == .keyDown)
        let isUp = (type == .keyUp)
        let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""

        // Handle key-ups for keys whose key-down we suppressed.
        if isUp {
            if keyCode == kVK_ANSI_R, dictating {
                dictating = false
                Self.runShell("/Users/justaspolikevicius/.dotfiles/dictate.sh", ["stop"])
                suppressedKeyUps.remove(keyCode)
                return .suppress
            }
            if keyCode == kVK_ANSI_B, pendingBrowserKeyUp {
                pendingBrowserKeyUp = false
                suppressedKeyUps.remove(keyCode)
                onOpenNativeExtension?("browser")
                return .suppress
            }
            if keyCode == kVK_ANSI_A, appPrefix {
                let fireApps = !appPrefixUsed
                appPrefix = false
                appPrefixUsed = false
                suppressedKeyUps.remove(keyCode)
                if fireApps {
                    onOpenNativeExtension?("apps")
                }
                return .suppress
            }
            if keyCode == kVK_F18 {
                let wasAlone = cmdModeHold && !capsUsedWithOtherKey
                cmdModeHold = false
                windowPrefix = false
                // Note: keep appPrefix alive if A is still physically held so rolling off Caps works.
                suppressedKeyUps.remove(keyCode)
                if wasAlone {
                    onTogglePalette?()
                }
                return .suppress
            }
            if suppressedKeyUps.remove(keyCode) != nil {
                return .suppress
            }
        }

        // 1. Disable Cmd+Tab globally.
        if keyCode == kVK_Tab, mods == .maskCommand {
            if isDown { suppressedKeyUps.insert(keyCode) }
            return .suppress
        }

        // 2. Native resize layer (level 1 & level 2).
        if resizeLayer > 0 {
            guard isDown else { return .suppress }
            if isAutorepeat { return .suppress }
            suppressedKeyUps.insert(keyCode)

            if keyCode == kVK_Escape {
                resizeLayer = 0
                onDismissHUD?()
                return .suppress
            }
            if resizeLayer == 1 {
                if keyCode == kVK_ANSI_F {
                    resizeLayer = 0
                    onDismissHUD?()
                    Self.postKey(kVK_ANSI_F, flags: [.maskSecondaryFn, .maskControl])
                    return .suppress
                }
                if keyCode == kVK_ANSI_S {
                    resizeLayer = 2
                    onShowHUD?("Split: L left half · R right half · Esc cancel")
                    return .suppress
                }
                return .suppress
            }
            if resizeLayer == 2 {
                if keyCode == kVK_ANSI_L {
                    resizeLayer = 0
                    onDismissHUD?()
                    Self.postKey(kVK_LeftArrow, flags: [.maskSecondaryFn, .maskControl])
                    return .suppress
                }
                if keyCode == kVK_ANSI_R {
                    resizeLayer = 0
                    onDismissHUD?()
                    Self.postKey(kVK_RightArrow, flags: [.maskSecondaryFn, .maskControl])
                    return .suppress
                }
                return .suppress
            }
        }

        // 3. Hyper+L -> enter resize layer (unless ScreenSharing).
        if isDown, !isAutorepeat, keyCode == kVK_ANSI_L, mods == Self.hyperFlags,
            frontmost != "com.apple.ScreenSharing"
        {
            enterResizeLayer()
            suppressedKeyUps.insert(keyCode)
            return .suppress
        }

        // 4. Firefox Developer Edition: Cmd+T / Cmd+L -> native Browser view (0ms!).
        if frontmost == "org.mozilla.firefoxdeveloperedition", mods == .maskCommand,
            (keyCode == kVK_ANSI_T || keyCode == kVK_ANSI_L)
        {
            if isDown, !isAutorepeat {
                suppressedKeyUps.insert(keyCode)
                onOpenNativeExtension?("browser")
            }
            return .suppress
        }

        // 5. Caps Lock (remapped to F18 via hidutil) — cmd_mode (unless ScreenSharing).
        if keyCode == kVK_F18, frontmost != "com.apple.ScreenSharing" {
            if isDown, !isAutorepeat {
                cmdModeHold = true
                capsUsedWithOtherKey = false
            }
            return .suppress
        }

        // 6. App prefix layer (while A is held after Caps Lock).
        if appPrefix, isDown {
            if keyCode == kVK_ANSI_A { return .suppress }  // swallow autorepeat of held A
            if isAutorepeat { return .suppress }
            capsUsedWithOtherKey = true
            switch keyCode {
            case kVK_ANSI_B:
                appPrefixUsed = true
                pendingBrowserKeyUp = true
                suppressedKeyUps.insert(keyCode)
                return .suppress
            case kVK_ANSI_K:
                appPrefixUsed = true
                suppressedKeyUps.insert(keyCode)
                AppsExtension.openApplication(named: "kitty")
                return .suppress
            case kVK_ANSI_S:
                appPrefixUsed = true
                suppressedKeyUps.insert(keyCode)
                AppsExtension.openApplication(named: "Slack")
                return .suppress
            case kVK_ANSI_F:
                appPrefixUsed = true
                suppressedKeyUps.insert(keyCode)
                AppsExtension.openApplication(named: "Finder")
                return .suppress
            default:
                break
            }
        }

        // 7. Window prefix layer (Caps + W, then F).
        if windowPrefix, isDown, keyCode == kVK_ANSI_F {
            if !isAutorepeat {
                windowPrefix = false
                capsUsedWithOtherKey = true
                suppressedKeyUps.insert(keyCode)
                Self.runShell(
                    "/opt/homebrew/bin/yabai", ["-m", "window", "--toggle", "windowed-fullscreen"])
            }
            return .suppress
        }

        // 8. Caps Lock hold chords (cmd_mode_hold == true).
        if cmdModeHold {
            if isDown { capsUsedWithOtherKey = true }
            switch keyCode {
            case kVK_ANSI_A:
                if isDown, !isAutorepeat {
                    appPrefix = true
                    appPrefixUsed = false
                    suppressedKeyUps.insert(keyCode)
                }
                return .suppress
            case kVK_ANSI_L:
                if isDown, !isAutorepeat {
                    enterResizeLayer()
                    suppressedKeyUps.insert(keyCode)
                }
                return .suppress
            case kVK_ANSI_S:
                if isDown, !isAutorepeat {
                    clearCmdMode()
                    suppressedKeyUps.insert(keyCode)
                    Self.postKey(kVK_ANSI_S, flags: Self.hyperFlags)
                }
                return .suppress
            case kVK_ANSI_T:
                if isDown, !isAutorepeat {
                    clearCmdMode()
                    suppressedKeyUps.insert(keyCode)
                    Self.postKey(kVK_ANSI_T, flags: Self.hyperFlags)
                }
                return .suppress
            case kVK_ANSI_W:
                if isDown, !isAutorepeat {
                    windowPrefix = true
                    suppressedKeyUps.insert(keyCode)
                }
                return .suppress
            case kVK_ANSI_R:
                if isDown, !isAutorepeat {
                    dictating = true
                    suppressedKeyUps.insert(keyCode)
                    Self.runShell("/Users/justaspolikevicius/.dotfiles/dictate.sh", ["start"])
                }
                return .suppress
            case kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
                kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9,
                kVK_ANSI_H, kVK_ANSI_J, kVK_ANSI_K:
                return .rewrite(keyCode: keyCode, flags: Self.hyperFlags)
            case kVK_ANSI_Semicolon:
                return .rewrite(keyCode: kVK_ANSI_H, flags: Self.hyperFlags)
            default:
                break
            }
        }

        // 9. Ctrl + p/n/f/b -> Up/Down/Right/Left arrows.
        if mods == .maskControl {
            let arrowKey: Int? = switch keyCode {
            case kVK_ANSI_P: kVK_UpArrow
            case kVK_ANSI_N: kVK_DownArrow
            case kVK_ANSI_F: kVK_RightArrow
            case kVK_ANSI_B: kVK_LeftArrow
            default: nil
            }
            if let arrowKey {
                var stripped = flags
                stripped.remove(.maskControl)
                return .rewrite(keyCode: arrowKey, flags: stripped)
            }
        }

        return .pass
    }

    private func clearCmdMode() {
        cmdModeHold = false
        windowPrefix = false
        appPrefix = false
        appPrefixUsed = false
    }

    private func enterResizeLayer() {
        clearCmdMode()
        resizeLayer = 1
        onShowHUD?("Layout: S → L/R · F fill · Esc cancel")
    }

    private static func postKey(_ keyCode: Int, flags: CGEventFlags) {
        let src = CGEventSource(stateID: .hidSystemState)
        if let down = CGEvent(
            keyboardEventSource: src, virtualKey: CGKeyCode(keyCode), keyDown: true)
        {
            down.flags = flags
            down.setIntegerValueField(.eventSourceUserData, value: syntheticTag)
            down.post(tap: .cghidEventTap)
        }
        if let up = CGEvent(
            keyboardEventSource: src, virtualKey: CGKeyCode(keyCode), keyDown: false)
        {
            up.flags = flags
            up.setIntegerValueField(.eventSourceUserData, value: syntheticTag)
            up.post(tap: .cghidEventTap)
        }
    }

    private static func runShell(_ executable: String, _ arguments: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }
}
