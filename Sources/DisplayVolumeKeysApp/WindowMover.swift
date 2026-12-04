import AppKit
import ApplicationServices
import DisplayVolumeKeysCore

/// Moves the windows of the external displays to the built-in display, like
/// macOS does when a monitor is unplugged. It only touches window positions
/// through the Accessibility API; it never changes the display configuration or
/// the connection to a monitor.
final class WindowMover {
  private struct DisplayGeometry {
    let id: CGDirectDisplayID
    /// Global coordinates with the origin at the top left, like Accessibility.
    let bounds: CGRect
    /// `bounds` without menu bar and Dock.
    let usable: CGRect
  }

  private let ownProcessID = ProcessInfo.processInfo.processIdentifier

  /// True when the built-in display and at least one other display are active.
  var canMoveWindows: Bool {
    let displays = activeDisplays()
    return displays.contains(where: { CGDisplayIsBuiltin($0.id) != 0 }) && displays.count > 1
  }

  /// Moves every ordinary window whose center is on an external display to the
  /// built-in display and brings the mouse pointer along. Returns the number of
  /// moved windows.
  @discardableResult
  func moveWindowsToBuiltInDisplay() -> Int {
    let displays = activeDisplays()
    guard let target = displays.first(where: { CGDisplayIsBuiltin($0.id) != 0 }) else { return 0 }
    let sources = displays.filter { $0.id != target.id }
    guard !sources.isEmpty else { return 0 }

    var count = 0
    forEachEligibleWindow { window, frame in
      guard let source = sources.first(where: { WindowGeometry.isOnDisplay(frame, display: $0.bounds) })
      else { return }
      let destination = WindowGeometry.relocate(frame, from: source.bounds, into: target.usable)
      if setFrame(destination, of: window) { count += 1 }
    }

    if let location = CGEvent(source: nil)?.location, !target.bounds.contains(location) {
      CGWarpMouseCursorPosition(CGPoint(x: target.bounds.midX, y: target.bounds.midY))
    }
    return count
  }

  // MARK: - Displays

  private func activeDisplays() -> [DisplayGeometry] {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }
    return ids.prefix(Int(count)).map(geometry(of:))
  }

  private func geometry(of id: CGDirectDisplayID) -> DisplayGeometry {
    let bounds = CGDisplayBounds(id)
    guard
      let screen = NSScreen.screens.first(where: {
        ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
          == id
      })
    else {
      return DisplayGeometry(id: id, bounds: bounds, usable: bounds)
    }

    // NSScreen uses bottom-left coordinates; Accessibility uses top-left.
    let top = screen.frame.maxY - screen.visibleFrame.maxY
    let bottom = screen.visibleFrame.minY - screen.frame.minY
    let left = screen.visibleFrame.minX - screen.frame.minX
    let right = screen.frame.maxX - screen.visibleFrame.maxX
    let usable = CGRect(
      x: bounds.minX + left,
      y: bounds.minY + top,
      width: bounds.width - left - right,
      height: bounds.height - top - bottom
    )
    return DisplayGeometry(id: id, bounds: bounds, usable: usable)
  }

  // MARK: - Windows

  /// Skips minimized, full-screen and non-standard windows: those have their
  /// own Space or behave differently, and moving them is not worth the risk.
  private func forEachEligibleWindow(_ body: (AXUIElement, CGRect) -> Void) {
    for app in NSWorkspace.shared.runningApplications
    where app.activationPolicy == .regular && app.processIdentifier != ownProcessID {
      let application = AXUIElementCreateApplication(app.processIdentifier)
      AXUIElementSetMessagingTimeout(application, 0.3)
      guard let windows = attribute(kAXWindowsAttribute, of: application) as? [AXUIElement] else {
        continue
      }
      for window in windows {
        AXUIElementSetMessagingTimeout(window, 0.3)
        let subrole = attribute(kAXSubroleAttribute, of: window) as? String
        guard subrole == kAXStandardWindowSubrole as String
          || subrole == kAXDialogSubrole as String
        else { continue }
        guard (attribute(kAXMinimizedAttribute, of: window) as? Bool) != true,
          (attribute("AXFullScreen", of: window) as? Bool) != true,
          let frame = frame(of: window)
        else { continue }
        body(window, frame)
      }
    }
  }

  private func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
      return nil
    }
    return value
  }

  private func frame(of window: AXUIElement) -> CGRect? {
    guard let positionValue = attribute(kAXPositionAttribute, of: window),
      let sizeValue = attribute(kAXSizeAttribute, of: window),
      CFGetTypeID(positionValue) == AXValueGetTypeID(),
      CFGetTypeID(sizeValue) == AXValueGetTypeID()
    else { return nil }

    var origin = CGPoint.zero
    var size = CGSize.zero
    guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &origin),
      AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
    else { return nil }
    return CGRect(origin: origin, size: size)
  }

  /// Position, size, position again: some apps clamp the size to the display
  /// the window is currently on, so the position needs a second pass.
  private func setFrame(_ rect: CGRect, of window: AXUIElement) -> Bool {
    var origin = rect.origin
    var size = rect.size
    guard let positionValue = AXValueCreate(.cgPoint, &origin),
      let sizeValue = AXValueCreate(.cgSize, &size)
    else { return false }

    let first = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, positionValue)
    AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeValue)
    AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, positionValue)
    return first == .success
  }
}
