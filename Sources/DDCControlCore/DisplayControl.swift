import Foundation

/// A DDC/CI control that `m1ddc` can read or write.
public enum DisplayControl: String, CaseIterable, Sendable {
  case volume
  case brightness = "luminance"
  case contrast
  case red
  case green
  case blue
  case input
  case inputAlt = "input-alt"
  case standby
  case pbp
  case pbpInput = "pbp-input"
  case kvm
  case asusKVM = "asus-kvm"

  /// Controls that are probed once per display and shown when the display answers.
  public static let probed: [DisplayControl] = [
    .volume, .brightness, .contrast, .red, .green, .blue, .input,
  ]

  /// Controls with a continuous range that get a slider.
  public var isSlider: Bool {
    switch self {
    case .volume, .brightness, .contrast, .red, .green, .blue: true
    default: false
    }
  }
}

public struct InputSource: Equatable, Sendable {
  public let titleKey: String
  public let value: Int

  public static let standard: [InputSource] = [
    InputSource(titleKey: "input.dp1", value: 15),
    InputSource(titleKey: "input.dp2", value: 16),
    InputSource(titleKey: "input.hdmi1", value: 17),
    InputSource(titleKey: "input.hdmi2", value: 18),
    InputSource(titleKey: "input.usbc", value: 27),
  ]

  /// Alternate input codes used by some LG displays.
  public static let lg: [InputSource] = [
    InputSource(titleKey: "input.dp1", value: 208),
    InputSource(titleKey: "input.dp2", value: 209),
    InputSource(titleKey: "input.hdmi1", value: 144),
    InputSource(titleKey: "input.hdmi2", value: 145),
    InputSource(titleKey: "input.usbc", value: 210),
  ]

  /// Dell secondary input for picture-by-picture.
  public static let dellPBP: [InputSource] = standard.filter { $0.value != 27 }
}

public struct ControlChoice: Equatable, Sendable {
  public let titleKey: String
  public let value: Int
}

public enum ControlChoices {
  public static let pbpLayouts: [ControlChoice] = [
    ControlChoice(titleKey: "pbp.off", value: 0),
    ControlChoice(titleKey: "pbp.small", value: 33),
    ControlChoice(titleKey: "pbp.large", value: 34),
    ControlChoice(titleKey: "pbp.half", value: 36),
    ControlChoice(titleKey: "pbp.left", value: 43),
    ControlChoice(titleKey: "pbp.right", value: 44),
    ControlChoice(titleKey: "pbp.quad", value: 65),
  ]

  public static let dellKVM: [ControlChoice] = [
    ControlChoice(titleKey: "kvm.order", value: 1728),
    ControlChoice(titleKey: "kvm.next", value: 65280),
  ]

  public static let asusKVM: [ControlChoice] = [
    ControlChoice(titleKey: "kvm.usbB", value: 2),
    ControlChoice(titleKey: "kvm.usbC", value: 3),
  ]

  public static let standby: [ControlChoice] = [
    ControlChoice(titleKey: "power.standby", value: 2),
    ControlChoice(titleKey: "power.off", value: 4),
  ]
}

/// What the active display answered when it was probed. Vendor-specific
/// controls are decided by the EDID manufacturer code, because those
/// controls often answer reads on displays that do not have the feature.
public struct ControlCapabilities: Equatable, Sendable {
  public var supported: Set<DisplayControl>
  public var maximums: [DisplayControl: Int]
  public var manufacturer: String?

  public static let none = ControlCapabilities(supported: [], maximums: [:], manufacturer: nil)

  public init(
    supported: Set<DisplayControl>,
    maximums: [DisplayControl: Int],
    manufacturer: String?
  ) {
    self.supported = supported
    self.maximums = maximums
    self.manufacturer = manufacturer
  }

  public func supports(_ control: DisplayControl) -> Bool { supported.contains(control) }

  public var isDell: Bool { manufacturer == "DEL" }
  public var isLG: Bool { manufacturer == "GSM" }
  public var isASUS: Bool { manufacturer == "AUS" }
}

public struct DisplayDetails: Equatable, Sendable {
  public let uuid: String
  public let manufacturer: String?
  public let serial: String?

  public init(uuid: String, manufacturer: String?, serial: String?) {
    self.uuid = uuid
    self.manufacturer = manufacturer
    self.serial = serial
  }
}

extension M1DDCOutputParser {
  /// Parses `m1ddc display list detailed`. The serial and manufacturer stay in
  /// memory only; they are never written to the settings.
  public static func details(from output: String) -> [DisplayDetails] {
    var result: [DisplayDetails] = []
    var uuid: String?
    var manufacturer: String?
    var serial: String?

    func flush() {
      if let uuid { result.append(DisplayDetails(uuid: uuid, manufacturer: manufacturer, serial: serial)) }
      uuid = nil
      manufacturer = nil
      serial = nil
    }

    for rawLine in output.split(whereSeparator: \.isNewline) {
      let line = String(rawLine).trimmingCharacters(in: .whitespaces)
      if line.hasPrefix("[") {
        flush()
        uuid = displays(from: line).first?.uuid
      } else if line.hasPrefix("- Manufacturer:") {
        manufacturer = value(of: line)
      } else if line.hasPrefix("- AN Serial:") {
        serial = value(of: line)
      }
    }
    flush()
    return result
  }

  private static func value(of line: String) -> String? {
    guard let colon = line.firstIndex(of: ":") else { return nil }
    let text = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
    return text.isEmpty || text == "(null)" ? nil : text
  }
}
