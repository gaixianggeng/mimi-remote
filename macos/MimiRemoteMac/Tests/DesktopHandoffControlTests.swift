import SwiftUI
import XCTest
@testable import MimiRemoteMac

@MainActor
final class DesktopHandoffControlTests: XCTestCase {
    typealias Control = DesktopHandoffControl

    func testPreviewDoesNotQuitAndCannotChooseAnArbitraryTarget() {
        var requested = 0
        let lookup = {
            Control.Lookup.verified(.init(
                identity: "first",
                requestQuit: { requested += 1; return true },
                waitForExit: { true }
            ))
        }
        XCTAssertEqual(Control.execute("prepare", enabled: { true }, lookup: lookup), "ready first")
        XCTAssertEqual(Control.execute("quit other", enabled: { true }, lookup: lookup), "changed")
        XCTAssertEqual(Control.execute("quit first", enabled: { true }, lookup: { .absent }), "not_running")
        XCTAssertEqual(Control.execute("quit first", enabled: { true }, lookup: { .invalid }), "unavailable")
        for command in ["quit", "quit  first", "quit first extra", "prepare first", "force first"] {
            XCTAssertEqual(Control.execute(command, enabled: { true }, lookup: lookup), "unavailable")
        }
        XCTAssertEqual(Control.execute("prepare", enabled: { false }, lookup: {
            XCTFail("disabled helper should not look up running applications")
            return .invalid
        }), "disabled")
        var enabled = [true, false]
        XCTAssertEqual(Control.execute("quit first", enabled: { enabled.removeFirst() }, lookup: lookup), "disabled")
        XCTAssertEqual(requested, 0)
    }

    func testAcceptanceIsNotExitAndRelaunchNeverReceivesASecondRequest() {
        for (accepted, exited, reopened, expected) in [
            (false, false, false, "refused"), (true, false, false, "waiting"),
            (true, true, true, "changed"), (true, true, false, "exited")
        ] {
            var requests = 0
            var waited = false
            let response = Control.execute("quit first", enabled: { true }) {
                if waited && !reopened { return .absent }
                return .verified(.init(
                    identity: waited ? "second" : "first",
                    requestQuit: { requests += 1; return accepted },
                    waitForExit: { waited = true; return exited }
                ))
            }
            XCTAssertEqual(response, expected)
            XCTAssertEqual(requests, 1)
            XCTAssertEqual(waited, accepted)
        }
    }

    func testSettingsAtMacFormWidth() async throws {
        let host = NSHostingView(rootView: Form {
            DesktopHandoffSettings(isEnabled: .constant(false))
        }.formStyle(.grouped).frame(width: 568, height: 190))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 568, height: 190),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        await Task.yield()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        XCTAssertGreaterThanOrEqual(bitmap.pixelsWide, 568)
        let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                       uniformTypeIdentifier: "public.png")
        attachment.name = "DesktopHandoffSettings"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
