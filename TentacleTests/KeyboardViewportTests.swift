import XCTest
import UIKit
@testable import Tentacle

final class KeyboardViewportTests: XCTestCase {
    func testDockedKeyboardReservesOnlyCoveredPartOfList() {
        let viewport = CGRect(x: 0, y: 100, width: 390, height: 650)
        let keyboard = CGRect(x: 0, y: 500, width: 390, height: 344)
        XCTAssertEqual(KeyboardViewport.bottomOverlap(viewport: viewport, keyboard: keyboard), 250)
    }
    func testAlreadyResizedListDoesNotGetASecondKeyboardInset() {
        let viewport = CGRect(x: 0, y: 100, width: 390, height: 400)
        let keyboard = CGRect(x: 0, y: 500, width: 390, height: 344)
        XCTAssertEqual(KeyboardViewport.bottomOverlap(viewport: viewport, keyboard: keyboard), 0)
    }
    func testHiddenFloatingAndOtherWindowKeyboardsDoNotShortenList() {
        let viewport = CGRect(x: 0, y: 100, width: 390, height: 650)
        XCTAssertEqual(KeyboardViewport.bottomOverlap(viewport: viewport, keyboard: CGRect(x: 0, y: 750, width: 390, height: 0)), 0)
        XCTAssertEqual(KeyboardViewport.bottomOverlap(viewport: viewport, keyboard: CGRect(x: 40, y: 300, width: 250, height: 180)), 0)
        XCTAssertEqual(KeyboardViewport.bottomOverlap(viewport: viewport, keyboard: CGRect(x: 500, y: 500, width: 390, height: 344)), 0)
    }
    func testLandscapeAndLargerThirdPartyKeyboardsUseTheirActualBoundary() {
        let landscape = CGRect(x: 0, y: 50, width: 844, height: 300)
        XCTAssertEqual(KeyboardViewport.bottomOverlap(viewport: landscape, keyboard: CGRect(x: 0, y: 190, width: 844, height: 200)), 160)
        let portrait = CGRect(x: 0, y: 100, width: 390, height: 650)
        XCTAssertEqual(KeyboardViewport.bottomOverlap(viewport: portrait, keyboard: CGRect(x: 0, y: 400, width: 390, height: 444)), 350)
    }
}
