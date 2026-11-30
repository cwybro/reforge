import AppKit
import ApplicationServices
import Foundation
import Testing

// Catches text that doesn't fit: cut off with "…", missing lines, or running past the edge of its
// window. Walks every window's accessibility tree and, for each piece of static text, measures the
// string in the font AX reports, wrapped at the width it was given. If it needs more height than
// it got, it was truncated. Any element sticking out of its window is clipped.
//
// Each screen is checked in its states with the longest text (notes that change with settings,
// error messages), since that's where cutoffs hide.

extension AXUIElement {
    var frame: CGRect {
        var p = CGPoint.zero, s = CGSize.zero
        if let v = attribute(kAXPositionAttribute) { AXValueGetValue(v as! AXValue, .cgPoint, &p) }
        if let v = attribute(kAXSizeAttribute) { AXValueGetValue(v as! AXValue, .cgSize, &s) }
        return CGRect(origin: p, size: s)
    }

    /// The font AX reports for the first character of a static text, as an NSFont.
    var textFont: NSFont? {
        guard let text = string(kAXValueAttribute), !text.isEmpty else { return nil }
        var range = CFRange(location: 0, length: (text as NSString).length)
        guard let rangeValue = AXValueCreate(.cfRange, &range) else { return nil }
        var out: AnyObject?
        guard AXUIElementCopyParameterizedAttributeValue(self, kAXAttributedStringForRangeParameterizedAttribute as CFString,
                                                         rangeValue, &out) == .success,
              let attributed = out as? NSAttributedString, attributed.length > 0,
              let info = attributed.attribute(NSAttributedString.Key("AXFont"), at: 0, effectiveRange: nil) as? [String: Any],
              let size = (info["AXFontSize"] as? NSNumber).map({ CGFloat($0.doubleValue) })
        else { return nil }
        let name = info["AXFontName"] as? String ?? ""
        if let font = NSFont(name: name, size: size) { return font }
        // System fonts report private names (".SFNS-Semibold", ".SFNSRounded-Bold"); rebuild them.
        let weights: [(String, NSFont.Weight)] = [("Black", .black), ("Heavy", .heavy), ("Semibold", .semibold),
                                                  ("Bold", .bold), ("Medium", .medium), ("Light", .light),
                                                  ("Thin", .thin), ("Ultralight", .ultraLight)]
        let weight = weights.first { name.localizedCaseInsensitiveContains($0.0) }?.1 ?? .regular
        var font = NSFont.systemFont(ofSize: size, weight: weight)
        if name.localizedCaseInsensitiveContains("Rounded"),
           let rounded = font.fontDescriptor.withDesign(.rounded).flatMap({ NSFont(descriptor: $0, size: size) }) {
            font = rounded
        }
        return font
    }
}

enum Layout {
    /// Text that's shortened on purpose (with the full value in a tooltip), by identifier.
    static let truncatesOnPurpose: Set<String> = [
        "onboarding.folder.path",   // long AddOns paths keep their end: "…/_retail_/Interface/AddOns"
    ]

