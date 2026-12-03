import XCTest
import CoreImage
@testable import LUTzyKit

/// The preview render loops — `AppViewModel.schedulePreview()` and `scheduleOriginalPreview()`.
///
/// They replaced a 60 ms trailing debounce that every slider tick restarted, so a drag that never
/// paused never rendered: the preview froze for the length of the drag and caught up on release.
/// The contract now is **leading edge, latest wins, at most one render in flight**, and each test
/// here pins one clause of it. `FakeRenderEngine.gatePreviews()` holds a render in flight, which is
/// the only way to reach the coalescing path without racing the scheduler.
///
/// The batched-in-one-turn cases (a burst never renders a partial state) live beside the panels
/// that produce them, in `DevelopInspectorTests` and `AdjustInspectorTests`.
@MainActor
final class PreviewSchedulingTests: TempDirectoryTestCase {

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 5,
        _ condition: @MainActor () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while await !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(description)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Open an image and let its opening renders — preview and baseline — finish, so every count a
    /// test takes afterwards is its own.
    private func openAndSettle(_ viewModel: AppViewModel, _ fake: FakeRenderEngine) async throws {
        let url = try Fixtures.writeGradientPNG(width: 32, height: 24, named: "shot.png", in: tempDirectory)
        viewModel.openImage(url: url)
        try await waitUntil("the image to load") { viewModel.sourceImage != nil }
        try await waitUntil("the opening renders") { await fake.previewRequests.count >= 2 }
        try await Task.sleep(for: .milliseconds(100))
    }

    /// Many scheduling turns: enough for a scheduler that issued a render per edit to have issued
    /// them all, at no wall-clock cost worth mentioning.
    private func spin() async {
        for _ in 0..<200 { await Task.yield() }
    }

    // MARK: - Across opens

    /// A failed open leaves the image on screen, so it must leave that image's renders running too.
    /// `load()` cancels both loops before it knows the decode will fail, and only the success branch
    /// used to start them again — so an edit whose render was in flight never drew, and the preview
    /// sat one edit behind `document` beside an image that never left. Same shape as B15.
    func testAFailedOpenStillDrawsTheEditItCutShort() async throws {
        let fake = FakeRenderEngine()
        let viewModel = AppViewModel(engine: fake)
        try await openAndSettle(viewModel, fake)
        let shown = viewModel.previewNSImage

        await fake.gatePreviews()
        viewModel.adjustmentBinding(for: .exposure).wrappedValue = 0.5
        try await waitUntil("the edit's render to park") { await fake.parkedPreviewCount == 1 }

        let broken = tempDirectory.appendingPathComponent("broken.png")
        try Data("not an image".utf8).write(to: broken)
        viewModel.openImage(url: broken)
        try await waitUntil("the failed open to report") { viewModel.errorMessage != nil }

        // The open cancelled the parked render, which will discard its frame on waking. Only a
        // render restarted after the failure can put the edit on screen.
        try await waitUntil("the edit to be rendered again") {
            await fake.previewRequests.filter { $0.document.adjustments == [.exposure(ev: 0.5)] }.count == 2
        }
        await fake.releasePreviews()
        try await waitUntil("the edit to reach the screen") { viewModel.previewNSImage !== shown }
    }

    /// An edit made while the next image decodes starts a render of the image being left. On
    /// success that render is cancelled, so the new image is asked for at once rather than after a
    /// frame of the old one lands — a frame that would have been published as though it were
    /// current.
    func testANewImageDoesNotWaitForAFrameOfThePreviousOne() async throws {
        let fake = FakeRenderEngine()
        let viewModel = AppViewModel(engine: fake)
        try await openAndSettle(viewModel, fake)
        let previous = try XCTUnwrap(viewModel.sourceURL)

        await fake.gatePreviews()
        let atRest = await fake.previewRequests.count
        let next = try Fixtures.writeGradientPNG(width: 2400, height: 1600, named: "next.png", in: tempDirectory)
        viewModel.openImage(url: next)
        viewModel.adjustmentBinding(for: .exposure).wrappedValue = 0.5

        // **The first request after the edit is always the previous image's — not a race.** Both
        // tasks are queued on the main actor in this turn, the load first: it only *starts* the
        // decode before suspending, and the edit's loop then runs and asks for the image still in
        // `imageSource`. The decode's result can only come back to the main actor after that.
        // (This test used to wait for exactly one parked render and read the *last* request; on a
        // fast runner the decode finished, more renders parked, and both assumptions broke.)
        try await waitUntil("the edit's render") { await fake.previewRequests.count > atRest }
        let first = await fake.previewRequests[atRest]
        XCTAssertEqual(first.source?.backing, .url(previous),
                       "precondition: the edit's render must be of the previous image, or this proves nothing")
        XCTAssertEqual(first.document.adjustments, [.exposure(ev: 0.5)])

        try await waitUntil("the next image to load") { viewModel.sourceName == "next.png" }
        // With the edit applied: the comparison baseline strips adjustments and starts its own loop
        // on the new image regardless, so only the graded loop can issue this request.
        try await waitUntil("the next image's graded render while the old frame is still parked") {
            await fake.previewRequests.contains {
                $0.source?.backing == .url(next) && $0.document.adjustments == [.exposure(ev: 0.5)]
            }
        }
        await fake.releasePreviews()
    }

    // MARK: - Latest wins

