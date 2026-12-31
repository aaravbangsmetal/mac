import AppKit
import Carbon
import MacKit

/// Carbon hot-key callback. It runs on an arbitrary thread, so it only hops
/// to the main actor and never touches UI state directly.
private func macHotKeyCallback(
    _ nextHandler: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let userData else { return OSStatus(eventNotHandledErr) }
    let delegate = Unmanaged<AppDelegate>.fromOpaque(userData).takeUnretainedValue()
    Task { @MainActor in
        delegate.handleHotKey()
    }
    return noErr
}

/// Menu-bar app delegate: single instance, status item, global hotkey,
/// onboarding on first launch and the coordinator that owns the notch.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var coordinator: AppCoordinator?
    private var updater: UpdaterController?
    private var statusItem: NSStatusItem?
    private var sessionMenuItem: NSMenuItem?
    private var typedInputMenuItem: NSMenuItem?
    private var settingsMenuItem: NSMenuItem?
    private var welcomeMenuItem: NSMenuItem?
    private var updatesMenuItem: NSMenuItem?
    private var quitMenuItem: NSMenuItem?
    private let statusMenu = NSMenu()
    private var typedInput: TypedInputPanel?
    private var hotKeyRef: EventHotKeyRef?
    private var hotKeyHandlerRef: EventHandlerRef?

    // MARK: - Launch and termination

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if activateExistingInstanceAndTerminate() { return }

        _ = L10n.shared.adoptLanguageIfUnset(fromReplyLanguage: SettingsStore.shared.language)

        let coordinator = AppCoordinator.shared
        self.coordinator = coordinator
        coordinator.start()

        startUpdaterIfConfigured()
        installMainMenu()
        installStatusItem()
        installHotKey()

        if !UserDefaults.standard.bool(forKey: "didOnboard") {
            OnboardingController.show()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard coordinator != nil else { return }
        refreshMenuTitles()
        installMainMenu()
    }

    func applicationWillTerminate(_ notification: Notification) {
        updater?.stop()
        removeHotKey()
        coordinator?.stop()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Returns true when another copy is already running; that copy is brought
    /// forward and this process terminates.
    private func activateExistingInstanceAndTerminate() -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty else {
            return false
        }
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != currentPID }
        guard let existing = others.first else { return false }
        existing.activate(options: [.activateAllWindows])
        NSApp.terminate(nil)
        return true
    }

    private func startUpdaterIfConfigured() {
        #if !DEBUG
        let updater = UpdaterController.shared
        guard let feedHost = updater.feedURL?.host?.lowercased(),
              feedHost.split(separator: ".").last != "invalid",
              let publicKey = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
              Data(base64Encoded: publicKey)?.count == 32 else {
            return
        }

        updater.start()
        self.updater = updater
        #endif
    }

    // MARK: - Status item and menu

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            let productName = L10n.shared.t(.appName)
            let image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: productName)
            image?.isTemplate = true
            button.image = image
            button.toolTip = productName
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item
        buildStatusMenu()
    }

    private func buildStatusMenu() {
        statusMenu.autoenablesItems = false
        statusMenu.delegate = self

        let session = NSMenuItem(
            title: L10n.shared.t(.menuStartSession),
            action: #selector(toggleSessionFromMenu(_:)),
            keyEquivalent: ""
        )
        session.target = self
        statusMenu.addItem(session)
        sessionMenuItem = session

        statusMenu.addItem(.separator())

        let type = NSMenuItem(
            title: L10n.shared.t(.menuTypeToMac),
            action: #selector(showTypedInput(_:)),
            keyEquivalent: ""
        )
        type.target = self
        statusMenu.addItem(type)
        typedInputMenuItem = type

        let settings = NSMenuItem(
            title: L10n.shared.t(.menuSettings),
            action: #selector(openSettings(_:)),
            keyEquivalent: ","
        )
        settings.keyEquivalentModifierMask = [.command]
        settings.target = self
        statusMenu.addItem(settings)
        settingsMenuItem = settings

        let welcome = NSMenuItem(
            title: L10n.shared.t(.menuWelcome),
            action: #selector(openWelcome(_:)),
            keyEquivalent: ""
        )
        welcome.target = self
        statusMenu.addItem(welcome)
        welcomeMenuItem = welcome

        if updater != nil {
            let updates = NSMenuItem(
                title: L10n.shared.t(.menuCheckForUpdates),
                action: #selector(checkForUpdates(_:)),
                keyEquivalent: ""
            )
            updates.target = self
            statusMenu.addItem(updates)
            updatesMenuItem = updates
        }

        statusMenu.addItem(.separator())

        let quit = NSMenuItem(
            title: L10n.shared.t(.menuQuit),
            action: #selector(quitMac(_:)),
            keyEquivalent: "q"
        )
        quit.keyEquivalentModifierMask = [.command]
        quit.target = self
        statusMenu.addItem(quit)
        quitMenuItem = quit

        updateSessionMenuItem()
    }

    private func refreshMenuTitles() {
        sessionMenuItem?.title = L10n.shared.t((coordinator?.isSessionOpen ?? false) ? .menuStopSession : .menuStartSession)
        typedInputMenuItem?.title = L10n.shared.t(.menuTypeToMac)
        settingsMenuItem?.title = L10n.shared.t(.menuSettings)
        welcomeMenuItem?.title = L10n.shared.t(.menuWelcome)
        updatesMenuItem?.title = L10n.shared.t(.menuCheckForUpdates)
        quitMenuItem?.title = L10n.shared.t(.menuQuit)
    }

    private func updateSessionMenuItem() {
        let open = coordinator?.isSessionOpen ?? false
        sessionMenuItem?.title = L10n.shared.t(open ? .menuStopSession : .menuStartSession)
    }

    func menuWillOpen(_ menu: NSMenu) {
        if menu === statusMenu {
            refreshMenuTitles()
        }
    }

    @objc private func statusItemClicked(_ sender: Any?) {
        let event = NSApp.currentEvent
        let secondary = event?.type == .rightMouseUp
            || event?.modifierFlags.contains(.control) == true
        if secondary {
            showStatusMenu()
        } else {
            coordinator?.toggleSession()
            updateSessionMenuItem()
        }
    }

    /// Pops the status menu for right-click without leaving it permanently
    /// attached, so left-click can keep toggling the session.
    private func showStatusMenu() {
        updateSessionMenuItem()
        statusItem?.menu = statusMenu
        statusItem?.button?.performClick(nil)
        statusItem?.menu = nil
    }

    @objc private func toggleSessionFromMenu(_ sender: Any?) {
        coordinator?.toggleSession()
        updateSessionMenuItem()
    }

    @objc private func showTypedInput(_ sender: Any?) {
        guard let coordinator else { return }
        if typedInput == nil {
            typedInput = TypedInputPanel(coordinator: coordinator)
        }
        typedInput?.show()
    }

    @objc private func openSettings(_ sender: Any?) {
        NSApp.activate(ignoringOtherApps: true)
        SettingsWindowController.show()
    }

    @objc private func openWelcome(_ sender: Any?) {
        NSApp.activate(ignoringOtherApps: true)
        OnboardingController.show()
    }

    @objc private func checkForUpdates(_ sender: Any?) {
        updater?.checkForUpdates()
    }

    @objc private func quitMac(_ sender: Any?) {
        NSApp.terminate(nil)
    }

    // MARK: - Main menu (key equivalents while one of our windows is key)

    private func installMainMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu(title: L10n.shared.t(.appName))
        let settingsItem = NSMenuItem(
            title: L10n.shared.t(.menuSettings),
            action: #selector(openSettings(_:)),
            keyEquivalent: ","
        )
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        let quitItem = NSMenuItem(
            title: L10n.shared.t(.menuQuit),
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appMenu.addItem(quitItem)
        appItem.submenu = appMenu

        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: L10n.shared.t(.menuEdit))
        editMenu.addItem(withTitle: L10n.shared.t(.menuUndo), action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: L10n.shared.t(.menuRedo), action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: L10n.shared.t(.menuCut), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: L10n.shared.t(.actionCopy), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: L10n.shared.t(.menuPaste), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: L10n.shared.t(.menuSelectAll), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu

        NSApp.mainMenu = mainMenu
    }

    // MARK: - Global hotkey (Control + Option + Space)

    private func installHotKey() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        var handler: EventHandlerRef?
        let userData = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            macHotKeyCallback,
            1,
            &eventType,
            userData,
            &handler
        )
        guard installStatus == noErr, let handler else { return }
        hotKeyHandlerRef = handler

        var hotKey: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: OSType(0x4D414350), id: 1)
        let registerStatus = RegisterEventHotKey(
            UInt32(kVK_Space),
            UInt32(controlKey | optionKey),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKey
        )
        if registerStatus == noErr, let hotKey {
            hotKeyRef = hotKey
        } else {
            RemoveEventHandler(handler)
            hotKeyHandlerRef = nil
        }
    }

    private func removeHotKey() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let hotKeyHandlerRef {
            RemoveEventHandler(hotKeyHandlerRef)
            self.hotKeyHandlerRef = nil
        }
    }

    func handleHotKey() {
        coordinator?.toggleSession()
        updateSessionMenuItem()
    }
}