    /// What's cut off in one window, as readable descriptions. Empty when everything fits.
    static func problems(in window: AXUIElement) -> [String] {
        var found: [String] = []
        func walk(_ el: AXUIElement, depth: Int, bounds: CGRect, inScroll: Bool) {
            let role = el.string(kAXRoleAttribute) ?? ""
            if let id = el.string(kAXIdentifierAttribute), truncatesOnPurpose.contains(id) { return }
            let frame = el.frame
            // A sheet is a window of its own, so its content is checked against the sheet.
            let bounds = role == kAXSheetRole || role == kAXWindowRole ? frame : bounds
            let label = el.string(kAXValueAttribute) ?? el.string(kAXTitleAttribute)
                ?? el.string(kAXIdentifierAttribute) ?? role
            // Scrolling content is allowed past the window's edge; everything else must be inside.
            if !inScroll, frame.width > 0, frame.height > 0,
               !bounds.insetBy(dx: -1, dy: -1).contains(frame) {
                found.append("“\(label)” (\(role)) sticks out of its window: \(frame) vs \(bounds)")
            }
            if role == kAXStaticTextRole, frame.width > 0, let text = el.string(kAXValueAttribute),
               !text.isEmpty, let font = el.textFont {
                let needed = (text as NSString).boundingRect(
                    with: CGSize(width: frame.width + 1, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: [.font: font]).height
                let line = font.ascender - font.descender + font.leading
                if needed > frame.height + line * 0.5 {
                    found.append("“\(text)” is cut off: needs \(Int(needed.rounded(.up)))pt of height at "
                                 + "\(Int(frame.width))pt wide, has \(Int(frame.height))pt")
                }
            }
            guard depth < 60 else { return }
            let scrolls = inScroll || role == kAXScrollAreaRole
            for child in el.children(kAXChildrenAttribute) {
                walk(child, depth: depth + 1, bounds: bounds, inScroll: scrolls)
            }
        }
        walk(window, depth: 0, bounds: window.frame, inScroll: false)
        return found
    }

    /// Every element's frame, to tell when transitions have finished moving things.
    static func frames(in el: AXUIElement, depth: Int = 0) -> [CGRect] {
        guard depth < 60 else { return [] }
        return [el.frame] + el.children(kAXChildrenAttribute).flatMap { frames(in: $0, depth: depth + 1) }
    }
}

extension AXApp {
    /// Fails the test for every piece of cut-off text in every open window, once nothing is
    /// moving any more (screens slide and fade in).
    func expectNoCutOffText(_ screen: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        var last: [CGRect] = []
        try await waitFor("\(screen) to stop moving", sourceLocation: sourceLocation) {
            let now = windows.flatMap { Layout.frames(in: $0) }
            defer { last = now }
            return now == last
        }
        for window in windows {
            let title = window.string(kAXTitleAttribute) ?? "window"
            for problem in Layout.problems(in: window) {
                Issue.record("\(screen) (\(title)): \(problem)", sourceLocation: sourceLocation)
            }
        }
    }
}

private func openSettings(_ app: AXApp) async throws {
    try await app.pressMenuItem(app.running.localizedName ?? "Reforge", titled: "Settings")
    try await app.element("settings.key")
}

@Suite("No cut-off text", .serialized, .enabled(if: ProcessInfo.processInfo.environment["REFORGE_E2E"] == "1"))
struct LayoutTests {
    @Test func settingsInEveryState() async throws {
        try await withReforge(.tracking) { app, fx in
            try await openSettings(app)
            try await app.expectNoCutOffText("Settings, defaults")

            try await app.press("settings.backgroundCheck")
            try await app.waitFor("background checks on") { fx.scheduledHours != nil }
            try await app.waitForText("settings.autoUpdateNote", containing: "background checks")
            try await app.expectNoCutOffText("Settings, background checks on")

            try await app.press("settings.autoUpdate")
            try await app.waitForText("settings.backgroundCheckNote", containing: "Installs the updates")
            try await app.expectNoCutOffText("Settings, background checks and auto-update on")
        }
    }

    @Test func settingsWithANotificationProblem() async throws {
        try await withReforge(.tracking, edit: { $0["denyNotifications"] = true }) { app, _ in
            try await openSettings(app)
            try await app.press("settings.backgroundCheck")
            try await app.element("settings.backgroundCheckProblem")
            try await app.expectNoCutOffText("Settings, notifications denied")
        }
    }

    @Test func addonListWithUpdatesAndAutoUpdates() async throws {
        try await withReforge(.tracking, edit: { $0["failInstallFileIds"] = [] }) { app, fx in
            try await app.waitForText("status.message", containing: "update")
            try await app.expectNoCutOffText("Addon list with an update")
            try await app.press("header.updateAll")
            try await app.waitFor("the update installed") { fx.trackedFileIds[Mods.alpha] == 1001 }
        }
        try await withReforge(.tracking, prepare: { fx in
            try fx.editConfig { $0["autoUpdate"] = true }
            try fx.editAddon(Mods.bravo) {
                $0["autoUpdatedAt"] = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3 * 86_400))
            }
        }) { app, _ in
            try await app.waitForText("status.message", containing: "automatically")
            try await app.element("addonRow.\(Mods.bravo).autoUpdated")
            try await app.expectNoCutOffText("Addon list with auto-update on")
        }
    }

    @Test func addSheet() async throws {
        try await withReforge(.tracking) { app, _ in
            try await app.press("header.add")
            try await app.element("addSheet.field")
            try await app.waitFor("search results") { app.find("search.total") != nil }
            try await app.expectNoCutOffText("Add sheet")
        }
    }

    @Test func welcomeFlow() async throws {
        try await withReforge(.fresh) { app, _ in
            try await app.element("onboarding.getStarted")
            try await app.expectNoCutOffText("Welcome")
            try await app.press("onboarding.getStarted")
            try await app.waitForText("onboarding.folder.path", containing: "AddOns")
            try await app.expectNoCutOffText("Welcome, AddOns folder")
            try await app.press("onboarding.folder.continue")
            try await app.element("onboarding.key.field")
            try await app.expectNoCutOffText("Welcome, API key")
            try await app.setValue("onboarding.key.field", badKey)
            try await app.press("onboarding.key.continue")
            try await app.element("onboarding.key.error")
            try await app.expectNoCutOffText("Welcome, rejected key")
        }
    }
}
