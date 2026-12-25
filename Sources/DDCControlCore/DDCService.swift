import Foundation

public enum DDCConnectionState: Equatable {
  case checking
  case connected
  case unavailable(reason: DDCUnavailableReason)
}

public enum DDCUnavailableReason: Equatable {
  case noDisplay
  case multipleDisplays
  case noUniqueDisplay
  case monitorUnreachable
  case volumeReadFailed
  case muteFailed
  case communicationFailed
  case toolMissing
  case timedOut
  case external(String)

  public var diagnosticCode: String {
    switch self {
    case .noDisplay: "no_display"
    case .multipleDisplays: "multiple_displays"
    case .noUniqueDisplay: "no_unique_display"
    case .monitorUnreachable: "monitor_unreachable"
    case .volumeReadFailed: "volume_read_failed"
    case .muteFailed: "mute_failed"
    case .communicationFailed: "communication_failed"
    case .toolMissing: "tool_missing"
    case .timedOut: "timed_out"
    case .external: "external_error"
    }
  }
}

public final class DDCService {
  public typealias StateHandler = (DDCConnectionState) -> Void
  public typealias DisplaysHandler = ([DisplayInfo]) -> Void

  private let settings: SettingsStore
  private let runner: CommandRunning
  private let queue = DispatchQueue(label: "io.github.ari92p.DisplayVolumeKeys.ddc", qos: .userInitiated)
  private let stateLock = NSLock()
  private let changeLock = NSLock()
  private let safeMaximumVolume = 60
  private let fineControlMaximumVolume = 10
  private let maximumVolumeChangePerCommand = 4
  private let maximumTrustedReadbackDrift = 8

  private var _isConnected = false
  private var _activeDisplay: DisplayInfo?
  private var activeDisplayMaximumVolume = 100
  private var pendingVolumeChanges: [(delta: Int, pressedAt: TimeInterval)] = []
  /// Key presses that waited longer than this are dropped, so the volume does
  /// not keep changing after the key is let go.
  private let pressLifetime: TimeInterval = 0.4
  private var isDrainScheduled = false
  private var lastAudibleVolume = 1
  private var trustedVolume = 1

  private var _capabilities = ControlCapabilities.none
  private var capabilitiesSelector: String?
  private var activeSerial: String?
  private var returnTarget: (serial: String, input: Int)?
  private var pendingControlValues: [DisplayControl: Int] = [:]
  private var isControlDrainScheduled = false
  private var isValueReadInFlight = false

  public var onStateChange: StateHandler?
  /// Called on the main queue when the keys, mute or a readback change the
  /// volume. Writes from the menu slider are not echoed back to it.
  public var onVolumeChange: ((Int) -> Void)?
  public var onCapabilitiesChange: ((ControlCapabilities) -> Void)?

  /// What the active display answered when it was probed.
  public var capabilities: ControlCapabilities {
    stateLock.withLock { _capabilities }
  }

  /// True after the input was switched away and the display is no longer
  /// listed, so the app can ask the display to come back to this Mac.
  public var canReturnInput: Bool {
    stateLock.withLock { returnTarget != nil && _activeDisplay == nil }
  }

  public var isConnected: Bool {
    stateLock.withLock { _isConnected }
  }

  public var activeDisplay: DisplayInfo? {
    stateLock.withLock { _activeDisplay }
  }

  public init(settings: SettingsStore, runner: CommandRunning = CommandRunner()) {
    self.settings = settings
    self.runner = runner
    if let lastKnownVolume = settings.lastKnownVolume {
      self.trustedVolume = min(max(lastKnownVolume, 0), safeMaximumVolume)
      if trustedVolume > 0 {
        self.lastAudibleVolume = trustedVolume
      }
    }
  }

