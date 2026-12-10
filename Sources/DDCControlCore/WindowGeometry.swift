import CoreGraphics
import Foundation

public enum WindowGeometry {
  /// A window belongs to a display when its center is on that display.
  public static func isOnDisplay(_ window: CGRect, display: CGRect) -> Bool {
    display.contains(CGPoint(x: window.midX, y: window.midY))
  }

  /// Moves a window from one display to another. The window keeps its offset
  /// from the top-left corner of the source display where it fits, and it is
  /// shrunk and shifted so it stays completely inside `usable`.
  public static func relocate(_ window: CGRect, from source: CGRect, into usable: CGRect) -> CGRect {
    let width = min(window.width, usable.width)
    let height = min(window.height, usable.height)
    let offsetX = min(max(window.minX - source.minX, 0), usable.width - width)
    let offsetY = min(max(window.minY - source.minY, 0), usable.height - height)
    return CGRect(
      x: usable.minX + offsetX,
      y: usable.minY + offsetY,
      width: width,
      height: height
    )
  }
}
