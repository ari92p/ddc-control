import AppKit

/// Draws the track itself, because macOS shows the stock slider gray until the
/// menu's window becomes active (after the first click).
private final class AccentSliderCell: NSSliderCell {
  override func drawBar(inside rect: NSRect, flipped: Bool) {
    let height: CGFloat = 4
    let bar = NSRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height)
    NSColor.quaternaryLabelColor.setFill()
    NSBezierPath(roundedRect: bar, xRadius: height / 2, yRadius: height / 2).fill()

    let knobCenter = knobRect(flipped: flipped).midX
    var fill = bar
    fill.size.width = max(0, min(bar.width, knobCenter - bar.minX))
    NSColor.controlAccentColor.setFill()
    NSBezierPath(roundedRect: fill, xRadius: height / 2, yRadius: height / 2).fill()
  }
}

private final class AccentSlider: NSSlider {
  override class var cellClass: AnyClass? {
    get { AccentSliderCell.self }
    set {}
  }
}

/// A labelled slider that sits inside a menu item.
final class SliderMenuView: NSView {
  private let slider: AccentSlider
  private let valueLabel = NSTextField(labelWithString: "")
  private let onChange: (Int) -> Void

  init(title: String, maximum: Int, onChange: @escaping (Int) -> Void) {
    self.slider = AccentSlider(value: 0, minValue: 0, maxValue: Double(max(maximum, 1)), target: nil, action: nil)
    self.onChange = onChange
    super.init(frame: NSRect(x: 0, y: 0, width: 250, height: 54))
    autoresizingMask = [.width]

    let titleLabel = NSTextField(labelWithString: title)
    titleLabel.font = .menuFont(ofSize: 0)
    titleLabel.frame = NSRect(x: 14, y: 33, width: 150, height: 17)
    addSubview(titleLabel)

    valueLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
    valueLabel.alignment = .right
    valueLabel.textColor = .secondaryLabelColor
    valueLabel.frame = NSRect(x: 186, y: 33, width: 50, height: 17)
    valueLabel.autoresizingMask = [.minXMargin]
    addSubview(valueLabel)

    slider.isContinuous = true
    slider.target = self
    slider.action = #selector(sliderMoved)
    slider.frame = NSRect(x: 14, y: 4, width: 222, height: 28)
    slider.autoresizingMask = [.width]
    addSubview(slider)
    setValue(0)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  func setValue(_ value: Int) {
    slider.doubleValue = Double(value)
    valueLabel.stringValue = String(value)
  }

  @objc private func sliderMoved() {
    let value = Int(slider.doubleValue.rounded())
    valueLabel.stringValue = String(value)
    onChange(value)
  }
}
