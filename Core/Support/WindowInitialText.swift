import Foundation

/// The initial drawn in the small disc on an icon-only window card. Pure so the rules are
/// unit-tested; the chip only renders the result.
///
/// A CJK title gives its first character; a Latin title gives one capital letter, or the first
/// letters of its first two words ("Final Cut" → "FC"); an emoji or symbol lead is kept as-is.
enum WindowInitialText {
    /// `nil` for a blank title: no disc is drawn then.
    static func resolve(title: String) -> String? {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return automatic(for: title)
    }

    static func automatic(for name: String) -> String {
        let words = name
            .split(whereSeparator: { $0.isWhitespace || $0 == "-" || $0 == "_" })
            .map { $0.drop(while: isLeadingNoise) }
            .filter { !$0.isEmpty }
        guard let first = words.first?.first else {
            return name.trimmingCharacters(in: .whitespacesAndNewlines).first.map { String($0) } ?? "?"
        }
        if isPictographic(first) || isCJK(first) { return String(first) }
        var initials = capital(first)
        if words.count > 1, let second = words[1].first,
           !isCJK(second), !isPictographic(second),
           second.isLetter || second.isNumber {
            initials += capital(second)
        }
        return initials
    }

    /// Punctuation a title often starts with ("[Work]", "~Temp") says nothing about which window it is.
    private static func isLeadingNoise(_ character: Character) -> Bool {
        !(character.isLetter || character.isNumber || isPictographic(character))
    }

    private static func capital(_ character: Character) -> String {
        // "ß".uppercased() is "SS"; one letter is the contract.
        String(String(character).uppercased().prefix(1))
    }

    private static func isPictographic(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        // `isEmoji` alone is true for digits and "#"; require an emoji presentation or a sequence.
        return scalar.properties.isEmojiPresentation
            || (scalar.properties.isEmoji && character.unicodeScalars.count > 1)
    }

    private static func isCJK(_ character: Character) -> Bool {
        guard let value = character.unicodeScalars.first?.value else { return false }
        switch value {
        case 0x2E80...0x2FDF, 0x3040...0x30FF, 0x3100...0x312F, 0x3400...0x4DBF,
             0x4E00...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0x20000...0x3134F:
            return true
        default:
            return false
        }
    }
}

/// What the icon-only label presentation changes on the strip, as pure decisions.
enum WindowLabelPresentation {
    /// `wouldShowTitle`: the card is one that renders a title in the other modes
    /// (`showsTitle` or a messaging app's window card), and is not a forced-icon-only chip.
    static func rendersInitialBadge(isIconOnly: Bool, wouldShowTitle: Bool) -> Bool {
        isIconOnly && wouldShowTitle
    }

    static func rendersInitialBadge(mode: WindowLabelMode, wouldShowTitle: Bool) -> Bool {
        rendersInitialBadge(isIconOnly: mode == .iconOnly, wouldShowTitle: wouldShowTitle)
    }

    /// Text of the hover bubble for a window card. Titled modes: always the app name.
    /// Icon-only presentation (Icon only mode, or Fixed width collapsed to 0): the window title
    /// for cards that would otherwise carry one.
    static func bubbleTitle(isIconOnly: Bool, wouldShowTitle: Bool,
                            windowTitle: String, appName: String) -> String {
        guard isIconOnly, wouldShowTitle,
              !windowTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return appName }
        return windowTitle
    }

    static func bubbleTitle(mode: WindowLabelMode, wouldShowTitle: Bool,
                            windowTitle: String, appName: String) -> String {
        bubbleTitle(isIconOnly: mode == .iconOnly, wouldShowTitle: wouldShowTitle,
                    windowTitle: windowTitle, appName: appName)
    }
}
