import Cocoa
import FlutterMacOS
import XCTest

class RunnerTests: XCTestCase {

  @MainActor
  func testTrackpadRegistrationPreservesFlutterResponderChain() throws {
    // Launching the test host exercises plugin registration in awakeFromNib.
    let controller = try XCTUnwrap(NSApplication.shared.windows.compactMap {
      $0.contentViewController as? FlutterViewController
    }.first)
    let host = controller.view
    XCTAssertTrue(host.allowedTouchTypes.contains(.indirect))
    let observer = try XCTUnwrap(host.nextResponder)
    XCTAssertFalse(observer === controller)
    XCTAssertTrue(observer.nextResponder === controller)
  }

}
