import Foundation
import XCTest
@testable import HarnessMac

final class AppDelegateConstructionTests: XCTestCase {
    @MainActor
    func testDelegateAdaptorDefaultConstructionUsesNSObjectInitializer() {
        let delegateType: NSObject.Type = AppDelegate.self
        let delegate = delegateType.init()
        XCTAssertTrue(delegate is AppDelegate)
    }
}