    /// **The coalescing clause.** Edits made while a render is in flight must not each queue a
    /// render: they collapse into one follow-up, of the newest value, issued when the in-flight one
    /// lands. The intermediate values are never drawn — the user has already moved past them.
    ///
    /// Without this, a slider drag over an expensive render builds a queue the engine drains long
    /// after the pointer stopped, which is the same frozen-preview symptom by another route.
    func testEditsDuringAnInFlightRenderCoalesceIntoOneFollowUp() async throws {
        let fake = FakeRenderEngine()
        let viewModel = AppViewModel(engine: fake)
        try await openAndSettle(viewModel, fake)
        let atRest = await fake.previewRequests.count

        await fake.gatePreviews()
        viewModel.adjustmentBinding(for: .exposure).wrappedValue = 0.25
        try await waitUntil("the first render to park") { await fake.parkedPreviewCount == 1 }

        for ev in [0.5, 0.75, 1.0] {
            viewModel.adjustmentBinding(for: .exposure).wrappedValue = ev
            await spin()
        }
        let issuedWhileParked = await fake.previewRequests.count - atRest
        XCTAssertEqual(issuedWhileParked, 1,
                       "edits made during an in-flight render each issued their own render")

        await fake.releasePreviews()
        try await waitUntil("the newest value to render") {
            await fake.previewRequests.contains { $0.document.adjustments == [.exposure(ev: 1.0)] }
        }
        try await Task.sleep(for: .milliseconds(100))

        let drawn = await fake.previewRequests.dropFirst(atRest).map(\.document.adjustments)
        XCTAssertEqual(drawn, [[.exposure(ev: 0.25)], [.exposure(ev: 1.0)]],
                       "expected the in-flight render and one follow-up of the newest value, nothing else")
    }

    /// The baseline panel has its own loop and its own generation counter. A develop drag moves both
    /// panels, and each must coalesce on its own — a baseline that queued per tick would cost as much
    /// as the debounce it replaced was protecting against.
    func testTheComparisonBaselineCoalescesToo() async throws {
        let fake = FakeRenderEngine()
        let viewModel = AppViewModel(engine: fake)
        try await openAndSettle(viewModel, fake)
        let atRest = await fake.previewRequests.count

        await fake.gatePreviews()
        viewModel.updateDocument { $0.rawDevelop.exposure = 0.25 }
        // One graded render and one baseline render, both parked.
        try await waitUntil("both renders to park") { await fake.parkedPreviewCount == 2 }

        for ev in [0.5, 0.75, 1.0] {
            viewModel.updateDocument { $0.rawDevelop.exposure = ev }
            await spin()
        }
        let issuedWhileParked = await fake.previewRequests.count - atRest
        XCTAssertEqual(issuedWhileParked, 2, "one in flight per panel, and nothing queued behind them")

        await fake.releasePreviews()
        let baseline = viewModel.document.originalForComparison
        try await waitUntil("the newest baseline to render") {
            await fake.previewRequests.contains { $0.document == baseline && $0.lutID == nil }
        }
        try await Task.sleep(for: .milliseconds(100))

        let issued = await fake.previewRequests.count - atRest
        XCTAssertEqual(issued, 4, "each panel: the in-flight render plus one follow-up")
    }

    // MARK: - Leading edge

    /// The intensity slider had its own copy of the debounce. It must render on the first tick, with
    /// no timer in front of it — **sequence, not elapsed time**, as in
    /// `DevelopInspectorTests.testAnEditRendersWithoutWaiting`.
    func testAnIntensityTickRendersWithoutWaiting() async throws {
        let fake = FakeRenderEngine()
        let viewModel = AppViewModel(engine: fake)
        try await openAndSettle(viewModel, fake)

        let lut = TestImages.warmLUT()
        viewModel.selectLUT(lut)
        try await waitUntil("the graded render") {
            await fake.previewRequests.contains { $0.lutID == lut.lutID }
        }

        viewModel.setLUTIntensity(0.3)
        var sawTick = false
        for _ in 0..<1000 {
            sawTick = await fake.previewRequests.contains { $0.document.lut.intensity == 0.3 }
            if sawTick { break }
            await Task.yield()
        }
        XCTAssertTrue(sawTick, "an intensity tick must render without waiting on a timer")
    }

    // MARK: - The histogram waits for the loop to settle

    /// Every frame of a drag is now published, so a histogram tallied per frame would put a second
    /// render on the actor between every pair of preview frames and halve the frame rate the user is
    /// watching. It is tallied once, for the frame the loop settled on.
    func testTheHistogramIsTalliedWhenTheLoopSettlesNotPerFrame() async throws {
        let fake = FakeRenderEngine()
        let viewModel = AppViewModel(engine: fake)
        try await openAndSettle(viewModel, fake)

        // Info is the default tab; opening the inspector tallies once on its own.
        XCTAssertEqual(viewModel.inspectorTab, .info)
        viewModel.isInspectorPresented = true
        try await waitUntil("the opening tally") { await !fake.histogramRequests.isEmpty }
        try await Task.sleep(for: .milliseconds(100))
        let tallied = await fake.histogramRequests.count

        await fake.gatePreviews()
        viewModel.adjustmentBinding(for: .exposure).wrappedValue = 0.25
        try await waitUntil("the first render to park") { await fake.parkedPreviewCount == 1 }
        viewModel.adjustmentBinding(for: .exposure).wrappedValue = 1.0
        await spin()

        await fake.releasePreviews()
        try await waitUntil("the newest value to render") {
            await fake.previewRequests.contains { $0.document.adjustments == [.exposure(ev: 1.0)] }
        }
        try await waitUntil("the settled tally") { await fake.histogramRequests.count > tallied }
        try await Task.sleep(for: .milliseconds(150))

        let tallies = await fake.histogramRequests.dropFirst(tallied).map(\.document.adjustments)
        XCTAssertEqual(tallies, [[.exposure(ev: 1.0)]],
                       "two frames were drawn; only the one the loop settled on should be tallied")
    }
}