  public func discoverDisplays(completion: @escaping DisplaysHandler) {
    queue.async { [weak self] in
      guard let self else { return }

      guard self.ensureToolExists() else {
        self.invalidateActiveDisplay()
        self.completeOnMain([], completion: completion)
        return
      }

      let result = self.run(arguments: ["display", "list"])
      let candidates =
        result.succeeded
        ? M1DDCOutputParser.displays(from: result.standardOutput)
        : []
      let displayMatches = candidates.compactMap { display -> (display: DisplayInfo, maximum: Int)? in
        guard display.name != "(null)" else { return nil }
        let maximum = self.run(arguments: ["display", display.selector, "max", "volume"])
        guard maximum.succeeded,
          let volume = M1DDCOutputParser.integer(from: maximum.standardOutput),
          volume > 0
        else { return nil }
        return (display, volume)
      }
      let displays = displayMatches.map(\.display)

      if displays.count == 1 {
        if self.activeDisplay?.selector != displays[0].selector {
          self.invalidateActiveDisplay()
        }
        self.setActiveDisplay(displays[0], maximumVolume: displayMatches[0].maximum)
      } else {
        self.invalidateActiveDisplay()
        self.setActiveDisplay(nil)
      }

      if displays.isEmpty {
        self.publish(.unavailable(reason: .noDisplay))
      } else if displays.count > 1 {
        self.publish(.unavailable(reason: .multipleDisplays))
      }

      self.completeOnMain(displays, completion: completion)
      self.probeCapabilitiesIfNeeded()
    }
  }

  public func probe() {
    if !isConnected { publish(.checking) }
    queue.async { [weak self] in
      guard let self else { return }
      guard self.ensureToolExists(), let display = self.activeDisplay else {
        if self.activeDisplay == nil {
          self.publish(.unavailable(reason: .noUniqueDisplay))
        }
        return
      }

      let result = self.run(arguments: ["display", display.selector, "get", "volume"])
      guard result.succeeded else {
        self.publishFailure(result, fallback: .monitorUnreachable)
        return
      }
      guard self.activeDisplay?.selector == display.selector else { return }

      guard let volume = M1DDCOutputParser.integer(from: result.standardOutput),
        (0...self.activeDisplayMaximumVolume).contains(volume)
      else {
        self.publish(.unavailable(reason: .volumeReadFailed))
        return
      }
      self.acceptReadbackIfPlausible(volume)
      self.publish(.connected)
    }
  }

  public func changeVolume(by delta: Int) {
    guard isConnected, delta != 0 else { return }

    let shouldSchedule = changeLock.withLock {
      pendingVolumeChanges.append((delta, ProcessInfo.processInfo.systemUptime))
      if isDrainScheduled { return false }
      isDrainScheduled = true
      return true
    }

    if shouldSchedule {
      queue.async { [weak self] in self?.drainVolumeChanges() }
    }
  }

  public func toggleMute() {
    queue.async { [weak self] in
      guard let self, self.isConnected, let display = self.activeDisplay else { return }

      let current = self.run(arguments: ["display", display.selector, "get", "volume"])
      guard current.succeeded,
        let volume = M1DDCOutputParser.integer(from: current.standardOutput)
      else {
        self.publishFailure(current, fallback: .volumeReadFailed)
        return
      }

      let trustedCurrent = self.trustedBaseVolume(fromReadback: volume)
      let newVolume: Int
      if trustedCurrent == 0 {
        newVolume = self.safeVolume(max(1, self.lastAudibleVolume))
      } else {
        self.rememberVolume(trustedCurrent)
        newVolume = 0
      }

      let result = self.run(arguments: [
        "display", display.selector, "set", "volume", String(newVolume),
      ])
      guard self.activeDisplay?.selector == display.selector, self.isConnected else { return }
      if result.succeeded {
        self.rememberVolume(newVolume)
        self.publish(.connected)
      } else {
        self.publishFailure(result, fallback: .muteFailed)
      }
    }
  }

