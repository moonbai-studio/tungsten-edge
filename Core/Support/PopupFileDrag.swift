import Foundation

/// The file drag out of a folder / shelf popup (grid cells and fan items), and the drop side's
/// guard against receiving a temporary copy of the dragged file instead of the file itself.
///
/// Both sources are AppKit dragging sessions whose only pasteboard item is the file's `NSURL` —
/// the shape a Finder drag has — so every receiver (the Trash chip, a pinned folder, the shelf,
/// Finder) acts on the user's file. Never a SwiftUI `.onDrag`: in-process drags through it
/// (macOS 27.2+) intermittently hand the receiver a copy under
/// `~/Library/Caches/com.apple.SwiftUI.Drag-<UUID>/` or an `NSIRD_` temporary directory, and the
/// Trash then moves the copy while the original stays in Downloads. Never register a content type
/// or a suggested name either: receivers take that data copy and name it after the type.
enum PopupFileDrag {
    /// The one pasteboard writer a popup drag carries per file.
    static func pasteboardWriter(for url: URL) -> NSURL {
        url as NSURL
    }

    /// The drag in flight from one of our popups: the drag pasteboard's `changeCount` right after
    /// the session wrote it, and the files the user actually picked up.
    struct Record: Equatable {
        let changeCount: Int
        let urls: [URL]
    }

    /// Set when a popup drag session begins and cleared when it ends. Main thread only.
    static var current: Record?

    /// The record of the drag whose pasteboard reads `changeCount` now, or nil for any other drag.
    static func originals(forDragChangeCount changeCount: Int) -> [URL] {
        guard let current, current.changeCount == changeCount else { return [] }
        return current.urls
    }

    /// A copy the system drag machinery made of a dragged file: inside SwiftUI's drag cache or an
    /// item replacement directory (`TemporaryItems/NSIRD_…`). Path components only — nothing is
    /// read from disk.
    static func isTransientDragCopy(_ url: URL) -> Bool {
        isSwiftUIDragCopy(url) || isInside(url, parents: ["TemporaryItems"], prefix: "NSIRD_")
    }

    /// A copy in SwiftUI's drag cache (`~/Library/Caches/com.apple.SwiftUI.Drag-<UUID>/`). Never a
    /// file the user meant: SwiftUI makes it for the drag and nothing else points at it.
    /// Anchored to `Library/Caches` (the home one or a sandbox container's): `canTrash` refuses
    /// every match, so a user folder that happens to be named `Caches/com.apple.SwiftUI.Drag-…`
    /// must not match.
    static func isSwiftUIDragCopy(_ url: URL) -> Bool {
        isInside(url, parents: ["Library", "Caches"], prefix: "com.apple.SwiftUI.Drag-")
    }

    /// Whether some directory of `url`'s path is `<parents…>/<prefix>…` — the item itself
    /// excluded, so a user's file that merely starts with the prefix does not count.
    private static func isInside(_ url: URL, parents: [String], prefix: String) -> Bool {
        let components = url.standardizedFileURL.pathComponents
        guard components.count >= parents.count + 2 else { return false }
        return (parents.count..<(components.count - 1)).contains { index in
            components[index].hasPrefix(prefix)
                && Array(components[(index - parents.count)..<index]) == parents
        }
    }

    struct Resolution: Equatable {
        var urls: [URL]
        /// Temporary copies replaced by the original they were made from.
        var restored = 0
        /// Temporary copies with no matching original, left out of the drop.
        var dropped = 0
    }

    /// Puts the user's own files back in place of temporary copies of them.
    ///
    /// Applies only to a drag that started in our popup (`originals` non-empty): a temporary file
    /// dragged in from elsewhere — a screenshot thumbnail lives in an `NSIRD_` directory — is that
    /// app's real payload and passes untouched. A copy is matched to an original by file name; one
    /// that matches none is dropped, so no receiver acts on a copy while the original stays put.
    static func resolve(_ urls: [URL], originals: [URL]) -> Resolution {
        guard !originals.isEmpty else { return Resolution(urls: urls) }
        var resolution = Resolution(urls: [])
        var seen = Set<String>()
        for url in urls {
            var chosen = url
            if isTransientDragCopy(url) {
                guard let original = originals.first(where: { $0.lastPathComponent == url.lastPathComponent }) else {
                    resolution.dropped += 1
                    continue
                }
                chosen = original
                resolution.restored += 1
            }
            if seen.insert(chosen.standardizedFileURL.path).inserted {
                resolution.urls.append(chosen)
            }
        }
        return resolution
    }
}
