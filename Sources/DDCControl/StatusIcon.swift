import AppKit

/// Menu bar icon: a display with the text DDC on its screen. It is a template
/// image, so macOS tints it for the menu bar and dims it when disabled.
enum StatusIcon {
  static func make(accessibilityDescription: String) -> NSImage {
    let image = NSImage(size: NSSize(width: 24, height: 16), flipped: false) { _ in
      NSColor.black.set()

      let screen = NSBezierPath(
        roundedRect: NSRect(x: 1.75, y: 4.75, width: 20.5, height: 10.5),
        xRadius: 2,
        yRadius: 2
      )
      screen.lineWidth = 1.5
      screen.stroke()
      NSRect(x: 11.25, y: 2, width: 1.5, height: 3).fill()
      NSBezierPath(
        roundedRect: NSRect(x: 8, y: 1, width: 8, height: 1.5),
        xRadius: 0.75,
        yRadius: 0.75
      ).fill()

      let text = NSAttributedString(
        string: "DDC",
        attributes: [
          .font: NSFont.systemFont(ofSize: 6.5, weight: .heavy),
          .foregroundColor: NSColor.black,
          .kern: 0.2,
        ]
      )
      let size = text.size()
      text.draw(at: NSPoint(x: 12 - size.width / 2, y: 10 - size.height / 2))
      return true
    }
    image.isTemplate = true
    image.accessibilityDescription = accessibilityDescription
    return image
  }
}
