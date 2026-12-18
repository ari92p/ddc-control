import Foundation
import XCTest

import DDCControlCore

private let sampleDetails = """
  [1] DELL S2725QC (4765F851-3DC7-447F-9B1E-CCA8540A8C14)
   - Product name:  DELL S2725QC
   - Manufacturer:  DEL
   - AN Serial:     BSZN464
   - System UUID:   4765F851-3DC7-447F-9B1E-CCA8540A8C14
  [2] Other (ABCDEF00-1111-2222-3333-444455556666)
   - Manufacturer:  GSM
   - AN Serial:     (null)
  """

final class DisplayDetailsParserTests: XCTestCase {
  func testParsesManufacturerAndSerialPerDisplay() {
    let details = M1DDCOutputParser.details(from: sampleDetails)

    XCTAssertEqual(details.count, 2)
    XCTAssertEqual(details[0].uuid, "4765F851-3DC7-447F-9B1E-CCA8540A8C14")
    XCTAssertEqual(details[0].manufacturer, "DEL")
    XCTAssertEqual(details[0].serial, "BSZN464")
    XCTAssertEqual(details[1].manufacturer, "GSM")
    XCTAssertNil(details[1].serial)
  }

  func testIgnoresOutputWithoutDisplays() {
    XCTAssertTrue(M1DDCOutputParser.details(from: "No external display found").isEmpty)
  }
}

final class DisplayControlServiceTests: XCTestCase {
  private let uuid = "4765F851-3DC7-447F-9B1E-CCA8540A8C14"
  private var suite = ""
  private var defaults: UserDefaults!

  override func setUp() {
    super.setUp()
    suite = "DisplayControlTests.\(UUID().uuidString)"
    defaults = UserDefaults(suiteName: suite)!
    defaults.set("/usr/bin/true", forKey: "M1DDCPath")
  }

  override func tearDown() {
    defaults.removePersistentDomain(forName: suite)
    super.tearDown()
  }

  private func makeService(input: String = "6939") -> (DDCService, ControlRunner) {
    let runner = ControlRunner { args in
      func ok(_ text: String) -> CommandResult {
        CommandResult(status: 0, standardOutput: text, standardError: "", timedOut: false)
      }
      let failure = CommandResult(status: 1, standardOutput: "", standardError: "no reply", timedOut: false)
      switch Array(args.dropFirst(2)) {
      case ["max", "volume"]: return ok("100\n")
      case ["max", "luminance"], ["max", "contrast"]: return ok("100\n")
      case ["max", "red"]: return ok("0\n")
      case ["get", "input"]: return ok("\(input)\n")
      case ["get", "luminance"]: return ok("80\n")
      default: break
      }
      if args == ["display", "list"] { return ok("[1] DELL S2725QC (\(self.uuid))\n") }
      if args == ["display", "list", "detailed"] { return ok(sampleDetails + "\n") }
      if args.first == "display", args.dropFirst(2).first == "max" { return failure }
      return ok("Writing 1\n")
    }
    return (DDCService(settings: SettingsStore(defaults: defaults), runner: runner), runner)
  }

  private func discoverAndProbe(_ service: DDCService) {
    let published = expectation(description: "capabilities published")
    service.onCapabilitiesChange = { capabilities in
      if !capabilities.supported.isEmpty { published.fulfill() }
    }
    service.discoverDisplays { _ in }
    wait(for: [published], timeout: 2)
  }

  func testProbeKeepsOnlyControlsThatAnswerWithARange() {
    let (service, _) = makeService()
    discoverAndProbe(service)

    let capabilities = service.capabilities
    XCTAssertEqual(capabilities.supported, [.volume, .brightness, .contrast, .input])
    XCTAssertEqual(capabilities.maximums[.brightness], 100)
    XCTAssertFalse(capabilities.supports(.red), "a maximum of 0 means unsupported")
    XCTAssertTrue(capabilities.isDell)
    XCTAssertFalse(capabilities.isLG)
  }

