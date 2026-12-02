import XCTest
@testable import Tentacle

@MainActor
final class CarPlayLoadingTests: XCTestCase {
    func testAllSavedTabsAppearBeforeAnyNetworkRequestAndRefreshIndependently() async {
        var shown: [LibrarySection] = []
        var started: Set<LibrarySection> = []
        var releaseNetwork = false
        let allStarted = expectation(description: "Every tab starts despite stalled network requests")
        let load = Task {
            await CarPlayLibraryLoading.load(sections: LibrarySection.allCases, showSaved: {
                shown.append($0)
            }, refresh: { section in
                XCTAssertEqual(shown, LibrarySection.allCases, "All saved libraries must appear before any network work")
                started.insert(section)
                if started.count == LibrarySection.allCases.count { allStarted.fulfill() }
                while !releaseNetwork && !Task.isCancelled { await Task.yield() }
            })
        }
        await fulfillment(of: [allStarted], timeout: 2)
        XCTAssertEqual(shown, LibrarySection.allCases)
        XCTAssertEqual(started.count, LibrarySection.allCases.count)
        releaseNetwork = true
        await load.value
    }

    func testDisconnectCancelsPendingTabRefreshes() async {
        let started = expectation(description: "Refresh started")
        started.expectedFulfillmentCount = LibrarySection.allCases.count
        var cancelled = 0
        let load = Task {
            await CarPlayLibraryLoading.load(sections: LibrarySection.allCases, showSaved: { _ in }, refresh: { _ in
                started.fulfill()
                do { try await Task.sleep(for: .seconds(30)) }
                catch { cancelled += 1 }
            })
        }
        await fulfillment(of: [started], timeout: 2)
        load.cancel()
        await load.value
        XCTAssertEqual(cancelled, LibrarySection.allCases.count)
    }
}
