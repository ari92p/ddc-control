import AppKit
import ApplicationServices
import DDCControlCore
import ServiceManagement

private func localized(_ key: String) -> String {
  Bundle.main.localizedString(forKey: key, value: nil, table: nil)
}

private func localized(_ key: String, _ arguments: CVarArg...) -> String {
  String(
    format: localized(key),
    locale: Locale.current,
    arguments: arguments
  )
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
  private let settings = SettingsStore()
  private lazy var ddcService = DDCService(settings: settings)
  private lazy var mediaKeyHandler = MediaKeyHandler(
    shouldHandle: { [weak self] in
      guard let self, self.ddcService.isConnected, let display = self.ddcService.activeDisplay
      else { return false }
      return AudioOutputRouting.isActiveOutput(display)
    },
    volumeUp: { [weak self] step in self?.ddcService.changeVolume(by: step) },
    volumeDown: { [weak self] step in self?.ddcService.changeVolume(by: -step) },
    toggleMute: { [weak self] in self?.ddcService.toggleMute() }
  )

  private var statusItem: NSStatusItem!
  private let headerItem = NSMenuItem(title: "DDC Control", action: nil, keyEquivalent: "")
  private let launchAtLoginMenuItem = NSMenuItem(
    title: localized("menu.launchAtLogin"),
    action: #selector(toggleLaunchAtLogin),
    keyEquivalent: ""
  )
  private let moveWindowsMenuItem = NSMenuItem(
    title: localized("menu.moveWindows"),
    action: #selector(moveWindowsToMacBook),
    keyEquivalent: ""
  )
  private let windowMover = WindowMover()
  private var currentDisplays: [DisplayInfo] = []
  private var permissionTimer: Timer?
  private var refreshTimer: Timer?
  private var observers: [NSObjectProtocol] = []
  private var accessibilityTrusted = false
  private var ddcConnected = false

  /// Menu items built for the active display; replaced whenever its controls change.
  private var controlItems: [NSMenuItem] = []
  private var sliderViews: [DisplayControl: SliderMenuView] = [:]
  private var choiceItems: [DisplayControl: [NSMenuItem]] = [:]
  private var lastValues: [DisplayControl: Int] = [:]
  private var menuIsOpen = false

  func applicationDidFinishLaunching(_ notification: Notification) {
    NSApp.setActivationPolicy(.accessory)
    enableLaunchAtLoginOnFirstLaunch()
    configureMainMenu()
    configureMenuBar()
    configureStateUpdates()
    configureDisplayObservers()
    startPermissionMonitoring()
    refreshDisplays()
  }

  func applicationWillTerminate(_ notification: Notification) {
    mediaKeyHandler.stop()
    permissionTimer?.invalidate()
    refreshTimer?.invalidate()
    observers.forEach(NotificationCenter.default.removeObserver)
  }

  private func configureMenuBar() {
    if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns")
        ?? Bundle.main.url(forResource: "AppIcon", withExtension: "png"),
      let icon = NSImage(contentsOf: iconURL)
    {
      NSApp.applicationIconImage = icon
    } else {
      NSApp.applicationIconImage = NSImage(
        systemSymbolName: "speaker.wave.2.circle.fill",
        accessibilityDescription: "DDC Control"
      )
    }
    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    configureStatusIcon(description: "DDC Control")

    let version =
      Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
      ?? "0.3.0"
    headerItem.title = "DDC Control \(version)"
    headerItem.isEnabled = false

    let menu = NSMenu()
    menu.delegate = self
    menu.addItem(headerItem)
    menu.addItem(.separator())

    launchAtLoginMenuItem.target = self
    updateLaunchAtLoginMenuItem()
    menu.addItem(launchAtLoginMenuItem)

    menu.addItem(.separator())
    moveWindowsMenuItem.target = self
    updateWindowMenuItems()
    menu.addItem(moveWindowsMenuItem)

    menu.addItem(.separator())
    let aboutItem = NSMenuItem(
      title: localized("menu.about"),
      action: #selector(showAbout),
      keyEquivalent: ""
    )
    aboutItem.target = self
    menu.addItem(aboutItem)

    menu.addItem(.separator())
    let quitItem = NSMenuItem(
      title: localized("menu.quit"),
      action: #selector(quit),
      keyEquivalent: "q"
    )
    quitItem.target = self
    menu.addItem(quitItem)
    statusItem.menu = menu
    rebuildControlItems()
  }

  private func configureMainMenu() {
    let mainMenu = NSMenu()

    let appMenuItem = NSMenuItem()
    let appMenu = NSMenu(title: "DDC Control")
    let quitItem = NSMenuItem(
      title: localized("menu.quit"),
      action: #selector(quit),
      keyEquivalent: "q"
    )
    quitItem.target = self
    appMenu.addItem(quitItem)
    appMenuItem.submenu = appMenu
    mainMenu.addItem(appMenuItem)

    let editMenuItem = NSMenuItem()
    let editMenu = NSMenu(title: localized("menu.edit"))
    editMenu.addItem(
      NSMenuItem(
        title: localized("menu.copy"),
        action: #selector(NSText.copy(_:)),
        keyEquivalent: "c"
      )
    )
    editMenu.addItem(
      NSMenuItem(
        title: localized("menu.selectAll"),
        action: #selector(NSResponder.selectAll(_:)),
        keyEquivalent: "a"
      )
    )
    editMenuItem.submenu = editMenu
    mainMenu.addItem(editMenuItem)

    NSApp.mainMenu = mainMenu
  }

  private func configureStateUpdates() {
    ddcService.onVolumeChange = { [weak self] volume in self?.applyValues([.volume: volume]) }
    ddcService.onCapabilitiesChange = { [weak self] _ in
      self?.rebuildControlItems()
      self?.refreshControlValues()
    }
    ddcService.onStateChange = { [weak self] state in
      guard let self else { return }
      switch state {
      case .checking:
        self.settings.recordRuntime(status: "checking")
        self.updateStatusTooltip(localized("status.checking"))
      case .connected:
        self.ddcConnected = true
        self.settings.recordRuntime(status: "connected")
        if self.accessibilityTrusted {
          self.updateStatusTooltip(localized("status.active"))
        } else {
          self.updateStatusTooltip(localized("status.accessibilityRequired"))
        }
      case .unavailable(let reason):
        self.ddcConnected = false
        self.settings.recordRuntime(status: "unavailable: \(reason.diagnosticCode)")
        self.updateStatusTooltip(self.localizedDescription(for: reason))
      }
      self.updateStatusIconState()
    }
  }

  private func configureDisplayObservers() {
    observers.append(
      NotificationCenter.default.addObserver(
        forName: NSApplication.didChangeScreenParametersNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in self?.refreshDisplays() }
    )
    observers.append(
      NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.didWakeNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in self?.refreshDisplays() }
    )
    refreshTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
      self?.refreshDisplays()
    }
  }

  private func refreshDisplays() {
    ddcService.discoverDisplays { [weak self] displays in
      guard let self else { return }
      self.currentDisplays = displays
      self.settings.recordRuntime(displays: displays)
      if displays.count == 1 {
        self.ddcService.probe()
        // Keep the slider values current, but never under a menu that is open.
        if !self.menuIsOpen { self.refreshControlValues() }
      }
    }
  }

  private func startPermissionMonitoring() {
    refreshPermissionState(prompt: true)
    permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
      self?.refreshPermissionState(prompt: false)
    }
  }

  private func refreshPermissionState(prompt: Bool) {
    let options =
      [
        kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt
      ] as CFDictionary
    let trusted = AXIsProcessTrustedWithOptions(options)
    accessibilityTrusted = trusted
    if trusted {
      _ = mediaKeyHandler.ensureRunning()
    } else {
      mediaKeyHandler.stop()
    }
    updateStatusIconState()
  }

  private func configureStatusIcon(description: String) {
    guard let button = statusItem?.button else { return }
    button.image = StatusIcon.make(accessibilityDescription: description)
    button.toolTip = description
    button.setAccessibilityLabel(description)
    updateStatusIconState()
  }

  /// Dims the icon while the volume keys are left to macOS.
  private func updateStatusIconState() {
    statusItem?.button?.appearsDisabled = !(ddcConnected && accessibilityTrusted)
  }

  private func updateStatusTooltip(_ description: String) {
    statusItem?.button?.toolTip = description
  }

  private func localizedDescription(for reason: DDCUnavailableReason) -> String {
    switch reason {
    case .noDisplay: localized("error.noDisplay")
    case .multipleDisplays: localized("error.multipleDisplays")
    case .noUniqueDisplay: localized("error.noUniqueDisplay")
    case .monitorUnreachable: localized("error.monitorUnreachable")
    case .volumeReadFailed: localized("error.volumeReadFailed")
    case .muteFailed: localized("error.muteFailed")
    case .communicationFailed: localized("error.communicationFailed")
    case .toolMissing: localized("error.toolMissing")
    case .timedOut: localized("error.timedOut")
    case .external(let message): message
    }
  }

  private func enableLaunchAtLoginOnFirstLaunch() {
    guard !settings.launchAtLoginConfigured else { return }
    settings.recordLaunchAtLoginConfigured()
    if SMAppService.mainApp.status == .notRegistered {
      try? SMAppService.mainApp.register()
    }
  }

  private func updateLaunchAtLoginMenuItem() {
    switch SMAppService.mainApp.status {
    case .enabled:
      launchAtLoginMenuItem.state = .on
      launchAtLoginMenuItem.title = localized("menu.launchAtLogin")
    case .requiresApproval:
      launchAtLoginMenuItem.state = .mixed
      launchAtLoginMenuItem.title = localized("menu.approveLaunchAtLogin")
    default:
      launchAtLoginMenuItem.state = .off
      launchAtLoginMenuItem.title = localized("menu.launchAtLogin")
    }
  }

  @objc private func toggleLaunchAtLogin() {
    do {
      switch SMAppService.mainApp.status {
      case .enabled: try SMAppService.mainApp.unregister()
      case .requiresApproval: SMAppService.openSystemSettingsLoginItems()
      default: try SMAppService.mainApp.register()
      }
    } catch {
      NSApp.activate(ignoringOtherApps: true)
      let alert = NSAlert()
      alert.messageText = "DDC Control"
      alert.informativeText = localized(
        "alert.launchAtLoginFailed",
        error.localizedDescription
      )
      alert.runModal()
    }
    updateLaunchAtLoginMenuItem()
  }

  // MARK: - Windows

  private func updateWindowMenuItems() {
    moveWindowsMenuItem.isEnabled = windowMover.canMoveWindows
  }

  @objc private func moveWindowsToMacBook() {
    guard accessibilityTrusted else {
      showAlert(localized("status.accessibilityRequired"))
      return
    }
    let count = windowMover.moveWindowsToBuiltInDisplay()
    NSLog("DDC Control: moved %d window(s) to the built-in display", count)
    updateWindowMenuItems()
  }

  private func showAlert(_ message: String) {
    NSApp.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.messageText = "DDC Control"
    alert.informativeText = message
    alert.runModal()
  }

  private func diagnosticsReport() -> String {
    let version =
      Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
      ?? "unknown"
    let displays = currentDisplays.map(\.menuTitle).joined(separator: ", ")
    let none = localized("diagnostics.none")
    let selected = ddcService.activeDisplay?.menuTitle ?? none
    let report = """
      DDC Control \(version)
      \(localized("diagnostics.runtime")) \(settings.runtimeStatus ?? localized("diagnostics.unknown"))
      \(localized("diagnostics.displays")) \(currentDisplays.count) (\(displays.isEmpty ? none : displays))
      \(localized("diagnostics.selected")) \(selected)
      \(localized("diagnostics.accessibilityTrusted")) \(AXIsProcessTrusted())
      \(localized("diagnostics.eventTapRunning")) \(mediaKeyHandler.isRunning)
      m1ddc: \(settings.m1ddcPath)
      \(localized("diagnostics.launchAtLogin")) \(launchAtLoginDiagnostic())
      """
    return report
  }

  private func launchAtLoginDiagnostic() -> String {
    switch SMAppService.mainApp.status {
    case .enabled: "enabled"
    case .requiresApproval: "requires approval"
    case .notRegistered: "not registered"
    case .notFound: "not found"
    @unknown default: "unknown"
    }
  }

  @objc private func showAbout() {
    NSApp.activate(ignoringOtherApps: true)
    let diagnostics = NSAttributedString(
      string: diagnosticsReport(),
      attributes: [
        .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .regular),
        .foregroundColor: NSColor.labelColor,
      ]
    )
    NSApp.orderFrontStandardAboutPanel(options: [
      .applicationIcon: NSApp.applicationIconImage as Any,
      .credits: diagnostics,
    ])
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
      self?.makeDiagnosticsSelectableInAboutPanel()
    }
  }

  private func makeDiagnosticsSelectableInAboutPanel() {
    guard
      let window = NSApp.keyWindow
        ?? NSApp.windows.reversed().first(where: {
          $0.isVisible && $0.title.contains("DDC Control")
        }),
      let contentView = window.contentView
    else { return }

    for textView in contentView.descendants(ofType: NSTextView.self)
    where textView.string.contains(localized("diagnostics.runtime")) {
      textView.isEditable = false
      textView.isSelectable = true
      window.makeFirstResponder(textView)
      return
    }

    for textField in contentView.descendants(ofType: NSTextField.self)
    where textField.stringValue.contains(localized("diagnostics.runtime")) {
      textField.isEditable = false
      textField.isSelectable = true
      window.makeFirstResponder(textField)
      return
    }
  }

  @objc private func quit() { NSApp.terminate(nil) }

  func menuWillOpen(_ menu: NSMenu) {
    updateLaunchAtLoginMenuItem()
    updateWindowMenuItems()
    menuIsOpen = true
    // Show the cached values now and refresh them in the background.
    refreshControlValues()
  }

  func menuDidClose(_ menu: NSMenu) {
    menuIsOpen = false
  }

  private func refreshControlValues() {
    ddcService.refreshValues { [weak self] values in self?.applyValues(values) }
  }

  // MARK: - Display controls

  private func rebuildControlItems() {
    guard let menu = statusItem?.menu else { return }
    controlItems.forEach(menu.removeItem)
    controlItems.removeAll()
    sliderViews.removeAll()
    choiceItems.removeAll()

    let capabilities = ddcService.capabilities
    var items: [NSMenuItem] = []

    func sliderItem(_ control: DisplayControl, title: String) -> NSMenuItem {
      let view = SliderMenuView(
        title: title,
        maximum: capabilities.maximums[control] ?? 100
      ) { [weak self] value in
        self?.lastValues[control] = value
        self?.ddcService.setValue(value, for: control)
      }
      sliderViews[control] = view
      let item = NSMenuItem()
      item.view = view
      return item
    }

    func submenuItem(_ title: String, _ children: [NSMenuItem]) -> NSMenuItem {
      let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
      let submenu = NSMenu(title: title)
      children.forEach(submenu.addItem)
      item.submenu = submenu
      return item
    }

    func choices(
      _ control: DisplayControl, _ options: [(titleKey: String, value: Int)],
      confirmKey: String? = nil
    ) -> [NSMenuItem] {
      let built = options.map { option -> NSMenuItem in
        let item = NSMenuItem(
          title: localized(option.titleKey),
          action: #selector(selectChoice(_:)),
          keyEquivalent: ""
        )
        item.target = self
        item.representedObject = ControlSelection(
          control: control, value: option.value, confirmKey: confirmKey)
        item.state = lastValues[control] == option.value ? .on : .off
        return item
      }
      choiceItems[control, default: []].append(contentsOf: built)
      return built
    }

    if capabilities.supports(.volume) {
      items.append(sliderItem(.volume, title: localized("menu.volume")))
    }
    if capabilities.supports(.brightness) {
      items.append(sliderItem(.brightness, title: localized("menu.brightness")))
    }
    if capabilities.supports(.contrast) {
      items.append(sliderItem(.contrast, title: localized("menu.contrast")))
    }
    let colors: [(DisplayControl, String)] = [
      (.red, "color.red"), (.green, "color.green"), (.blue, "color.blue"),
    ]
    let colorItems = colors.filter { capabilities.supports($0.0) }
      .map { sliderItem($0.0, title: localized($0.1)) }
    if !colorItems.isEmpty {
      items.append(submenuItem(localized("menu.color"), colorItems))
    }
    if capabilities.supports(.input) {
      items.append(
        submenuItem(
          localized("menu.input"),
          choices(.input, InputSource.standard.map { ($0.titleKey, $0.value) })))
    }

    if ddcService.canReturnInput {
      let item = NSMenuItem(
        title: localized("menu.returnInput"),
        action: #selector(returnInputToThisMac),
        keyEquivalent: ""
      )
      item.target = self
      items.append(item)
    }

    if !capabilities.supported.isEmpty {
      var advanced: [NSMenuItem] = []
      if capabilities.isLG {
        advanced.append(
          submenuItem(
            localized("menu.lgInput"),
            choices(.inputAlt, InputSource.lg.map { ($0.titleKey, $0.value) })))
      }
      if capabilities.isDell {
        advanced.append(
          submenuItem(
            localized("menu.pbp"),
            choices(.pbp, ControlChoices.pbpLayouts.map { ($0.titleKey, $0.value) })))
        advanced.append(
          submenuItem(
            localized("menu.pbpInput"),
            choices(.pbpInput, InputSource.dellPBP.map { ($0.titleKey, $0.value) })))
        advanced.append(
          submenuItem(
            localized("menu.kvm"),
            choices(.kvm, ControlChoices.dellKVM.map { ($0.titleKey, $0.value) })))
      }
      if capabilities.isASUS {
        advanced.append(
          submenuItem(
            localized("menu.asusKVM"),
            choices(.asusKVM, ControlChoices.asusKVM.map { ($0.titleKey, $0.value) })))
      }
      advanced.append(
        submenuItem(
          localized("menu.power"),
          choices(
            .standby, ControlChoices.standby.map { ($0.titleKey, $0.value) },
            confirmKey: "alert.powerConfirm")))
      items.append(submenuItem(localized("menu.advanced"), advanced))
    }

    if !items.isEmpty { items.append(.separator()) }
    // The controls sit below the header and its separator.
    for (offset, item) in items.enumerated() {
      menu.insertItem(item, at: 2 + offset)
    }
    controlItems = items
    applyValues(lastValues)
  }

  private func applyValues(_ values: [DisplayControl: Int]) {
    lastValues.merge(values) { _, new in new }
    for (control, view) in sliderViews {
      if let value = lastValues[control] { view.setValue(value) }
    }
    for (control, items) in choiceItems {
      guard let current = lastValues[control] else { continue }
      for item in items {
        item.state = (item.representedObject as? ControlSelection)?.value == current ? .on : .off
      }
    }
  }

  @objc private func selectChoice(_ sender: NSMenuItem) {
    guard let selection = sender.representedObject as? ControlSelection else { return }
    if let confirmKey = selection.confirmKey {
      NSApp.activate(ignoringOtherApps: true)
      let alert = NSAlert()
      alert.messageText = "DDC Control"
      alert.informativeText = localized(confirmKey)
      alert.addButton(withTitle: localized("alert.continue"))
      alert.addButton(withTitle: localized("alert.cancel"))
      guard alert.runModal() == .alertFirstButtonReturn else { return }
    }
    ddcService.setValue(selection.value, for: selection.control)
    applyValues([selection.control: selection.value])
  }

  @objc private func returnInputToThisMac() {
    ddcService.returnInputToThisMac { [weak self] success in
      guard let self else { return }
      if success {
        self.refreshDisplays()
      } else {
        self.showAlert(localized("alert.returnInputFailed"))
      }
    }
  }

}

private final class ControlSelection {
  let control: DisplayControl
  let value: Int
  let confirmKey: String?

  init(control: DisplayControl, value: Int, confirmKey: String?) {
    self.control = control
    self.value = value
    self.confirmKey = confirmKey
  }
}

private extension NSView {
  func descendants<T: NSView>(ofType type: T.Type) -> [T] {
    subviews.flatMap { subview -> [T] in
      var matches = subview.descendants(ofType: type)
      if let match = subview as? T {
        matches.insert(match, at: 0)
      }
      return matches
    }
  }
}