  func testRefreshMasksTheInputToItsLowByte() {
    let (service, _) = makeService(input: "6939")
    discoverAndProbe(service)

    let values = expectation(description: "values")
    service.refreshValues { read in
      XCTAssertEqual(read[.input], 27)
      XCTAssertEqual(read[.brightness], 80)
      values.fulfill()
    }
    wait(for: [values], timeout: 2)
  }

  func testSliderValueIsClampedAndWritten() {
    let (service, runner) = makeService()
    discoverAndProbe(service)

    service.setValue(250, for: .brightness)

    XCTAssertTrue(runner.waitFor(["display", uuid, "set", "luminance", "100"]))
  }

  func testVolumeSliderKeepsTheSafetyLimit() {
    let (service, runner) = makeService()
    discoverAndProbe(service)

    XCTAssertEqual(service.capabilities.maximums[.volume], 60)
    service.setValue(90, for: .volume)

    XCTAssertTrue(runner.waitFor(["display", uuid, "set", "volume", "60"]))
  }

  func testSwitchingInputRemembersTheOldInputForTheWayBack() {
    let (service, runner) = makeService(input: "6939")
    discoverAndProbe(service)

    service.setValue(17, for: .input)
    XCTAssertTrue(runner.waitFor(["display", uuid, "set", "input", "17"]))
    XCTAssertFalse(service.canReturnInput, "the display is still listed")

    // The display disappears from `display list` once it shows another input.
    runner.hideDisplay = true
    let gone = expectation(description: "display gone")
    service.discoverDisplays { _ in gone.fulfill() }
    wait(for: [gone], timeout: 2)
    XCTAssertTrue(service.canReturnInput)

    let returned = expectation(description: "returned")
    service.returnInputToThisMac { success in
      XCTAssertTrue(success)
      returned.fulfill()
    }
    wait(for: [returned], timeout: 2)
    XCTAssertTrue(runner.saw(["display", "serial=BSZN464", "set", "input", "27"]))
    XCTAssertFalse(service.canReturnInput)
  }

  func testReadWaitIsPassedToM1DDCOnlyWhenSet() {
    defaults.set(80, forKey: "M1DDCReadWait")
    let (service, runner) = makeService()
    service.discoverDisplays { _ in }

    XCTAssertTrue(runner.waitFor(["--read-wait", "80", "display", "list"]))
    XCTAssertEqual(SettingsStore(defaults: defaults).readWait, 80)
    defaults.set(5000, forKey: "M1DDCReadWait")
    XCTAssertNil(SettingsStore(defaults: defaults).readWait, "out-of-range values are ignored")
  }
}

private final class ControlRunner: CommandRunning {
  private let handler: ([String]) -> CommandResult
  private let lock = NSLock()
  private var calls: [[String]] = []
  var hideDisplay: Bool {
    get { lock.withLock { _hideDisplay } }
    set { lock.withLock { _hideDisplay = newValue } }
  }
  private var _hideDisplay = false

  init(handler: @escaping ([String]) -> CommandResult) { self.handler = handler }

  func run(executablePath: String, arguments: [String], timeout: TimeInterval) -> CommandResult {
    lock.withLock { calls.append(arguments) }
    if hideDisplay, arguments == ["display", "list"] {
      return CommandResult(status: 0, standardOutput: "", standardError: "", timedOut: false)
    }
    return handler(arguments)
  }

  func saw(_ arguments: [String]) -> Bool { lock.withLock { calls.contains(arguments) } }

  func waitFor(_ arguments: [String], timeout: TimeInterval = 2) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if saw(arguments) { return true }
      Thread.sleep(forTimeInterval: 0.01)
    }
    return saw(arguments)
  }
}

extension NSLock {
  fileprivate func withLock<T>(_ body: () throws -> T) rethrows -> T {
    lock()
    defer { unlock() }
    return try body()
  }
}
