import XCTest

final class EarbudLabUITests: XCTestCase {
    @MainActor
    func testFreeSampleReport() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()

        func containing(_ text: String) -> XCUIElement {
            let predicate = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)
            return app.descendants(matching: .any).matching(predicate).firstMatch
        }

        let sample = app.buttons["查看示例报告"]
        XCTAssertTrue(sample.waitForExistence(timeout: 15))
        XCTAssertTrue(app.navigationBars["耳机检测"].exists)
        XCTAssertTrue(containing("查找已连接耳机").exists)
        XCTAssertTrue(app.staticTexts["只读"].exists)
        XCTAssertFalse(containing("演示数据").exists)
        sample.tap()

        XCTAssertTrue(containing("演示数据 · 未连接耳机").waitForExistence(timeout: 5))
        for text in ["双耳概况", "连接耳", "88%", "另一耳", "83%", "V310.1.865.11"] {
            XCTAssertTrue(containing(text).exists, text)
        }

        let disclosure = containing("查看报告内容")
        for _ in 0..<4 {
            if disclosure.exists && disclosure.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(disclosure.isHittable)
        disclosure.tap()
        app.swipeUp()
        XCTAssertTrue(containing("非实机检测结果").waitForExistence(timeout: 5))
        for text in ["连接耳　电量 88%", "另一耳　电量 83%", "5 个百分点", "0xFFFF / 0xFFFF"] {
            XCTAssertTrue(containing(text).exists, text)
        }
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Free sample report"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}
