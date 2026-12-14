import AppKit
import XCTest
@testable import WideAwake

/// Uses the shipping AppKit views with disposable state and fake hardware.
@MainActor final class PanelPresentationTests: XCTestCase {
    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants($0) }
    }

    private func capture(_ panel: SliderPanel, name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["WIDEAWAKE_CAPTURE_DIR"] else { return }
        let root = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        panel.view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(panel.view.bitmapImageRepForCachingDisplay(in: panel.view.bounds))
        panel.view.effectiveAppearance.performAsCurrentDrawingAppearance {
            panel.view.cacheDisplay(in: panel.view.bounds, to: bitmap)
        }
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: root.appendingPathComponent(name + ".png"))
    }

    private func assertReadable(_ panel: SliderPanel, containing text: String, appearance: NSAppearance.Name, background: CGFloat, name: String) throws {
        panel.view.appearance = NSAppearance(named: appearance)
        panel.view.layer?.backgroundColor = NSColor(white: background, alpha: 1).cgColor
        let field = try XCTUnwrap(descendants(panel.view).compactMap { $0 as? NSTextField }.first { $0.stringValue.contains(text) })
        var color: NSColor?
        panel.view.effectiveAppearance.performAsCurrentDrawingAppearance { color = field.textColor?.usingColorSpace(.sRGB) }
        let rgb = try XCTUnwrap(color)
        func linear(_ x: CGFloat) -> CGFloat { x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
        let alpha = rgb.alphaComponent
        func composite(_ channel: CGFloat) -> CGFloat { channel * alpha + background * (1 - alpha) }
        let foreground = 0.2126 * linear(composite(rgb.redComponent)) + 0.7152 * linear(composite(rgb.greenComponent)) + 0.0722 * linear(composite(rgb.blueComponent))
        let bg = linear(background)
        let contrast = (max(foreground, bg) + 0.05) / (min(foreground, bg) + 0.05)
        print("CONTRAST \(name): \(contrast) foreground=\(rgb) background=\(background)")
        XCTAssertGreaterThanOrEqual(contrast, 4.5)
        try capture(panel, name: name)
    }

    func testSettingsValidationAndSaveThroughNativeControls() async throws {
        _ = NSApplication.shared
        let h = Harness(now: Date()); defer { h.home.destroy() }
        let m = h.makeManager(powerSnapshot: { PowerSnapshot(percent: 67) })
        let c = ManualLidSession(manager: m)
        let panel = SliderPanel(controller: c, manager: m)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 412), styleMask: .borderless, backing: .buffered, defer: false)
        window.contentViewController = panel
        panel.view.wantsLayer = true
        panel.view.layer?.backgroundColor = NSColor(white: 0.96, alpha: 1).cgColor
        panel.view.appearance = NSAppearance(named: .aqua)
        panel.enable()
        XCTAssertEqual(panel.slider.accessibilityValueDescription(), "Off")
        try capture(panel, name: "panel-off")
        await c.choose(6); panel.refresh()
        XCTAssertEqual(panel.slider.accessibilityValueDescription(), "1h 30min")
        let armDeadline = try XCTUnwrap(m.session?.endsAt).formatted(date: .abbreviated, time: .standard)
        let fields = descendants(panel.view).compactMap { $0 as? NSTextField }
        XCTAssertTrue(fields.contains { $0.stringValue.contains("Close by \(armDeadline)") })
        try capture(panel, name: "panel-ready")
        panel.view.appearance = NSAppearance(named: .darkAqua)
        panel.view.layer?.backgroundColor = NSColor(white: 0.16, alpha: 1).cgColor
        try capture(panel, name: "panel-dark")
        await c.stop(); panel.view.appearance = NSAppearance(named: .aqua)
        panel.view.layer?.backgroundColor = NSColor(white: 0.96, alpha: 1).cgColor
        _ = panel.perform(NSSelectorFromString("openSettings"))
        window.setContentSize(NSSize(width: 360, height: 572))
        let views = descendants(panel.view)
        let low = try XCTUnwrap(views.compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == "Low Power Mode battery percentage" })
        let stop = try XCTUnwrap(views.compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == "Stop timer battery percentage" })
        let save = try XCTUnwrap(views.compactMap { $0 as? NSButton }.first { $0.title == "Save" })
        XCTAssertEqual(low.stringValue, "40"); XCTAssertEqual(stop.stringValue, "10")
        XCTAssertTrue(save.isEnabled)
        try capture(panel, name: "settings")
        stop.stringValue = "45"; panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        XCTAssertFalse(save.isEnabled)
        try assertReadable(panel, containing: "The stop percentage must be lower", appearance: .aqua, background: 0.96, name: "settings-invalid-light")
        try assertReadable(panel, containing: "The stop percentage must be lower", appearance: .darkAqua, background: 0.16, name: "settings-invalid-dark")
        panel.view.appearance = NSAppearance(named: .aqua)
        panel.view.layer?.backgroundColor = NSColor(white: 0.96, alpha: 1).cgColor
        low.stringValue = "25"; stop.stringValue = "5"
        panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        XCTAssertTrue(save.isEnabled)
        save.performClick(nil)
        XCTAssertEqual(m.config.batterySettings, BatterySettings(lowPowerPercent: 25, stopPercent: 5))
        XCTAssertEqual(try h.store.loadConfig()?.batterySettings, m.config.batterySettings)
        window.orderOut(nil)
    }

    func testLowBatteryAndFailedRestoreHaveVisibleRecovery() async throws {
        _ = NSApplication.shared
        let h = Harness(now: Date()); defer { h.home.destroy() }
        let power = Locked(PowerSnapshot(percent: 9))
        let m = h.makeManager(powerSnapshot: { power.value })
        let c = ManualLidSession(manager: m)
        let panel = SliderPanel(controller: c, manager: m)
        _ = panel.view
        panel.view.appearance = NSAppearance(named: .aqua)
        panel.view.wantsLayer = true
        panel.view.layer?.backgroundColor = NSColor(white: 0.96, alpha: 1).cgColor
        panel.enable()
        XCTAssertTrue(panel.slider.isEnabled)
        try assertReadable(panel, containing: "Battery", appearance: .aqua, background: 0.96, name: "low-battery-light")
        try assertReadable(panel, containing: "Battery", appearance: .darkAqua, background: 0.16, name: "low-battery-dark")
        panel.view.appearance = NSAppearance(named: .aqua)
        panel.view.layer?.backgroundColor = NSColor(white: 0.96, alpha: 1).cgColor
        await c.choose(1); panel.refresh()
        XCTAssertEqual(c.phase, .blocked)
        power.value = PowerSnapshot(percent: 9, isCharging: true)
        panel.refresh()
        XCTAssertTrue(descendants(panel.view).compactMap { $0 as? NSTextField }.contains { $0.stringValue == "Power is ready. Choose a time to try again." })
        power.value = PowerSnapshot(percent: 50)
        await c.choose(1)
        h.guardFake.throwOn = ["disablesleep 0"]
        await c.stop(); panel.refresh()
        let retry = try XCTUnwrap(descendants(panel.view).compactMap { $0 as? NSButton }.first { $0.title == "Retry" })
        XCTAssertTrue(retry.isEnabled)
        let fields = descendants(panel.view).compactMap { $0 as? NSTextField }
        XCTAssertTrue(fields.contains { $0.stringValue == "Retry needed" })
        XCTAssertTrue(fields.contains { $0.stringValue.contains("choose Retry") &&
            $0.toolTip?.contains("password") == true })
        XCTAssertTrue(c.needsRecovery)
        XCTAssertFalse(panel.slider.isEnabled)
        try assertReadable(panel, containing: "could not restore sleep", appearance: .aqua, background: 0.96, name: "recovery-light")
        try assertReadable(panel, containing: "could not restore sleep", appearance: .darkAqua, background: 0.16, name: "recovery-dark")
        h.guardFake.throwOn = []
        await c.stop(); panel.refresh()
        XCTAssertTrue(panel.slider.isEnabled)
    }
}
