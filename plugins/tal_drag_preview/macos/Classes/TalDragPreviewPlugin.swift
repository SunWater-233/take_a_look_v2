import Cocoa
import FlutterMacOS
import ObjectiveC

private final class PlotTrackpadDirection: NSResponder {
  private static var associationKey: UInt8 = 0
  private weak var view: NSView?
  private let channel: FlutterMethodChannel
  private var separation: NSPoint?

  static func install(on view: NSView, messenger: FlutterBinaryMessenger) {
    guard objc_getAssociatedObject(view, &associationKey) == nil else { return }

    // AppKit accepts indirect touches on NSView, but asserts on a gesture recognizer.
    view.allowedTouchTypes.insert(.indirect)
    let observer = PlotTrackpadDirection(view: view, messenger: messenger)
    observer.nextResponder = view.nextResponder
    // nextResponder is unretained. Keep the observer alive exactly as long as the view.
    objc_setAssociatedObject(view, &associationKey, observer, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    view.nextResponder = observer
  }

  private init(view: NSView, messenger: FlutterBinaryMessenger) {
    self.view = view
    channel = FlutterMethodChannel(name: "take_a_look/plot_trackpad", binaryMessenger: messenger)
    super.init()
  }

  required init?(coder: NSCoder) {
    fatalError("PlotTrackpadDirection is installed programmatically")
  }

  // AppKit's magnify events supply scale but don't reliably carry the touches.
  // Observe the contacts without claiming the gesture from Flutter's view.
  private func updateDirection(from event: NSEvent) {
    let touches = Array(event.touches(matching: .touching, in: view).filter { !$0.isResting })
    guard touches.count == 2,
          (touches[0].device as AnyObject?) === (touches[1].device as AnyObject?) else {
      report(nil)
      return
    }
    let first = touches[0].normalizedPosition
    let second = touches[1].normalizedPosition
    let size = touches[0].deviceSize
    report(NSPoint(x: abs(second.x - first.x) * size.width,
                   y: abs(second.y - first.y) * size.height))
  }

  private func report(_ span: NSPoint?) {
    guard separation != span else { return }
    separation = span
    channel.invokeMethod("direction", arguments: span.map { [Double($0.x), Double($0.y)] })
  }

  override func touchesBegan(with event: NSEvent) {
    updateDirection(from: event)
    nextResponder?.touchesBegan(with: event)
  }

  override func touchesMoved(with event: NSEvent) {
    updateDirection(from: event)
    nextResponder?.touchesMoved(with: event)
  }

  override func touchesEnded(with event: NSEvent) {
    updateDirection(from: event)
    nextResponder?.touchesEnded(with: event)
  }

  override func touchesCancelled(with event: NSEvent) {
    report(nil)
    nextResponder?.touchesCancelled(with: event)
  }
}

public class TalDragPreviewPlugin: NSObject, FlutterPlugin {
  private var registrar: FlutterPluginRegistrar?
  private weak var effectView: NSVisualEffectView?

  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "take_a_look/drag_preview_window",
      binaryMessenger: registrar.messenger)
    let effectsChannel = FlutterMethodChannel(
      name: "take_a_look/window_effects",
      binaryMessenger: registrar.messenger)
    let instance = TalDragPreviewPlugin()
    instance.registrar = registrar
    registrar.addMethodCallDelegate(instance, channel: channel)
    registrar.addMethodCallDelegate(instance, channel: effectsChannel)
    // Flutter's render view and desktop_drop's full-window overlay share this host.
    if let view = registrar.view?.superview {
      PlotTrackpadDirection.install(on: view, messenger: registrar.messenger)
    }
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    if call.method == "setWindowBackdrop" {
      let args = call.arguments as? [String: Any] ?? [:]
      let mode = args["mode"] as? String ?? "solid"
      let tintColor = args["tintColor"] as? Int ?? 0xFF161616
      let opacity = args["opacity"] as? Double ?? 1.0
      applyWindowBackdrop(mode: mode, tintColor: tintColor)
      registrar?.view?.window?.alphaValue = CGFloat(max(0.25, min(1.0, opacity)))
      result(true)
      return
    }
    if call.method == "setWindowOpacity" {
      let args = call.arguments as? [String: Any] ?? [:]
      let opacity = args["opacity"] as? Double ?? 1.0
      registrar?.view?.window?.alphaValue = CGFloat(max(0.25, min(1.0, opacity)))
      result(true)
      return
    }
    guard call.method == "setClickThrough",
          let arguments = call.arguments as? [String: Any],
          let enabled = arguments["enabled"] as? Bool else {
      result(FlutterMethodNotImplemented)
      return
    }
    registrar?.view?.window?.ignoresMouseEvents = enabled
    result(nil)
  }

  private func applyWindowBackdrop(mode: String, tintColor: Int) {
    guard let window = registrar?.view?.window,
          let contentView = window.contentView else { return }
    if mode == "solid" {
      effectView?.removeFromSuperview()
      effectView = nil
      window.isOpaque = true
      let red = CGFloat((tintColor >> 16) & 0xFF) / 255.0
      let green = CGFloat((tintColor >> 8) & 0xFF) / 255.0
      let blue = CGFloat(tintColor & 0xFF) / 255.0
      window.backgroundColor = NSColor(calibratedRed: red, green: green, blue: blue, alpha: 1.0)
      return
    }
    window.isOpaque = false
    window.backgroundColor = .clear
    if mode == "transparent" {
      effectView?.removeFromSuperview()
      effectView = nil
      return
    }
    let visualEffect: NSVisualEffectView
    if let existing = effectView {
      visualEffect = existing
    } else {
      visualEffect = NSVisualEffectView(frame: contentView.bounds)
      visualEffect.autoresizingMask = [.width, .height]
      visualEffect.blendingMode = .behindWindow
      visualEffect.state = .followsWindowActiveState
      contentView.addSubview(visualEffect, positioned: .below, relativeTo: nil)
      effectView = visualEffect
    }
    switch mode {
    case "mica":
      visualEffect.material = .underWindowBackground
    case "blur":
      visualEffect.material = .popover
    default:
      visualEffect.material = .hudWindow
    }
  }
}
