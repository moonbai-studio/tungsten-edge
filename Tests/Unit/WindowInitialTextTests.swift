import XCTest

final class WindowInitialTextTests: XCTestCase {
    func testChineseTitleGivesItsFirstCharacter() {
        XCTAssertEqual(WindowInitialText.automatic(for: "下载"), "下")
        XCTAssertEqual(WindowInitialText.automatic(for: "设计 素材"), "设")
    }

    func testLatinTitleGivesOneOrTwoCapitals() {
        XCTAssertEqual(WindowInitialText.automatic(for: "inbox"), "I")
        XCTAssertEqual(WindowInitialText.automatic(for: "Final Cut Projects"), "FC")
        XCTAssertEqual(WindowInitialText.automatic(for: "my-project"), "MP")
        XCTAssertEqual(WindowInitialText.automatic(for: "Final 剪辑"), "F")
        XCTAssertEqual(WindowInitialText.automatic(for: "[Work] Notes"), "WN")
        XCTAssertEqual(WindowInitialText.automatic(for: "2026 Taxes"), "2T")
    }

    func testEmojiLeadIsKept() {
        XCTAssertEqual(WindowInitialText.automatic(for: "📥 Inbox"), "📥")
        XCTAssertEqual(WindowInitialText.automatic(for: "👩‍💻 Code"), "👩‍💻")
    }

    func testBlankTitleDrawsNoBadge() {
        XCTAssertNil(WindowInitialText.resolve(title: ""))
        XCTAssertNil(WindowInitialText.resolve(title: "  \n"))
        XCTAssertEqual(WindowInitialText.resolve(title: "Notes"), "N")
    }

    func testBadgeOnlyOnTitledCardsInIconOnlyMode() {
        for mode in WindowLabelMode.allCases {
            XCTAssertEqual(WindowLabelPresentation.rendersInitialBadge(mode: mode, wouldShowTitle: true),
                           mode == .iconOnly)
            XCTAssertFalse(WindowLabelPresentation.rendersInitialBadge(mode: mode, wouldShowTitle: false))
        }
    }

    func testBubbleShowsWindowTitleOnlyInIconOnlyModeForTitledCards() {
        func bubble(_ mode: WindowLabelMode, _ titled: Bool, _ title: String = "Report.docx") -> String {
            WindowLabelPresentation.bubbleTitle(mode: mode, wouldShowTitle: titled, windowTitle: title, appName: "Pages")
        }
        XCTAssertEqual(bubble(.automatic, true), "Pages")
        XCTAssertEqual(bubble(.fixedWidth, true), "Pages")
        XCTAssertEqual(bubble(.iconOnly, true), "Report.docx")
        XCTAssertEqual(bubble(.iconOnly, false), "Pages")
        XCTAssertEqual(bubble(.iconOnly, true, "  "), "Pages")
    }

    @MainActor func testLabelModeMigrationAndClamp() {
        func store(_ configure: (UserDefaults) -> Void) -> AppSettingsStore {
            let suite = "WindowInitialTextTests.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
            configure(defaults)
            return AppSettingsStore(defaults: defaults)
        }
        XCTAssertEqual(store { _ in }.windowLabelMode, .automatic)
        XCTAssertEqual(store { $0.set(true, forKey: "com.tungsten.edge.windowLabelWidth.fixed") }.windowLabelMode, .fixedWidth)
        XCTAssertEqual(store { $0.set(false, forKey: "com.tungsten.edge.windowLabelWidth.fixed") }.windowLabelMode, .automatic)
        // The new key wins over the legacy bool; an unknown value falls back to the legacy bool.
        XCTAssertEqual(store {
            $0.set(true, forKey: "com.tungsten.edge.windowLabelWidth.fixed")
            $0.set("iconOnly", forKey: "com.tungsten.edge.windowLabelMode")
        }.windowLabelMode, .iconOnly)
        XCTAssertEqual(store {
            $0.set(true, forKey: "com.tungsten.edge.windowLabelWidth.fixed")
            $0.set("bogus", forKey: "com.tungsten.edge.windowLabelMode")
        }.windowLabelMode, .fixedWidth)
        // A saved width above the new ceiling reads back clamped; below it, preserved.
        XCTAssertEqual(store { $0.set(230.0, forKey: "com.tungsten.edge.windowLabelWidth.points") }.windowLabelWidth.points, 150)
        XCTAssertEqual(store { $0.set(120.0, forKey: "com.tungsten.edge.windowLabelWidth.points") }.windowLabelWidth.points, 120)
        XCTAssertEqual(WindowLabelWidth.maximum, 150)
    }

    @MainActor func testIconOnlyModePersistsAndSizingFlag() {
        let suite = "WindowInitialTextTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let store = AppSettingsStore(defaults: defaults)
        store.setWindowLabelMode(.iconOnly)
        XCTAssertTrue(store.chipLabelSizing.isIconOnly)
        XCTAssertFalse(store.chipLabelSizing.isFixed)
        XCTAssertEqual(AppSettingsStore(defaults: defaults).windowLabelMode, .iconOnly)
    }

    @MainActor func testFixedWidthCollapsedToZeroMatchesIconOnlyPresentation() {
        let suite = "WindowInitialTextTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let store = AppSettingsStore(defaults: defaults)
        store.setWindowLabelMode(.fixedWidth)
        store.setWindowLabelWidth(.iconOnly)

        XCTAssertEqual(store.windowLabelMode, .fixedWidth)
        XCTAssertTrue(store.usesIconOnlyWindowLabels)
        XCTAssertTrue(store.chipLabelSizing.isIconOnly)
        XCTAssertTrue(WindowLabelPresentation.rendersInitialBadge(
            isIconOnly: store.usesIconOnlyWindowLabels, wouldShowTitle: true))
        XCTAssertEqual(WindowLabelPresentation.bubbleTitle(
            isIconOnly: store.usesIconOnlyWindowLabels, wouldShowTitle: true,
            windowTitle: "Report.docx", appName: "Pages"), "Report.docx")

        // Persists across relaunch while keeping Fixed width selected.
        let reloaded = AppSettingsStore(defaults: defaults)
        XCTAssertEqual(reloaded.windowLabelMode, .fixedWidth)
        XCTAssertEqual(reloaded.windowLabelWidth, .iconOnly)
        XCTAssertTrue(reloaded.usesIconOnlyWindowLabels)

        // Dragging right restores titled presentation.
        store.setWindowLabelWidth(WindowLabelWidth(clamping: WindowLabelWidth.standardMinimum))
        XCTAssertFalse(store.usesIconOnlyWindowLabels)
        XCTAssertFalse(WindowLabelPresentation.rendersInitialBadge(
            isIconOnly: store.usesIconOnlyWindowLabels, wouldShowTitle: true))
        XCTAssertEqual(WindowLabelPresentation.bubbleTitle(
            isIconOnly: store.usesIconOnlyWindowLabels, wouldShowTitle: true,
            windowTitle: "Report.docx", appName: "Pages"), "Pages")
    }
}
