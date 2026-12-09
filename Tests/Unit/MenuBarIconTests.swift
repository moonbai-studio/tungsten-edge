import AppKit
import Combine
import ImageIO
import UniformTypeIdentifiers
import XCTest

final class MenuBarIconTests: XCTestCase {
    @MainActor
    func testCancelledPreparationPreservesSavedIconAndReleasesBusyState() async throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let suite = folder.lastPathComponent
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = folder.appendingPathComponent("source.png")
        let saved = folder.appendingPathComponent("saved.png")
        let original = try png(width: 40, height: 30) { context in
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(CGRect(x: 4, y: 4, width: 25, height: 20))
        }
        try original.write(to: source)
        let queue = DispatchQueue(label: "MenuBarIconTests.cancel")
        let store = MenuBarIconStore(defaults: defaults, file: saved, queue: queue)
        await store.restore()
        try await store.saveImport(store.prepareImport(from: source))
        let before = try Data(contentsOf: saved)

        queue.suspend()
        let started = expectation(description: "Preparation is waiting for file IO")
        let observation = store.$isBusy.first(where: { $0 }).sink { _ in started.fulfill() }
        let preparation = Task { try await store.prepareImport(from: source) }
        await fulfillment(of: [started], timeout: 2)
        preparation.cancel()
        queue.resume()
        observation.cancel()

