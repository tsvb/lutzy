import AppKit
import SwiftUI
import XCTest
@testable import LUTzyKit

/// Opens the window's real content and works the inspector (B31).
///
/// **A failure here can take the test process down**, because AppKit throws from its display cycle, where
/// a test cannot catch it. The message is "The window has been marked as needing another Update
/// Constraints in Window pass…". It means something in the window asks for a minimum size that never
/// settles; see `SourceSplitView`.
@MainActor
final class InspectorLayoutTests: TempDirectoryTestCase {

    /// About the size the window opens at, one where the panels' old minimum widths came to more than
    /// there was, and the smallest the app allows.
    private let sizes = [CGSize(width: 1464, height: 900), CGSize(width: 1000, height: 700), CGSize(width: 800, height: 530)]

    /// One window for all of them. `ToolbarTests` covers several.
    func testTheInspectorOpensAndClosesAtEveryWindowSize() async throws {
        let viewModel = AppViewModel(engine: RenderEngine())
        let jpeg = try Data(contentsOf: Fixtures.writeJPEG(
            width: 600, height: 400, orientation: 1, named: "shot.jpg", in: tempDirectory))
        viewModel.importPhotosData([("One", jpeg), ("Two", jpeg)])

        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: sizes[0]),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        // The minimum is the app's own; see `LUTzyApp`.
        let host = NSHostingView(rootView: ContentView(viewModel: viewModel).frame(minWidth: 800, minHeight: 500))
        host.sceneBridgingOptions = .all
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }

        let deadline = Date().addingTimeInterval(10)
        while viewModel.sourceImage == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNotNil(viewModel.sourceImage, "without an image the inspector is empty and nothing is tested")

        for size in sizes {
            window.setContentSize(size)
            for showsBrowser in [false, true] {
                viewModel.isSourceBrowserPresented = showsBrowser
                try await Task.sleep(for: .milliseconds(250))
                for _ in 0..<4 {
                    viewModel.isInspectorPresented.toggle()
                    try await Task.sleep(for: .milliseconds(120))
                }
                XCTAssertEqual(
                    window.contentRect(forFrameRect: window.frame).width, size.width, accuracy: 1,
                    "opening a panel must not resize the window"
                )
            }
        }
    }
}

/// How the source browser and the preview share the space between the sidebar and the inspector.
final class SourceSplitTests: XCTestCase {

    func testTheBrowserKeepsToItsWidths() {
        XCTAssertEqual(SourceSplit.browserWidth(240, in: 1200), 240)
        XCTAssertEqual(SourceSplit.browserWidth(50, in: 1200), 200, "dragged past its narrowest")
        XCTAssertEqual(SourceSplit.browserWidth(900, in: 1200), 360, "dragged past its widest")
    }

    func testTheBrowserGivesWayToThePreviewFirst() {
        XCTAssertEqual(SourceSplit.browserWidth(360, in: 700), 300, "the preview keeps its 400")
        XCTAssertEqual(SourceSplit.browserWidth(360, in: 500), 200, "but not at the cost of the browser's minimum")
        XCTAssertEqual(SourceSplit.browserWidth(360, in: 0), 200, "the first layout pass can offer nothing")
    }
}
