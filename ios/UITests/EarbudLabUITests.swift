import XCTest
import UIKit

final class EarbudLabUITests: XCTestCase {
    @MainActor private func open() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments.append("--legacy-ui")
        app.launch()
        XCTAssertTrue(app.buttons["连接耳机"].waitForExistence(timeout: 18))
        return app
    }
    @MainActor private func capture(_ app: XCUIApplication, _ title: String) {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = title
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
    @MainActor private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<4 {
            if element.exists && element.isHittable { return }
            app.swipeUp()
        }
        XCTAssertTrue(element.isHittable)
    }
    // WKWebView may expose its accessibility tree before WebKit has composited the page.
    // Sample the content area without the phone's status bar and home indicator.
    @MainActor private func captureRenderedStudio(_ app: XCUIApplication, _ title: String) {
        let deadline = Date().addingTimeInterval(30)
        var consecutive = 0
        repeat {
            let shot = app.screenshot()
            guard let frame = shot.image.cgImage,
                  let bitmap = CGContext(data: nil, width: 100, height: 200, bitsPerComponent: 8,
                                         bytesPerRow: 100, space: CGColorSpaceCreateDeviceGray(),
                                         bitmapInfo: CGImageAlphaInfo.none.rawValue),
                  let data = bitmap.data else {
                XCTFail("Could not sample Studio pixels")
                return
            }
            bitmap.interpolationQuality = .high
            bitmap.draw(frame, in: CGRect(x: 0, y: 0, width: 100, height: 200))
            let pixels = UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: 20000)
            let bright = pixels[1800..<18200].filter { $0 > 95 }.count
            print("Studio visible samples", title, bright)
            consecutive = bright > 120 ? consecutive + 1 : 0
            if consecutive == 3 {
                let attachment = XCTAttachment(screenshot: shot)
                attachment.name = title
                attachment.lifetime = .keepAlways
                add(attachment)
                return
            }
            Thread.sleep(forTimeInterval: 0.65)
        } while Date() < deadline
        capture(app, "Unrendered " + title)
        XCTFail("No stable visible Studio content")
    }
    @MainActor func testStudioHomeAndOfflineFirmware() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 30))
        captureRenderedStudio(app, "08 Studio normal launch")
        app.terminate()
        app.launchArguments = ["--smoke-demo"]
        app.launch()
        let web = app.webViews.firstMatch
        XCTAssertTrue(web.waitForExistence(timeout: 30))
        let catalog = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "865.10.PATCH", "865.10.PATCH")
        ).firstMatch
        XCTAssertTrue(catalog.waitForExistence(timeout: 45))
        captureRenderedStudio(app, "09 Studio firmware")
    }

    @MainActor func testVersionChoiceAndGuideWithoutBluetooth() {
        let app = open()
        capture(app, "01 Home")
        XCTAssertTrue(app.staticTexts["耳机固件助手"].exists)
        let usage = app.switches["flow-consent"]
        XCTAssertTrue(usage.exists)
        XCTAssertEqual(usage.value as? String, "1")
        XCTAssertTrue(app.buttons["flow-confirm"].exists)
        XCTAssertFalse(app.buttons["原版固件"].exists)
        XCTAssertFalse(app.buttons["从备份恢复主控"].exists)
        XCTAssertFalse(app.buttons["开始升级"].exists)
        let tools = app.buttons["备份与维护"]
        reveal(tools, in: app)
        tools.tap()
        XCTAssertTrue(app.buttons["返回固件更新"].exists)
        XCTAssertTrue(app.buttons["从备份恢复主控"].exists)
        XCTAssertTrue(app.buttons["只读检查备份 ZIP"].exists)
        let popup = app.buttons["iPhone 原生控制弹窗版"]
        reveal(popup, in: app)
        XCTAssertTrue(popup.isSelected)
        capture(app, "07 Default firmware")
        let native = app.buttons["iPhone 原生控制版"]
        let original = app.buttons["原版固件"]
        reveal(native, in: app)
        native.tap()
        XCTAssertTrue(native.isSelected)
        XCTAssertFalse(popup.isSelected)
        reveal(original, in: app)
        original.tap()
        XCTAssertTrue(original.isSelected)
        XCTAssertFalse(native.isSelected)
        XCTAssertFalse(app.buttons["开始暂存"].exists)
        XCTAssertFalse(app.buttons["确认安装"].exists)
        XCTAssertFalse(app.buttons["下载并校验成品包"].exists)
        for _ in 0..<4 where !popup.isHittable { app.swipeDown() }
        popup.tap()
        XCTAssertTrue(popup.isSelected)
        XCTAssertFalse(original.isSelected)
        XCTAssertFalse(app.buttons["准备暂存"].exists)
        let guide = app.buttons["使用指南"]
        XCTAssertTrue(guide.isHittable)
        guide.tap()
        XCTAssertTrue(app.buttons["完成"].waitForExistence(timeout: 8))
        capture(app, "02 Guide")
        app.buttons["完成"].tap()
        XCTAssertTrue(app.buttons["连接耳机"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["复核并安装"].exists)
    }

    @MainActor func testFailureReportIsOptionalAndRequiresContact() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments.append("--simulate-pro3-failure")
        app.launchArguments.append("--legacy-ui")
        app.launch()
        let button = app.buttons["上传排障包"]
        XCTAssertTrue(button.waitForExistence(timeout: 18))
        reveal(button, in: app)
        capture(app, "05 Failure")
        button.tap()
        let field = app.textFields["support-contact"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        XCTAssertFalse(app.switches["support-program"].exists)
        let submit = app.buttons["support-submit"]
        XCTAssertTrue(submit.exists)
        XCTAssertFalse(submit.isEnabled)
        XCTAssertFalse(app.buttons["重试提交"].exists)
        capture(app, "06 Opt-in report")
        field.tap()
        field.typeText("Test_123")
        XCTAssertTrue(submit.isEnabled)
        if app.buttons["收起键盘"].isHittable { app.buttons["收起键盘"].tap() }
        let decline = app.buttons["暂不上传"]
        reveal(decline, in: app)
        decline.tap()
        XCTAssertTrue(button.waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["确认安装"].exists)
    }

    @MainActor func testFreeSampleReport() {
        let app = open()
        let tools = app.buttons["备份与维护"]
        reveal(tools, in: app)
        tools.tap()
        func containing(_ text: String) -> XCUIElement {
            let p = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)
            return app.descendants(matching: .any).matching(p).firstMatch
        }
        let sample = app.buttons["查看示例报告"]
        reveal(sample, in: app)
        sample.tap()
        XCTAssertTrue(containing("演示数据 · 未连接耳机").waitForExistence(timeout: 8))
        for text in ["双耳概况", "连接耳", "88%", "另一耳", "83%", "V310.1.865.11"] {
            XCTAssertTrue(containing(text).exists, text)
        }
        capture(app, "03 Sample")
        let disclosure = containing("查看报告内容")
        reveal(disclosure, in: app)
        disclosure.tap()
        app.swipeUp()
        XCTAssertTrue(containing("非实机检测结果").waitForExistence(timeout: 5))
        for text in ["连接耳　电量 88%", "另一耳　电量 83%", "5 个百分点", "0xFFFF / 0xFFFF"] {
            XCTAssertTrue(containing(text).exists, text)
        }
        XCTAssertFalse(app.buttons["开始暂存"].exists)
        capture(app, "04 Report")
        let back = app.buttons["返回连接耳机"]
        reveal(back, in: app)
        back.tap()
        XCTAssertTrue(app.buttons["连接耳机"].waitForExistence(timeout: 8))
    }
}
