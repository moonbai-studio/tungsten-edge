import AppKit
import UniformTypeIdentifiers
import XCTest

final class PopupFileDragTests: XCTestCase {
    private var roots: [URL] = []
    private var pasteboards: [NSPasteboard] = []

    override func tearDownWithError() throws {
        roots.forEach { try? FileManager.default.removeItem(at: $0) }
        roots.removeAll()
        pasteboards.forEach { $0.releaseGlobally() }
        pasteboards.removeAll()
        PopupFileDrag.current = nil
        try super.tearDownWithError()
    }

    // MARK: What the drag carries

    func testZipArchiveDragsAsItsFileURLOnly() throws {
        let root = try makeRoot()
        try assertDragsAsFileURL(try file("测试 原名 v1.2.zip", in: root))
    }

    func testPlainTextDragsAsItsFileURLOnly() throws {
        let root = try makeRoot()
        try assertDragsAsFileURL(try file("中文 名字 说明.txt", in: root))
    }

    func testFolderDragsAsItsFileURLOnly() throws {
        let root = try makeRoot()
        let folder = root.appendingPathComponent("子文件夹 甲", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try assertDragsAsFileURL(folder)
    }

    /// The receiver must read back the user's file itself — not a copy, not a content-type payload
    /// that receivers would name after its type.
    private func assertDragsAsFileURL(_ url: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("PopupFileDragTests-\(UUID().uuidString)"))
        pasteboards.append(pasteboard)
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([PopupFileDrag.pasteboardWriter(for: url)]), file: file, line: line)

        let contentType = try XCTUnwrap(url.resourceValues(forKeys: [.contentTypeKey]).contentType,
                                        file: file, line: line)
        let types = pasteboard.types?.map(\.rawValue) ?? []
        XCTAssertTrue(types.contains(UTType.fileURL.identifier), "\(types)", file: file, line: line)
        XCTAssertFalse(types.contains(contentType.identifier), "\(contentType.identifier) registered",
                       file: file, line: line)

        let read = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL] ?? []
        XCTAssertEqual(read.map(\.standardizedFileURL.path), [url.standardizedFileURL.path], file: file, line: line)
        XCTAssertFalse(read.contains(where: PopupFileDrag.isTransientDragCopy), file: file, line: line)
    }

    // MARK: Temporary copies

    private let original = URL(fileURLWithPath: "/Users/tester/Downloads/报告 v2.pdf")
    private let swiftUICopy = URL(fileURLWithPath:
        "/Users/tester/Library/Caches/com.apple.SwiftUI.Drag-0B1C2D3E-4F50-6172-8394-A5B6C7D8E9F0/报告 v2.pdf")
    private let itemReplacementCopy = URL(fileURLWithPath:
        "/private/var/folders/ab/xyz/T/TemporaryItems/NSIRD_macos-dock-cc-v2_AbCdEf/报告 v2.pdf")

    func testRecognizesTheDragMachinerysTemporaryCopiesByPathOnly() {
        XCTAssertTrue(PopupFileDrag.isTransientDragCopy(swiftUICopy))
        XCTAssertTrue(PopupFileDrag.isTransientDragCopy(itemReplacementCopy))
        XCTAssertFalse(PopupFileDrag.isTransientDragCopy(original))
        // A user's own file or folder that merely starts with a marker is not a copy.
        XCTAssertFalse(PopupFileDrag.isTransientDragCopy(URL(fileURLWithPath: "/Users/tester/Downloads/NSIRD_notes.txt")))
        XCTAssertFalse(PopupFileDrag.isTransientDragCopy(URL(fileURLWithPath: "/Users/tester/Downloads/NSIRD_x/a.txt")))
        XCTAssertFalse(PopupFileDrag.isSwiftUIDragCopy(URL(fileURLWithPath: "/Users/tester/Downloads/com.apple.SwiftUI.Drag-x.txt")))
        // Only a cache under Library/Caches counts: a user folder named like one is real data.
        XCTAssertFalse(PopupFileDrag.isSwiftUIDragCopy(URL(fileURLWithPath:
            "/Users/tester/Downloads/backup/Caches/com.apple.SwiftUI.Drag-x/report.pdf")))
        XCTAssertTrue(PopupFileDrag.isSwiftUIDragCopy(URL(fileURLWithPath:
            "/Users/tester/Library/Containers/com.example.app/Data/Library/Caches/com.apple.SwiftUI.Drag-x/report.pdf")))
        // The cache directory itself is not a dragged file.
        XCTAssertFalse(PopupFileDrag.isSwiftUIDragCopy(swiftUICopy.deletingLastPathComponent()))

        XCTAssertTrue(PopupFileDrag.isSwiftUIDragCopy(swiftUICopy))
        // A screenshot thumbnail dragged in lives in an NSIRD_ directory and is the real payload.
        XCTAssertFalse(PopupFileDrag.isSwiftUIDragCopy(itemReplacementCopy))
    }

    func testAPopupDragPutsTheOriginalBackInPlaceOfItsCopy() {
        let resolution = PopupFileDrag.resolve([swiftUICopy], originals: [original])
        XCTAssertEqual(resolution, .init(urls: [original], restored: 1, dropped: 0))
        XCTAssertEqual(PopupFileDrag.resolve([itemReplacementCopy], originals: [original]),
                       .init(urls: [original], restored: 1, dropped: 0))
    }

    func testAPopupDragNeverCommitsACopyWithoutItsOriginal() {
        let other = URL(fileURLWithPath: "/Users/tester/Downloads/other.txt")
        XCTAssertEqual(PopupFileDrag.resolve([swiftUICopy], originals: [other]),
                       .init(urls: [], restored: 0, dropped: 1))
    }

    func testAPopupDragDeliveredAsTheFileItselfIsUntouched() {
        XCTAssertEqual(PopupFileDrag.resolve([original], originals: [original]),
                       .init(urls: [original], restored: 0, dropped: 0))
        // The copy and the file both arriving still act on the file once.
        XCTAssertEqual(PopupFileDrag.resolve([original, swiftUICopy], originals: [original]),
                       .init(urls: [original], restored: 1, dropped: 0))
    }

    func testADragFromAnotherAppKeepsItsTemporaryFiles() {
        XCTAssertEqual(PopupFileDrag.resolve([itemReplacementCopy], originals: []),
                       .init(urls: [itemReplacementCopy], restored: 0, dropped: 0))
    }

    func testOriginalsBelongOnlyToTheDragThatRecordedThem() {
        PopupFileDrag.current = .init(changeCount: 42, urls: [original])
        XCTAssertEqual(PopupFileDrag.originals(forDragChangeCount: 42), [original])
        XCTAssertEqual(PopupFileDrag.originals(forDragChangeCount: 43), [])
        PopupFileDrag.current = nil
        XCTAssertEqual(PopupFileDrag.originals(forDragChangeCount: 42), [])
    }

    // MARK: Helpers

    private func makeRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("PopupFileDragTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        roots.append(url)
        return url
    }

    private func file(_ name: String, in parent: URL) throws -> URL {
        let url = parent.appendingPathComponent(name)
        try Data("x".utf8).write(to: url)
        return url
    }
}
