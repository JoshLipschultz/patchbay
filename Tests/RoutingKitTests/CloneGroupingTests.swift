import XCTest
@testable import RoutingKit

/// Seen on a real Mac: Chrome's main process runs from a code-signing clone ending in
/// `.app.bundle`, while its helpers run from /Applications.
final class CloneGroupingTests: XCTestCase {
    private let clonePath = "/private/var/folders/xy/abc/X/com.google.Chrome.code_sign_clone/"
        + "code_sign_clone.3zZuDo/Google Chrome.app.bundle/Contents/MacOS/Google Chrome"

    func testCloneBundleIsRecognised() {
        XCTAssertEqual(AppGrouping.outermostAppBundle(of: clonePath),
                       "/private/var/folders/xy/abc/X/com.google.Chrome.code_sign_clone/"
                           + "code_sign_clone.3zZuDo/Google Chrome.app.bundle")
    }

    func testCloneAndOriginalHelpersAreOneApp() {
        let main = Fixture.process(30, pid: 53237, bundleID: "com.google.Chrome", path: clonePath,
                                   appName: "Google Chrome", appBundleID: "com.google.Chrome", playing: true)
        var helper = Fixture.chromeHelper
        helper.appBundleID = "com.google.Chrome"
        let s = Fixture.mac(processes: [main, helper])
        let groups = AppGrouping.groups(in: s)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups.first?.kind, .app)
        XCTAssertEqual(groups.first?.pids, [53237, 53322])
        XCTAssertEqual(groups.first?.ruleKey, "com.google.Chrome")
    }
}