  private func drainVolumeChanges() {
    while true {
      guard
        let delta: Int = changeLock.withLock({
          // The newest press is always kept, so one press never gets lost
          // because the display was busy with something else.
          let oldest = ProcessInfo.processInfo.systemUptime - pressLifetime
          while pendingVolumeChanges.count > 1, pendingVolumeChanges[0].pressedAt < oldest {
            pendingVolumeChanges.removeFirst()
          }
          guard !pendingVolumeChanges.isEmpty else {
            isDrainScheduled = false
            return nil
          }
          return pendingVolumeChanges.removeFirst().delta
        })
      else { return }

      guard let display = activeDisplay, isConnected else {
        clearPendingChanges()
        return
      }

      let current = run(arguments: ["display", display.selector, "get", "volume"])
      guard current.succeeded,
        let currentVolume = M1DDCOutputParser.integer(from: current.standardOutput)
      else {
        clearPendingChanges()
        publishFailure(current, fallback: .volumeReadFailed)
        return
      }

      let boundedDelta = max(
        -maximumVolumeChangePerCommand,
        min(maximumVolumeChangePerCommand, delta)
      )
      let baseVolume = trustedBaseVolume(fromReadback: currentVolume)
      let adjustedDelta = volumeDelta(boundedDelta, from: baseVolume)
      let newVolume = safeVolume(baseVolume + adjustedDelta)
      let result = run(arguments: [
        "display", display.selector, "set", "volume", String(newVolume),
      ])
      guard result.succeeded else {
        clearPendingChanges()
        publishFailure(result, fallback: .communicationFailed)
        return
      }
      guard activeDisplay?.selector == display.selector, isConnected else {
        clearPendingChanges()
        return
      }

      rememberVolume(newVolume)
    }
  }

  // MARK: - Display controls

  /// Reads the supported controls of the active display. Calls that arrive
  /// while a read is running are dropped; the caller still has its cached values.
  public func refreshValues(completion: @escaping ([DisplayControl: Int]) -> Void) {
    let shouldRun = changeLock.withLock {
      if isValueReadInFlight { return false }
      isValueReadInFlight = true
      return true
    }
    guard shouldRun else { return }

    queue.async { [weak self] in
      guard let self else { return }
      defer { self.changeLock.withLock { self.isValueReadInFlight = false } }
      guard let display = self.activeDisplay else { return }

      var values: [DisplayControl: Int] = [:]
      for control in DisplayControl.probed where self.capabilities.supports(control) {
        // Volume keys go first; the next refresh reads the rest.
        if self.changeLock.withLock({ !self.pendingVolumeChanges.isEmpty }) { break }
        let result = self.run(arguments: ["display", display.selector, "get", control.rawValue])
        guard result.succeeded, let value = M1DDCOutputParser.integer(from: result.standardOutput)
        else { continue }
        // Some displays report the input in the high byte as well.
        values[control] = control == .input ? value & 0xFF : value
      }
      guard self.activeDisplay?.selector == display.selector else { return }
      DispatchQueue.main.async { completion(values) }
    }
  }

  /// Writes a control. Only the newest value per control is sent, so
  /// dragging a slider does not queue dozens of DDC commands.
  public func setValue(_ value: Int, for control: DisplayControl) {
    guard activeDisplay != nil else { return }
    let shouldSchedule = changeLock.withLock {
      pendingControlValues[control] = value
      if isControlDrainScheduled { return false }
      isControlDrainScheduled = true
      return true
    }
    if shouldSchedule {
      queue.async { [weak self] in self?.drainControlValues() }
    }
  }

  /// Asks a display that was switched to another input to return to the
  /// input it was on before. Needs the display serial, which is kept in memory only.
  public func returnInputToThisMac(completion: @escaping (Bool) -> Void) {
    queue.async { [weak self] in
      guard let self else { return }
      guard self.ensureToolExists(), let target = self.stateLock.withLock({ self.returnTarget })
      else {
        DispatchQueue.main.async { completion(false) }
        return
      }
      let result = self.run(arguments: [
        "display", "serial=\(target.serial)", "set", "input", String(target.input),
      ])
      if result.succeeded {
        self.stateLock.withLock { self.returnTarget = nil }
      }
      DispatchQueue.main.async { completion(result.succeeded) }
    }
  }

