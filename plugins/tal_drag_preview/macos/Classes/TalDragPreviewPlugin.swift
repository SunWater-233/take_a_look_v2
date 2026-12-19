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

  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "take_a_look/drag_preview_window",
      binaryMessenger: registrar.messenger)
    let instance = TalDragPreviewPlugin()
    instance.registrar = registrar
    registrar.addMethodCallDelegate(instance, channel: channel)
    // Flutter's render view and desktop_drop's full-window overlay share this host.
    if let view = registrar.view?.superview {
      PlotTrackpadDirection.install(on: view, messenger: registrar.messenger)
    }
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard call.method == "setClickThrough",
          let arguments = call.arguments as? [String: Any],
          let enabled = arguments["enabled"] as? Bool else {
      result(FlutterMethodNotImplemented)
      return
    }
    registrar?.view?.window?.ignoresMouseEvents = enabled
    result(nil)
  }
}
