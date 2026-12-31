import AppKit
import SwiftUI
import XCTest
@testable import LUTzyKit

/// The window's toolbar, with more than one window open (B33).
///
/// **A failure here can take the test process down**, as in `InspectorLayoutTests`: AppKit throws
/// "NSToolbar … already contains an item with the identifier…" while it lays the second window out.
@MainActor
final class ToolbarTests: XCTestCase {

    func testASecondAndThirdWindowOpenWithTheSameToolbar() async throws {
        let first = window()
        defer { first.close() }
        let items = try await toolbarItems(of: first)
        XCTAssertTrue(items.contains("sidebar"), "the sidebar button; found \(items)")
        XCTAssertTrue(items.contains("inspector"), "found \(items)")

        // The cause, checked before a second window can take the process down with it.
        XCTAssertEqual(
            items.filter { $0.hasPrefix("com.apple.SwiftUI.") }, [],
            "SwiftUI adds its own items to every window's toolbar, and AppKit copies them there too"
        )

        for _ in 2...3 {
            let another = window()
            defer { another.close() }
            let theirs = try await toolbarItems(of: another)
            XCTAssertEqual(theirs, items)
            let stillThere = try await toolbarItems(of: first)
            XCTAssertEqual(stillThere, items, "opening a window must not change the others")
        }
    }

    private func window() -> NSWindow {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1200, height: 800),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: ContentView(viewModel: AppViewModel(engine: RenderEngine())))
        host.sceneBridgingOptions = .all
        window.contentView = host
        window.orderBack(nil)
        return window
    }

    /// The toolbar's identifiers, once SwiftUI has filled it in and AppKit has had time to copy it.
    private func toolbarItems(of window: NSWindow) async throws -> [String] {
        let deadline = Date().addingTimeInterval(10)
        while window.toolbar?.items.isEmpty ?? true, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(300))
        return window.toolbar?.items.map(\.itemIdentifier.rawValue) ?? []
    }
}