  private func drainControlValues() {
    while true {
      guard
        let next: (control: DisplayControl, value: Int) = changeLock.withLock({
          guard let control = pendingControlValues.keys.first,
            let value = pendingControlValues.removeValue(forKey: control)
          else {
            isControlDrainScheduled = false
            return nil
          }
          return (control, value)
        })
      else { return }

      guard let display = activeDisplay else {
        changeLock.withLock {
          pendingControlValues.removeAll()
          isControlDrainScheduled = false
        }
        return
      }

      var value = next.value
      if next.control.isSlider {
        let maximum = capabilities.maximums[next.control] ?? 100
        value = min(max(value, 0), maximum)
      }
      if next.control == .volume {
        value = safeVolume(value)
        rememberVolume(value, notify: false)
      }
      if next.control == .input { rememberReturnInput(before: value, display: display) }

      _ = run(arguments: [
        "display", display.selector, "set", next.control.rawValue, String(value),
      ])
    }
  }

  /// Before the input is switched away, remember which input to return to.
  private func rememberReturnInput(before newInput: Int, display: DisplayInfo) {
    guard let serial = stateLock.withLock({ activeSerial }) else { return }
    let current = run(arguments: ["display", display.selector, "get", "input"])
    guard current.succeeded, let raw = M1DDCOutputParser.integer(from: current.standardOutput)
    else { return }
    let input = raw & 0xFF
    guard input != newInput else { return }
    stateLock.withLock { returnTarget = (serial, input) }
  }

  private func probeCapabilitiesIfNeeded() {
    guard let display = activeDisplay, stateLock.withLock({ capabilitiesSelector }) != display.selector
    else { return }

    let list = run(arguments: ["display", "list", "detailed"])
    let details =
      list.succeeded
      ? M1DDCOutputParser.details(from: list.standardOutput).first { $0.uuid == display.uuid }
      : nil

    var supported = Set<DisplayControl>()
    var maximums: [DisplayControl: Int] = [:]
    for control in DisplayControl.probed {
      if control == .input {
        let result = run(arguments: ["display", display.selector, "get", "input"])
        if result.succeeded, M1DDCOutputParser.integer(from: result.standardOutput) != nil {
          supported.insert(.input)
        }
        continue
      }
      let result = run(arguments: ["display", display.selector, "max", control.rawValue])
      if result.succeeded, let maximum = M1DDCOutputParser.integer(from: result.standardOutput),
        maximum > 0
      {
        supported.insert(control)
        // The slider keeps the same safety limit as the volume keys.
        maximums[control] = control == .volume ? min(maximum, safeMaximumVolume) : maximum
      }
    }

    let capabilities = ControlCapabilities(
      supported: supported,
      maximums: maximums,
      manufacturer: details?.manufacturer
    )
    let stored: Bool = stateLock.withLock {
      guard _activeDisplay?.selector == display.selector else { return false }
      _capabilities = capabilities
      activeSerial = details?.serial
      // Probing found nothing (monitor asleep?): try again on the next refresh.
      capabilitiesSelector = supported.isEmpty ? nil : display.selector
      if let target = returnTarget, target.serial == details?.serial { returnTarget = nil }
      return true
    }
    if stored { publishCapabilities(capabilities) }
  }

  private func publishCapabilities(_ capabilities: ControlCapabilities) {
    DispatchQueue.main.async { [weak self] in self?.onCapabilitiesChange?(capabilities) }
  }

  private func completeOnMain(_ displays: [DisplayInfo], completion: @escaping DisplaysHandler) {
    DispatchQueue.main.async { completion(displays) }
  }