        do {
            _ = try await preparation.value
            XCTFail("Cancelled preparation must not produce a preview")
        } catch is CancellationError {
            XCTAssertFalse(store.isBusy)
            XCTAssertEqual(store.state.selection, .custom)
            XCTAssertEqual(defaults.string(forKey: MenuBarIconStore.preferenceKey), "custom")
            XCTAssertEqual(try Data(contentsOf: saved), before)
            _ = try await store.prepareImport(from: source)
        }
    }

    func testTransparentPNGIsCroppedCenteredAndKeepsAlphaNotColor() throws {
        let source = try png(width: 40, height: 30) { context in
            context.setFillColor(red: 1, green: 0, blue: 0, alpha: 0.5)
            context.fill(CGRect(x: 2, y: 3, width: 20, height: 10))
        }
        let image = try MenuBarIconImport.template(fromPNG: source)
        XCTAssertEqual(image.width, 80)
        XCTAssertEqual(image.height, 80)
        XCTAssertEqual(pixel(image, x: 40, y: 40), [0, 0, 0, 128])
        XCTAssertEqual(pixel(image, x: 2, y: 40)[3], 128)
        XCTAssertEqual(pixel(image, x: 77, y: 40)[3], 128)
        XCTAssertEqual(pixel(image, x: 1, y: 40)[3], 0)
        XCTAssertEqual(pixel(image, x: 78, y: 40)[3], 0)
        XCTAssertEqual(pixel(image, x: 40, y: 20)[3], 0)
        XCTAssertEqual(pixel(image, x: 40, y: 21)[3], 128)
        XCTAssertEqual(pixel(image, x: 40, y: 58)[3], 128)
        XCTAssertEqual(pixel(image, x: 40, y: 59)[3], 0)
    }

    @MainActor
    func testOldAndNewTemplatesRestoreAt19PointsWithoutRewritingOrRescalingAgain() async throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let suite = folder.lastPathComponent
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let saved = folder.appendingPathComponent("template.png")
        let source = folder.appendingPathComponent("source.png")
        let legacy = try png(width: 80, height: 80) { context in
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(CGRect(x: 4, y: 8, width: 72, height: 64))
            context.clear(CGRect(x: 24, y: 24, width: 32, height: 32))
        }
        try legacy.write(to: saved)
        try legacy.write(to: source)
        defaults.set("custom", forKey: MenuBarIconStore.preferenceKey)

        let store = MenuBarIconStore(defaults: defaults, file: saved, queue: .global(qos: .utility))
        await store.restore()
        XCTAssertEqual(store.state.selection, .custom)
        let legacyDisplay = try assertDisplayedTemplate(store)
        XCTAssertEqual(try Data(contentsOf: saved), legacy)

        let restarted = MenuBarIconStore(defaults: defaults, file: saved, queue: .global(qos: .utility))
        await restarted.restore()
        let legacyRestarted = try assertDisplayedTemplate(restarted)
        XCTAssertEqual(legacyDisplay.dataProvider?.data as Data?, legacyRestarted.dataProvider?.data as Data?)
        XCTAssertEqual(try Data(contentsOf: saved), legacy)

        let preview = try await restarted.prepareImport(from: source)
        try await restarted.saveImport(preview)
        let newDisplay = try assertDisplayedTemplate(restarted)
        let newBytes = try Data(contentsOf: saved)
        XCTAssertNotEqual(newBytes, legacy)

        let reopened = MenuBarIconStore(defaults: defaults, file: saved, queue: .global(qos: .utility))
        await reopened.restore()
        XCTAssertEqual(reopened.state.selection, .custom)
        let newRestarted = try assertDisplayedTemplate(reopened)
        XCTAssertEqual(newDisplay.dataProvider?.data as Data?, newRestarted.dataProvider?.data as Data?)
        XCTAssertEqual(try Data(contentsOf: saved), newBytes)
    }

    @MainActor
    func testRemovalClearsOnlyTheOwnedCopyAndPersistsTheEffectiveSelection() async throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let suite = folder.lastPathComponent
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = folder.appendingPathComponent("template.png")
        let saved = folder.appendingPathComponent("owned/template.png")
        let original = try png(width: 40, height: 30) { context in
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(CGRect(x: 4, y: 4, width: 25, height: 20))
        }
        try original.write(to: source)
        let store = MenuBarIconStore(defaults: defaults, file: saved, queue: .global(qos: .utility))
        for (selected, expected): (MenuBarIconChoice, MenuBarIconChoice) in [(.custom, .brand), (.wordmark, .wordmark)] {
            let preview = try await store.prepareImport(from: source)
            try await store.saveImport(preview)
            store.select(selected)
            try await store.removeCustomIcon()
            XCTAssertEqual(store.state.selection, expected)
            XCTAssertNil(store.state.customImage)
            XCTAssertFalse(FileManager.default.fileExists(atPath: saved.path))
            XCTAssertEqual(try Data(contentsOf: source), original)
            XCTAssertEqual(defaults.string(forKey: MenuBarIconStore.preferenceKey), expected == .brand ? nil : expected.rawValue)

            let reopened = MenuBarIconStore(defaults: defaults, file: saved, queue: .global(qos: .utility))
            await reopened.restore()
            XCTAssertEqual(reopened.state.selection, expected)
            XCTAssertNil(reopened.state.customImage)
        }
    }

    @MainActor
    func testRemovalDoesNotFollowARedirectedDirectoryOrClearSelectionOnFailure() async throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let suite = folder.lastPathComponent
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let owned = folder.appendingPathComponent("owned", isDirectory: true)
        let originals = folder.appendingPathComponent("originals", isDirectory: true)
        let source = originals.appendingPathComponent("template.png")
        let saved = owned.appendingPathComponent("template.png")
        try FileManager.default.createDirectory(at: originals, withIntermediateDirectories: true)
        let original = try png(width: 40, height: 30) { context in
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(CGRect(x: 4, y: 4, width: 25, height: 20))
        }
        try original.write(to: source)
        let store = MenuBarIconStore(defaults: defaults, file: saved, queue: .global(qos: .utility))
        let preview = try await store.prepareImport(from: source)
        try await store.saveImport(preview)
        let image = try XCTUnwrap(store.state.customImage)
        try FileManager.default.moveItem(at: owned, to: folder.appendingPathComponent("renamed"))
        try FileManager.default.createSymbolicLink(at: owned, withDestinationURL: originals)

        do {
            try await store.removeCustomIcon()
            XCTFail("Removal followed a symbolic link")
        } catch MenuBarIconImport.Failure.cannotRemove {
            XCTAssertEqual(store.state.selection, .custom)
            XCTAssertTrue(store.state.customImage === image)
            XCTAssertEqual(defaults.string(forKey: MenuBarIconStore.preferenceKey), "custom")
            XCTAssertEqual(try Data(contentsOf: source), original)
            XCTAssertFalse(store.isBusy)
        }
    }

    @MainActor
    func testStaticSVGWithLocalGradientPreservesCutout() async throws {
        let data = svg("""
            <defs><linearGradient id="ink"><stop offset="0" stop-color="#f00"/>
            <stop offset="1" style="stop-color: #00f; stop-opacity: .5"/></linearGradient></defs>
            <path fill="url(#ink)" fill-rule="evenodd" d="M2 2H28V18H2Z M10 6H20V14H10Z"/>
            """)
        let image = try await renderSVG(data)
        XCTAssertEqual(pixel(image, x: 40, y: 40)[3], 0)
        XCTAssertGreaterThan(pixel(image, x: 9, y: 40)[3], 200)
        XCTAssertGreaterThan(pixel(image, x: 70, y: 40)[3], 100)
        XCTAssertLessThan(pixel(image, x: 70, y: 40)[3], 180)
    }

    @MainActor
    func testSVGCompatibilityRendererPreservesTransparency() async throws {
        let svg = try MenuBarIconSVG(sanitizing: svg("<circle cx=\"15\" cy=\"10\" r=\"6\" fill=\"red\" opacity=\"0.5\"/>"))
        let png = try await MenuBarIconSVGRenderer().render(svg)
        let image = try MenuBarIconImport.template(fromPNG: png, renderedSVG: true)
        XCTAssertEqual(pixel(image, x: 40, y: 40), [0, 0, 0, 128])
        XCTAssertEqual(pixel(image, x: 6, y: 6)[3], 0)
    }

    func testActiveExternalAndOversizedSVGsAreRejected() {
        let rejected = [
            svg("<image href=\"https://example.com/art.png\"/>"),
            svg("<rect width=\"9\" height=\"9\" style=\"fill: url(file:///a)\"/>"),
            svg("<rect width=\"9\" height=\"9\" fill=\"url(&#35;missing)\"/>"),
            svg("<rect width=\"9\" height=\"9\" onclick=\"alert(1)\"/>"),
            svg("<script/>"),
            svg("<foreignObject/>"),
            svg("<use href=\"#recursion\" id=\"recursion\"/>"),
            svg("<style>@import 'https://example.com/style.css';</style>"),
            svg("<style>.shape {fill:url(https://example.com/paint)}</style>"),
            svg("<style>.shape {fill:&#92;75rl(https://example.com/paint)}</style>"),
            svg("<style>.shape {background-image:url(https://example.com/paint)}</style>"),
            svg("<use href=\"file:///a#shape\"/>"),
            svg("<defs><g id=\"group\"><use href=\"#group\"/></g></defs>"),
            svg("<defs><linearGradient id=\"a\" href=\"#b\"/><linearGradient id=\"b\" href=\"#a\"/></defs>"),
            Data("<!DOCTYPE svg [<!ENTITY item SYSTEM 'file:///a'>]><svg>&item;</svg>".utf8),
            Data("<?xml-stylesheet href='file:///a'?><svg viewBox='0 0 20 20'><rect width='9' height='9'/></svg>".utf8)
        ]
        for data in rejected {
            XCTAssertThrowsError(try MenuBarIconSVG(sanitizing: data)) {
                XCTAssertEqual($0 as? MenuBarIconImport.Failure, .unsupportedSVG)
            }
        }
        XCTAssertThrowsError(try MenuBarIconSVG(sanitizing: svg("", attributes: "width=\"800000\" height=\"20\""))) {
            XCTAssertEqual($0 as? MenuBarIconImport.Failure, .sizeLimit)
        }
        XCTAssertThrowsError(try MenuBarIconSVG(sanitizing: Data("<svg".utf8))) {
            XCTAssertEqual($0 as? MenuBarIconImport.Failure, .invalidImage)
        }
    }

    @MainActor
    func testIllustratorStyleWithRoundedBackgroundAndLocalReferences() async throws {
        let data = svg("""
            <metadata><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description/></rdf:RDF></metadata>
            <defs>
              <style type="text/css"><![CDATA[
                /* Illustrator-style class rules */
                .paper {fill:#e6eef3;}
                #主体, .ink {fill:url("#颜色");}
              ]]></style>
              <linearGradient id="深色"><stop offset="0" stop-color="#035587"/><stop offset="1" stop-color="#123456"/></linearGradient>
              <linearGradient id="颜色" href="#深色"/>
              <circle id="轮廓" cx="15" cy="10" r="4"/>
            </defs>
            <rect class="paper" width="30" height="20" rx="3"/>
            <g data-name="图层 1"><use id="主体" class="ink" href="#轮廓"/></g>
            """)
        let image = try await renderSVG(data)
        XCTAssertEqual(pixel(image, x: 40, y: 40)[3], 255)
        XCTAssertEqual(pixel(image, x: 8, y: 8)[3], 0)
        XCTAssertGreaterThan(pixel(image, x: 7, y: 40)[3], 200)
    }

    func testOpaquePNGExtractsLightOrDarkSubjectFromFlatBackground() throws {
        for (background, foreground) in [(0.1, 0.95), (0.9, 0.05)] {
            let opaque = try png(width: 48, height: 48) { context in
                context.setFillColor(gray: background, alpha: 1)
                context.fill(CGRect(x: 0, y: 0, width: 48, height: 48))
                context.setFillColor(gray: foreground, alpha: 1)
                context.fillEllipse(in: CGRect(x: 14, y: 10, width: 20, height: 20))
            }
            let image = try MenuBarIconImport.template(fromPNG: opaque)
            XCTAssertEqual(pixel(image, x: 40, y: 40), [0, 0, 0, 255])
            XCTAssertEqual(pixel(image, x: 8, y: 8)[3], 0)
        }
    }

    func testBlankLowContrastOversizedAndMislabeledFilesAreRejected() throws {
        let opaque = try png(width: 20, height: 20) { context in
            context.setFillColor(NSColor.white.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
        }
        let lowContrast = try png(width: 20, height: 20) { context in
            context.setFillColor(gray: 0.9, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
            context.setFillColor(gray: 0.87, alpha: 1)
            context.fill(CGRect(x: 5, y: 5, width: 10, height: 10))
        }
        for (data, failure): (Data, MenuBarIconImport.Failure) in [
            (opaque, .noVisibleShape), (lowContrast, .noVisibleShape),
            (try png(width: 20, height: 20) { _ in }, .noVisibleShape),
            (try png(width: 2049, height: 100) { _ in }, .sizeLimit),
            (Data(count: 2 * 1024 * 1024 + 1), .sizeLimit),
            (opaque.dropLast(15), .invalidImage), (svg("<rect width=\"9\" height=\"9\"/>"), .invalidImage)
        ] {
            XCTAssertThrowsError(try MenuBarIconImport.template(fromPNG: data)) {
                XCTAssertEqual($0 as? MenuBarIconImport.Failure, failure)
            }
        }
    }

    @MainActor
    func testLegacyChoicesKeepTheTextIconAndDropTheRemovedMinimalIcon() async throws {
        let suite = "MenuBarIconTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let saved = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let key = MenuBarIconStore.preferenceKey
        defaults.set("classic", forKey: key)
        let textStore = MenuBarIconStore(defaults: defaults, file: saved, queue: .global(qos: .utility))
        await textStore.restore()
        XCTAssertEqual(textStore.state.selection, .text)
        XCTAssertEqual(defaults.string(forKey: key), "classic")
        textStore.select(.wordmark)
        let wordmarkStore = MenuBarIconStore(defaults: defaults, file: saved, queue: .global(qos: .utility))
        await wordmarkStore.restore()
        XCTAssertEqual(wordmarkStore.state.selection, .wordmark)
        defaults.set("minimal", forKey: key)
        let minimalStore = MenuBarIconStore(defaults: defaults, file: saved, queue: .global(qos: .utility))
        await minimalStore.restore()
        XCTAssertEqual(minimalStore.state.selection, .brand)
        XCTAssertNil(defaults.object(forKey: key))
        XCTAssertEqual(MenuBarIconChoice.allCases, [.brand, .wordmark, .text, .custom])
    }

    @MainActor
    func testSelectionImportFailureSourceRemovalRelaunchAndReset() async throws {
        let suite = "MenuBarIconTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let source = folder.appendingPathComponent("source.svg")
        let saved = folder.appendingPathComponent("owned/template.png")
        let store = MenuBarIconStore(defaults: defaults, file: saved, queue: .global(qos: .utility))
        XCTAssertEqual(store.state.selection, .brand)
        store.select(.text)
        await store.restore()
        XCTAssertEqual(store.state.selection, .text)
        XCTAssertEqual(defaults.string(forKey: MenuBarIconStore.preferenceKey), "classic")
        try svg("<rect x=\"2\" y=\"2\" width=\"20\" height=\"12\"/>").write(to: source)
        let preview = try await store.prepareImport(from: source)
        XCTAssertTrue(preview.image.isTemplate)
        XCTAssertEqual(store.state.selection, .text)
        XCTAssertFalse(FileManager.default.fileExists(atPath: saved.path))
        try await store.saveImport(preview)
        let originalImage = try XCTUnwrap(store.state.customImage)
        let originalBytes = try Data(contentsOf: saved)
        XCTAssertTrue(originalImage.isTemplate)
        XCTAssertEqual(store.state.selection, .custom)
        try Data("broken".utf8).write(to: source)
        do {
            _ = try await store.prepareImport(from: source)
            XCTFail("Invalid import succeeded")
        } catch {
            XCTAssertEqual(store.state.selection, .custom)
            XCTAssertTrue(store.state.customImage === originalImage)
            XCTAssertEqual(try Data(contentsOf: saved), originalBytes)
        }
        try Data(originalBytes).write(to: folder.appendingPathComponent("blocked"))
        let blocked = MenuBarIconStore(defaults: defaults, file: folder.appendingPathComponent("blocked/template.png"), queue: .global(qos: .utility))
        await blocked.restore()
        blocked.select(.text)
        do {
            try await blocked.saveImport(preview)
            XCTFail("Save to a path under a regular file succeeded")
        } catch MenuBarIconImport.Failure.cannotSave {
            XCTAssertEqual(blocked.state.selection, .text)
            XCTAssertNil(blocked.state.customImage)
        }
        store.select(.custom)
        try svg("<circle cx=\"15\" cy=\"10\" r=\"8\"/>").write(to: source)
        _ = try await store.prepareImport(from: source)
        XCTAssertEqual(store.state.selection, .custom)
        XCTAssertTrue(store.state.customImage === originalImage)
        XCTAssertEqual(try Data(contentsOf: saved), originalBytes)
        let replacement = try await store.prepareImport(from: source)
        try await store.saveImport(replacement)
        XCTAssertNotEqual(try Data(contentsOf: saved), originalBytes)
        try FileManager.default.removeItem(at: source)
        let reopened = MenuBarIconStore(defaults: defaults, file: saved, queue: .global(qos: .utility))
        await reopened.restore()
        XCTAssertEqual(reopened.state.selection, .custom)
        XCTAssertNotNil(reopened.state.customImage)
        reopened.select(.brand)
        XCTAssertNil(defaults.object(forKey: MenuBarIconStore.preferenceKey))
        reopened.select(.custom)
        XCTAssertEqual(reopened.state.selection, .custom)
        try Data("corrupt".utf8).write(to: saved)
        let invalid = MenuBarIconStore(defaults: defaults, file: saved, queue: .global(qos: .utility))
        await invalid.restore()
        XCTAssertEqual(invalid.state.selection, .brand)
        XCTAssertNil(invalid.state.customImage)
        XCTAssertNil(defaults.object(forKey: MenuBarIconStore.preferenceKey))
    }

    func testBadgeIsATemplateAndClearsSpaceAroundDot() throws {
        let solid = NSImage(size: MenuBarIconAssets.size, flipped: false) { rect in
            NSColor.black.setFill()
            rect.fill()
            return true
        }
        let image = MenuBarIconAssets.badged(solid)
        XCTAssertTrue(image.isTemplate)
        XCTAssertEqual(image.size, MenuBarIconAssets.size)
        let data = try png(width: 80, height: 80) { context in
            context.scaleBy(x: 4, y: 4)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            image.draw(in: CGRect(origin: .zero, size: MenuBarIconAssets.size))
            NSGraphicsContext.restoreGraphicsState()
        }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))
        XCTAssertGreaterThan(bitmap.colorAt(x: 69, y: 9)?.alphaComponent ?? 0, 0.9)
        XCTAssertLessThan(bitmap.colorAt(x: 59, y: 9)?.alphaComponent ?? 1, 0.25)
        XCTAssertGreaterThan(bitmap.colorAt(x: 40, y: 40)?.alphaComponent ?? 0, 0.9)
    }

    private func svg(_ body: String, attributes: String = "viewBox=\"0 0 30 20\"") -> Data {
        Data("<svg xmlns=\"http://www.w3.org/2000/svg\" \(attributes)>\(body)</svg>".utf8)
    }

    private func makeTemporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MenuBarIconTests.\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @MainActor
    private func assertDisplayedTemplate(_ store: MenuBarIconStore) throws -> CGImage {
        let image = try XCTUnwrap(store.state.customImage)
        XCTAssertTrue(image.isTemplate)
        XCTAssertEqual(image.size, NSSize(width: 20, height: 20))
        let bitmap = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertEqual(bitmap.width, 80)
        XCTAssertEqual(bitmap.height, 80)
        XCTAssertEqual(pixel(bitmap, x: 1, y: 40)[3], 0)
        XCTAssertGreaterThan(pixel(bitmap, x: 2, y: 40)[3], 127)
        XCTAssertGreaterThan(pixel(bitmap, x: 77, y: 40)[3], 127)
        XCTAssertEqual(pixel(bitmap, x: 78, y: 40)[3], 0)
        XCTAssertEqual(pixel(bitmap, x: 40, y: 40)[3], 0)
        return bitmap
    }

    @MainActor
    private func renderSVG(_ data: Data) async throws -> CGImage {
        let svg = try MenuBarIconSVG(sanitizing: data)
        let png = try await MenuBarIconSVGRenderer().render(svg)
        return try MenuBarIconImport.template(fromPNG: png, renderedSVG: true)
    }

    private func png(width: Int, height: Int, draw: (CGContext) -> Void) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        draw(context)
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func pixel(_ image: CGImage, x: Int, y: Int) -> [UInt8] {
        let data = image.dataProvider!.data! as Data
        let offset = y * image.bytesPerRow + x * 4
        return Array(data[offset..<(offset + 4)])
    }
}