  private func invalidateActiveDisplay() {
    let capabilitiesChanged: Bool = stateLock.withLock {
      _activeDisplay = nil
      _isConnected = false
      let changed = _capabilities != .none
      _capabilities = .none
      capabilitiesSelector = nil
      activeSerial = nil
      return changed
    }
    clearPendingChanges()
    changeLock.withLock { pendingControlValues.removeAll() }
    if capabilitiesChanged { publishCapabilities(.none) }
  }

  private func setActiveDisplay(_ display: DisplayInfo?, maximumVolume: Int = 100) {
    stateLock.withLock {
      _activeDisplay = display
      activeDisplayMaximumVolume = max(1, maximumVolume)
    }
  }

  private func clearPendingChanges() {
    changeLock.withLock {
      pendingVolumeChanges.removeAll()
      isDrainScheduled = false
    }
  }

  private func ensureToolExists() -> Bool {
    guard FileManager.default.isExecutableFile(atPath: settings.m1ddcPath) else {
      publish(.unavailable(reason: .toolMissing))
      return false
    }
    return true
  }

  private func run(arguments: [String]) -> CommandResult {
    var full = arguments
    if let wait = settings.readWait {
      full.insert(contentsOf: ["--read-wait", String(wait)], at: 0)
    }
    return runner.run(executablePath: settings.m1ddcPath, arguments: full, timeout: 2)
  }

  private func safeVolume(_ volume: Int) -> Int {
    min(max(volume, 0), min(activeDisplayMaximumVolume, safeMaximumVolume))
  }

  private func volumeDelta(_ delta: Int, from baseVolume: Int) -> Int {
    guard delta != 0 else { return 0 }

    // The lower part of the monitor's range is intentionally fine-grained:
    // rapid key presses must not turn a single step into a jump of 2 or 4.
    if baseVolume <= fineControlMaximumVolume {
      return delta > 0 ? 1 : -1
    }

    // Do not jump over the fine-grained range when accelerating downward.
    // The next press will then continue from exactly 10 in single steps.
    if delta < 0, baseVolume + delta < fineControlMaximumVolume {
      return fineControlMaximumVolume - baseVolume
    }

    return delta
  }

  private func trustedBaseVolume(fromReadback readback: Int) -> Int {
    let safeReadback = safeVolume(readback)
    if safeReadback <= trustedVolume
      || abs(safeReadback - trustedVolume) <= maximumTrustedReadbackDrift
    {
      return safeReadback
    }
    return trustedVolume
  }

  private func acceptReadbackIfPlausible(_ readback: Int) {
    let volume = trustedBaseVolume(fromReadback: readback)
    rememberVolume(volume)
  }

  private func rememberVolume(_ volume: Int, notify: Bool = true) {
    let safe = safeVolume(volume)
    trustedVolume = safe
    settings.recordLastKnownVolume(safe)
    if notify {
      DispatchQueue.main.async { [weak self] in self?.onVolumeChange?(safe) }
    }
    if safe > 0 {
      lastAudibleVolume = safe
    }
  }

  private func publishFailure(_ result: CommandResult, fallback: DDCUnavailableReason) {
    if result.timedOut {
      publish(.unavailable(reason: .timedOut))
      return
    }
    let error = result.standardError.trimmingCharacters(in: .whitespacesAndNewlines)
    let output = result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
    let message = error.isEmpty ? output : error
    publish(.unavailable(reason: message.isEmpty ? fallback : .external(message)))
  }

  private func publish(_ state: DDCConnectionState) {
    stateLock.withLock {
      if case .connected = state {
        _isConnected = _activeDisplay != nil
      } else {
        _isConnected = false
      }
    }
    DispatchQueue.main.async { [weak self] in self?.onStateChange?(state) }
  }
}

extension NSLock {
  fileprivate func withLock<T>(_ body: () throws -> T) rethrows -> T {
    lock()
    defer { unlock() }
    return try body()
  }
}
