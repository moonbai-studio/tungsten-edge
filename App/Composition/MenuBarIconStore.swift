import AppKit
import Combine
import ImageIO
import OSLog
import UniformTypeIdentifiers
import WebKit

enum MenuBarIconChoice: String, CaseIterable, Sendable {
    case brand, wordmark
    case text = "classic"
    case custom
}

struct MenuBarIconTiming: Sendable {
    #if DEBUG
    private static let logger = Logger(subsystem: "com.caye.macosdockcc.v2", category: "menu-bar-icon-timing")
    private let start = ProcessInfo.processInfo.systemUptime
    private let sequence = String(UUID().uuidString.prefix(8))
    #endif

    func mark(_ stage: String) {
        #if DEBUG
        let milliseconds = (ProcessInfo.processInfo.systemUptime - start) * 1_000
        Self.logger.notice("[\(sequence, privacy: .public)] \(stage, privacy: .public): +\(milliseconds, format: .fixed(precision: 1), privacy: .public) ms")
        #endif
    }
}

struct MenuBarIconAssets {
    static let size = NSSize(width: 20, height: 20)
    let brand = NSImage(named: "MenuBarIcon")
    let wordmark = NSImage(named: "MenuBarIconWordmark")
    let text = NSImage(named: "MenuBarIconClassic")
    let fallback = NSImage(systemSymbolName: "rectangle.3.offgrid.fill", accessibilityDescription: "Tungsten Edge")

    func image(for choice: MenuBarIconChoice, custom: NSImage?) -> NSImage? {
        switch choice {
        case .brand: return brand ?? fallback
        case .wordmark: return wordmark ?? brand ?? fallback
        case .text: return text ?? brand ?? fallback
        case .custom: return custom
        }
    }

    static func badged(_ base: NSImage) -> NSImage {
        let image = NSImage(size: size, flipped: false) { rect in
            base.draw(in: rect)
            let dot = NSRect(x: rect.maxX - 4.5, y: rect.maxY - 4.5, width: 4, height: 4)
            NSGraphicsContext.current?.compositingOperation = .clear
            NSBezierPath(ovalIn: dot.insetBy(dx: -1, dy: -1)).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            NSColor.black.setFill()
            NSBezierPath(ovalIn: dot).fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = String(localized: "Tungsten Edge — update available")
        return image
    }
}

@MainActor
final class MenuBarIconStore: ObservableObject {
    struct State {
        var selection: MenuBarIconChoice
        var customImage: NSImage?
    }

    struct ImportPreview: Identifiable {
        let id = UUID()
        fileprivate let bitmap: CGImage
        let image: NSImage
        let timing: MenuBarIconTiming

        @MainActor fileprivate init(bitmap: CGImage, timing: MenuBarIconTiming) {
            self.bitmap = bitmap
            self.timing = timing
            image = MenuBarIconStore.templateImage(bitmap)
        }
    }

    static let preferenceKey = "com.tungsten.edge.menuBarIcon"
    let assets = MenuBarIconAssets()
    @Published private(set) var state: State
    @Published private(set) var isBusy = false

    private let defaults: UserDefaults
    private let file: URL
    private let queue: DispatchQueue
    private var restoreTask: Task<Void, Never>?
    private var selectionChanged = false

    init(defaults: UserDefaults, file: URL, queue: DispatchQueue) {
        self.defaults = defaults
        self.file = file
        self.queue = queue
        let savedValue = defaults.string(forKey: Self.preferenceKey)
        let saved = savedValue.flatMap(MenuBarIconChoice.init(rawValue:)) ?? .brand
        state = State(selection: saved == .custom ? .brand : saved)
        if savedValue == "minimal" { persist(.brand) }
        restoreTask = Task { [weak self] in
            let bitmap = await withCheckedContinuation { continuation in
                queue.async { continuation.resume(returning: try? MenuBarIconImport.loadSaved(from: file)) }
            }
            guard let self else { return }
            let selection = self.selectionChanged ? self.state.selection : saved
            self.publish(selection: selection, bitmap: bitmap)
        }
    }

    convenience init(queue: DispatchQueue) {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        let bundleID = Bundle.main.bundleIdentifier ?? "com.caye.macosdockcc.v2"
        self.init(
            defaults: .standard,
            file: base.appendingPathComponent(bundleID, isDirectory: true).appendingPathComponent("menu-bar-icon.png"),
            queue: queue
        )
    }

    func statusImage(for state: State) -> NSImage? {
        assets.image(for: state.selection, custom: state.customImage) ?? assets.image(for: .brand, custom: nil)
    }

    func select(_ choice: MenuBarIconChoice) {
        guard !isBusy, choice != .custom || state.customImage != nil else { return }
        selectionChanged = true
        if state.selection != choice { state.selection = choice }
        persist(choice)
    }

    func restore() async {
        await restoreTask?.value
    }

    func prepareImport(from source: URL, timing: MenuBarIconTiming = MenuBarIconTiming()) async throws -> ImportPreview {
        try Task.checkCancellation()
        guard !isBusy else { throw CancellationError() }
        isBusy = true
        defer { isBusy = false }
        let prepared = try await performIO { try MenuBarIconImport.prepare(from: source) }
        try Task.checkCancellation()
        let bitmap: CGImage
        switch prepared {
        case let .template(image):
            timing.mark("PNG read and normalized")
            bitmap = image
        case let .vector(svg):
            timing.mark("SVG read and validated")
            let png: Data
            do {
                png = try await MenuBarIconSVGRenderer().render(svg, timing: timing)
            } catch {
                try Task.checkCancellation()
                throw MenuBarIconImport.Failure.invalidImage
            }
            try Task.checkCancellation()
            bitmap = try await performIO {
                try MenuBarIconImport.template(fromPNG: png, renderedSVG: true)
            }
            timing.mark("SVG normalized")
        }
        try Task.checkCancellation()
        let preview = ImportPreview(bitmap: bitmap, timing: timing)
        timing.mark("preview ready")
        return preview
    }

    func saveImport(_ preview: ImportPreview) async throws {
        guard !isBusy else { throw CancellationError() }
        isBusy = true
        defer { isBusy = false }
        await restore()
        let file = self.file
        let bitmap = preview.bitmap
        try await performIO { try MenuBarIconImport.save(bitmap, to: file) }
        selectionChanged = true
        publish(selection: .custom, bitmap: bitmap)
        persist(.custom)
    }

    func removeCustomIcon() async throws {
        guard !isBusy else { throw CancellationError() }
        isBusy = true
        defer { isBusy = false }
        await restore()
        guard state.customImage != nil else { return }
        let file = self.file
        try await performIO { try MenuBarIconImport.removeSaved(from: file) }
        publish(selection: state.selection, bitmap: nil)
    }

    private func performIO<Value: Sendable>(_ body: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result(catching: body)) }
        }
    }

    private func publish(selection: MenuBarIconChoice, bitmap: CGImage?) {
        let image = bitmap.map { Self.templateImage($0) }
        let validSelection = selection == .custom && image == nil ? .brand : selection
        state = State(selection: validSelection, customImage: image)
        if validSelection != selection { persist(validSelection) }
    }

    private static func templateImage(_ bitmap: CGImage) -> NSImage {
        let image = NSImage(cgImage: bitmap, size: MenuBarIconAssets.size)
        image.isTemplate = true
        image.accessibilityDescription = "Tungsten Edge"
        return image
    }

    private func persist(_ choice: MenuBarIconChoice) {
        if choice == .brand {
            defaults.removeObject(forKey: Self.preferenceKey)
        } else {
            defaults.set(choice.rawValue, forKey: Self.preferenceKey)
        }
    }
}

struct MenuBarIconSVG: Sendable {
    let data: Data
    let width: Int
    let height: Int

    init(sanitizing data: Data) throws {
        let svg = try StaticMenuBarSVG(data: data)
        self.data = svg.data
        width = svg.width
        height = svg.height
    }
}

@MainActor
final class MenuBarIconSVGRenderer: NSObject, WKNavigationDelegate {
    private var webView: WKWebView?
    private var load: CheckedContinuation<Void, Error>?

    func render(_ svg: MenuBarIconSVG, timing: MenuBarIconTiming = MenuBarIconTiming()) async throws -> Data {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        timing.mark("SVG web view constructed")
        webView = view
        view.navigationDelegate = self
        let timeout = Task { @MainActor [weak self] in
            try await Task.sleep(nanoseconds: 5_000_000_000)
            self?.finishLoading(.failure(MenuBarIconImport.Failure.invalidImage))
        }
        defer {
            timeout.cancel()
            view.stopLoading()
            webView = nil
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                load = continuation
                view.loadHTMLString("""
                    <!doctype html><meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:">
                    """, baseURL: nil)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finishLoading(.failure(CancellationError())) }
        }
        try Task.checkCancellation()
        timing.mark("SVG web view loaded")
        let result = try await view.callAsyncJavaScript("""
            const image = new Image();
            image.src = 'data:image/svg+xml;base64,' + source;
            await image.decode();
            const canvas = document.createElement('canvas');
            canvas.width = width;
            canvas.height = height;
            canvas.getContext('2d').drawImage(image, 0, 0, width, height);
            return canvas.toDataURL('image/png').split(',')[1];
            """, arguments: ["source": svg.data.base64EncodedString(), "width": svg.width, "height": svg.height], contentWorld: .defaultClient)
        guard let base64 = result as? String, let data = Data(base64Encoded: base64) else {
            throw MenuBarIconImport.Failure.invalidImage
        }
        timing.mark("SVG rendered")
        return data
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finishLoading(.success(())) }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finishLoading(.failure(error))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finishLoading(.failure(error))
    }

    private func finishLoading(_ result: Result<Void, Error>) {
        let pending = load
        load = nil
        pending?.resume(with: result)
    }
}

private final class StaticMenuBarSVG: NSObject, XMLParserDelegate {
    private static let namespace = "http://www.w3.org/2000/svg"
    private static let shapes: Set<String> = ["path", "rect", "circle", "ellipse", "line", "polygon", "polyline"]
    private static let gradients: Set<String> = ["linearGradient", "radialGradient"]
    private static let shapeAttributes: [String: Set<String>] = [
        "svg": ["width", "height", "viewBox", "version", "preserveAspectRatio"],
        "g": [], "defs": [], "title": [], "desc": [],
        "style": ["type"], "use": ["x", "y", "width", "height"],
        "path": ["d"], "rect": ["x", "y", "width", "height", "rx", "ry"],
        "circle": ["cx", "cy", "r"], "ellipse": ["cx", "cy", "rx", "ry"],
        "line": ["x1", "y1", "x2", "y2"], "polygon": ["points"], "polyline": ["points"],
        "linearGradient": ["x1", "y1", "x2", "y2", "gradientUnits", "gradientTransform", "spreadMethod"],
        "radialGradient": ["cx", "cy", "r", "fx", "fy", "fr", "gradientUnits", "gradientTransform", "spreadMethod"],
        "stop": ["offset", "stop-color", "stop-opacity"]
    ]
    private static let appearance: Set<String> = [
        "fill", "stroke", "color", "fill-rule", "fill-opacity", "stroke-opacity", "stroke-width",
        "stroke-linecap", "stroke-linejoin", "stroke-miterlimit", "stroke-dasharray", "stroke-dashoffset",
        "opacity", "transform"
    ]
    private static let cssProperties = appearance.union(["stop-color", "stop-opacity", "display", "visibility"])
    private static let identifier = #"[_\p{L}][-_\p{L}\p{M}\p{N}]{0,127}"#
    private static let fragmentID = #"[_\p{L}][-.\p{L}\p{M}\p{N}_]{0,127}"#
    private static let cssSelector = #"(?:[A-Za-z][A-Za-z0-9-]*|\*)?(?:[.#]"# + identifier + #")*"#
    private static let numericPattern = try! NSRegularExpression(pattern: #"[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?"#)

    private var output = ""
    private var elements: [String] = []
    private var count = 0
    private var ignoredDepth = 0
    private var stylesheet = ""
    private var ids: [String: String] = [:]
    private var useReferences: [String] = []
    private var gradientLinks: [String: String] = [:]
    private var paintReferences: Set<String> = []
    private var failure: MenuBarIconImport.Failure?
    private(set) var width = 0
    private(set) var height = 0

    var data: Data { Data(output.utf8) }

    init(data: Data) throws {
        super.init()
        guard data.count <= 256 * 1024 else { throw MenuBarIconImport.Failure.sizeLimit }
        guard var text = String(data: data, encoding: .utf8), !text.contains("\0") else { throw MenuBarIconImport.Failure.invalidImage }
        if text.hasPrefix("\u{feff}") { text.removeFirst() }
        guard !text.contains("<!DOCTYPE"), !text.contains("<!ENTITY") else { throw MenuBarIconImport.Failure.unsupportedSVG }
        if let declaration = text.range(of: #"\A<\?xml(?=[ \t\r\n])"#, options: .regularExpression) {
            guard let end = text.range(of: "?>", range: declaration.upperBound..<text.endIndex),
                  Self.matches(String(text[..<end.upperBound]), #"<\?xml\s+version\s*=\s*(?:"1\.[01]"|'1\.[01]')(?:\s+encoding\s*=\s*(?:"(?i:UTF-8)"|'(?i:UTF-8)'))?(?:\s+standalone\s*=\s*(?:"(?:yes|no)"|'(?:yes|no)'))?\s*\?>"#)
            else { throw MenuBarIconImport.Failure.invalidImage }
            text.removeSubrange(..<end.upperBound)
        }
        let parser = XMLParser(data: Data(text.utf8))
        parser.shouldProcessNamespaces = true
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = self
        guard parser.parse(), width > 0, height > 0, elements.isEmpty else {
            throw failure ?? MenuBarIconImport.Failure.invalidImage
        }
        guard paintReferences.allSatisfy({ ids[$0].map(Self.gradients.contains) == true }),
              useReferences.allSatisfy({ ids[$0].map(Self.shapes.contains) == true }),
              gradientLinks.keys.allSatisfy({ validGradientChain(from: $0) }) else {
            throw MenuBarIconImport.Failure.unsupportedSVG
        }
    }

    func parser(_ parser: XMLParser, foundProcessingInstructionWithTarget target: String, data: String?) {
        reject(parser)
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        count += 1
        guard count <= 1024, elements.count + ignoredDepth < 16 else { reject(parser, .sizeLimit); return }
        if ignoredDepth > 0 || (["metadata", "title", "desc"].contains(name) && ["svg", "g", "defs"].contains(elements.last ?? "")) {
            ignoredDepth += 1
            return
        }
        guard let specific = Self.shapeAttributes[name], namespaceURI == nil || namespaceURI == "" || namespaceURI == Self.namespace,
              isAllowedChild(name, of: elements.last) else { reject(parser); return }

        var values = attributes.filter { !$0.key.hasPrefix("data-") && $0.key != "xml:space" }
        let href = values.removeValue(forKey: "href")
        let legacyHref = values.removeValue(forKey: "xlink:href")
        if let reference = href ?? legacyHref {
            guard (href == nil || legacyHref == nil || href == legacyHref), reference.hasPrefix("#"),
                  Self.matches(String(reference.dropFirst()), Self.fragmentID) else { reject(parser); return }
            let target = String(reference.dropFirst())
            if name == "use" {
                guard useReferences.count < 64 else { reject(parser, .sizeLimit); return }
                useReferences.append(target)
            } else if Self.gradients.contains(name), let id = values["id"] {
                gradientLinks[id] = target
            } else { reject(parser); return }
        } else if name == "use" { reject(parser); return }

        if let style = values["style"] {
            guard let safe = declarations(style) else { reject(parser); return }
            values["style"] = safe
        }
        guard values.allSatisfy({ key, value in
            if name == "svg", ["width", "height", "viewBox"].contains(key) { return true }
            return (specific.contains(key) || Self.cssProperties.contains(key) || ["id", "class", "style"].contains(key))
                && allowedValue(value, for: key)
        }) else { reject(parser); return }
        if name == "svg" {
            if let reason = setSize(from: &values) { reject(parser, reason); return }
        }
        if let id = values["id"] {
            guard ids.updateValue(name, forKey: id) == nil else { reject(parser); return }
        }
        values["xlink:href"] = href ?? legacyHref
        elements.append(name)
        output += "<\(name)"
        if name == "svg" { output += " xmlns=\"\(Self.namespace)\" xmlns:xlink=\"http://www.w3.org/1999/xlink\"" }
        for (key, value) in values.sorted(by: { $0.key < $1.key }) {
            output += " \(key)=\"\(Self.escape(value))\""
        }
        output += ">"
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if ignoredDepth > 0 { ignoredDepth -= 1; return }
        guard elements.popLast() == name else { parser.abortParsing(); return }
        if name == "style" {
            guard let safe = stylesheetRules(stylesheet) else { reject(parser); return }
            output += Self.escape(safe)
            stylesheet = ""
        }
        output += "</\(name)>"
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if elements.last == "style" { stylesheet += string }
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        guard elements.last == "style" else { return }
        guard let text = String(data: data, encoding: .utf8) else { reject(parser); return }
        stylesheet += text
    }

    private func reject(_ parser: XMLParser, _ reason: MenuBarIconImport.Failure = .unsupportedSVG) {
        failure = reason
        parser.abortParsing()
    }

    private func validGradientChain(from id: String) -> Bool {
        var current = id
        var visited: Set<String> = []
        while let target = gradientLinks[current] {
            guard visited.count < 8, visited.insert(current).inserted,
                  ids[target].map(Self.gradients.contains) == true else { return false }
            current = target
        }
        return true
    }

    private func stylesheetRules(_ raw: String) -> String? {
        guard raw.utf8.count <= 32 * 1024 else { return nil }
        let stylesheet = raw.replacingOccurrences(of: #"(?s)/\*.*?\*/"#, with: " ", options: .regularExpression)
        let parts = stylesheet.components(separatedBy: "}")
        guard parts.count <= 129, parts.last?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true else { return nil }
        var rules: [String] = []
        for part in parts.dropLast() {
            let rule = part.components(separatedBy: "{")
            guard rule.count == 2, rule[0].utf8.count <= 512, let safe = declarations(rule[1]) else { return nil }
            let selectors = rule[0].components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard selectors.allSatisfy({ !$0.isEmpty && Self.matches($0, Self.cssSelector) }) else { return nil }
            rules.append(selectors.joined(separator: ",") + "{" + safe + "}")
        }
        return rules.joined(separator: "\n")
    }

    private func declarations(_ style: String) -> String? {
        guard style.utf8.count <= 2048 else { return nil }
        var result: [String] = []
        for declaration in style.components(separatedBy: ";") where !declaration.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let pair = declaration.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard pair.count == 2, Self.cssProperties.contains(pair[0]), allowedValue(pair[1], for: pair[0]) else { return nil }
            result.append("\(pair[0]):\(pair[1])")
        }
        return result.joined(separator: ";")
    }

    private static func matches(_ value: String, _ pattern: String) -> Bool {
        value.range(of: "\\A(?:\(pattern))\\z", options: .regularExpression) != nil
    }

    private static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private func isAllowedChild(_ name: String, of parent: String?) -> Bool {
        switch parent {
        case nil: return name == "svg"
        case "svg", "g": return name != "svg" && name != "stop"
        case "defs": return Self.gradients.contains(name) || Self.shapes.contains(name) || ["g", "style"].contains(name)
        case "linearGradient", "radialGradient": return name == "stop"
        default: return false
        }
    }

    private func setSize(from values: inout [String: String]) -> MenuBarIconImport.Failure? {
        let viewBox = values["viewBox"].map(Self.numbers) ?? []
        if let rawViewBox = values["viewBox"] {
            guard rawViewBox.utf8.count <= 256, Self.matches(rawViewBox, #"[0-9,. +Ee\s-]+"#),
                  viewBox.count == 4, viewBox[2] > 0, viewBox[3] > 0 else { return .invalidImage }
            guard viewBox.allSatisfy({ abs($0) <= 8192 }), max(viewBox[2], viewBox[3]) <= 32 * min(viewBox[2], viewBox[3]) else { return .sizeLimit }
            values["viewBox"] = viewBox.map { String($0) }.joined(separator: " ")
        }
        let naturalWidth = Self.dimension(values["width"]) ?? (viewBox.count == 4 ? viewBox[2] : 0)
        let naturalHeight = Self.dimension(values["height"]) ?? (viewBox.count == 4 ? viewBox[3] : 0)
        let longest = max(naturalWidth, naturalHeight)
        let shortest = min(naturalWidth, naturalHeight)
        guard shortest > 0 else { return .invalidImage }
        guard shortest >= 1, longest <= 8192, longest <= 32 * shortest else { return .sizeLimit }
        if values["viewBox"] == nil { values["viewBox"] = "0 0 \(naturalWidth) \(naturalHeight)" }
        width = Int((512 * naturalWidth / longest).rounded())
        height = Int((512 * naturalHeight / longest).rounded())
        values["width"] = String(width)
        values["height"] = String(height)
        return nil
    }

    private static func dimension(_ text: String?) -> Double? {
        guard let text, text.utf8.count <= 32, matches(text, #"[0-9. +Ee-]+(?:px)?"#) else { return nil }
        return Double(text.hasSuffix("px") ? String(text.dropLast(2)) : text)
    }

    private static func numbers(in value: String) -> [Double] {
        numericPattern.matches(in: value, range: NSRange(value.startIndex..., in: value)).compactMap { match in
            Range(match.range, in: value).flatMap { Double(value[$0]) }
        }
    }

    private func allowedValue(_ value: String, for key: String) -> Bool {
        switch key {
        case "id": return Self.matches(value, Self.fragmentID)
        case "class":
            return value.utf8.count <= 512 && value.split(whereSeparator: \.isWhitespace).allSatisfy { Self.matches(String($0), Self.identifier) }
        case "style": return true
        case "type": return value == "text/css"
        case "display": return ["none", "inline", "block", "inherit"].contains(value)
        case "visibility": return ["hidden", "visible", "collapse", "inherit"].contains(value)
        case "fill", "stroke", "color", "stop-color":
            if key == "fill" || key == "stroke", value.hasPrefix("url("), value.hasSuffix(")") {
                var url = String(value.dropFirst(4).dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                if let quote = url.first, (quote == "\"" || quote == "'"), url.last == quote {
                    url = String(url.dropFirst().dropLast())
                }
                guard url.hasPrefix("#"), Self.matches(String(url.dropFirst()), Self.fragmentID) else { return false }
                paintReferences.insert(String(url.dropFirst()))
                return true
            }
            return value.range(of: #"\A(?:[A-Za-z]{1,24}|#[0-9A-Fa-f]{3,8}|rgba?\([0-9.,% ]{1,60}\))\z"#, options: .regularExpression) != nil
        case "fill-rule": return ["evenodd", "nonzero"].contains(value)
        case "stroke-linecap": return ["butt", "round", "square"].contains(value)
        case "stroke-linejoin": return ["miter", "round", "bevel"].contains(value)
        case "gradientUnits": return ["userSpaceOnUse", "objectBoundingBox"].contains(value)
        case "spreadMethod": return ["pad", "reflect", "repeat"].contains(value)
        case "version": return ["1.0", "1.1", "2.0"].contains(value)
        case "preserveAspectRatio":
            return value.range(of: #"\A(?:none|x(?:Min|Mid|Max)Y(?:Min|Mid|Max)(?: (?:meet|slice))?)\z"#, options: .regularExpression) != nil
        case "transform", "gradientTransform":
            return value.utf8.count <= 512 && value.range(of: #"\A(?:(?:translate|scale|rotate|skewX|skewY|matrix)\([0-9,. +eE-]+\)[, ]*){1,8}\z"#, options: .regularExpression) != nil
                && Self.numbers(in: value).allSatisfy { abs($0) <= 8192 }
        case "d", "points":
            return value.utf8.count <= 64 * 1024 && value.range(of: #"\A[0-9,. +\t\r\nEeMmZzLlHhVvCcSsQqTtAa-]+\z"#, options: .regularExpression) != nil
                && Self.numbers(in: value).allSatisfy { abs($0) <= 100_000 }
        default:
            return (key == "stroke-dasharray" && value == "none") ||
                (value.utf8.count <= 256 && value.range(of: #"\A[0-9,. +Ee-]+(?:px|%)?\z"#, options: .regularExpression) != nil
                 && Self.numbers(in: value).allSatisfy { abs($0) <= 8192 })
        }
    }
}

enum MenuBarIconImport {
    enum Failure: Error { case invalidImage, unsupportedSVG, sizeLimit, noVisibleShape, cannotSave, cannotRemove }
    enum Prepared: Sendable { case template(CGImage), vector(MenuBarIconSVG) }

    private static let maximumFileBytes = 2 * 1024 * 1024
    private static let maximumDimension = 2048
    private static let outputSize = 80
    private static let visibleSize = 76
    private static let templateFormat = "Tungsten Edge menu bar template 19pt"

    static func prepare(from source: URL) throws -> Prepared {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        do {
            let data = try read(source, limit: maximumFileBytes)
            switch source.pathExtension.lowercased() {
            case "svg": return .vector(try MenuBarIconSVG(sanitizing: data))
            case "png": return .template(try template(fromPNG: data))
            default: throw Failure.invalidImage
            }
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure.invalidImage
        }
    }

    static func save(_ image: CGImage, to destination: URL) throws {
        let data = NSMutableData()
        guard let encoder = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw Failure.cannotSave
        }
        let properties = [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGDescription: templateFormat]] as CFDictionary
        CGImageDestinationAddImage(encoder, image, properties)
        guard CGImageDestinationFinalize(encoder) else { throw Failure.cannotSave }
        do {
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (data as Data).write(to: destination, options: .atomic)
        } catch {
            throw Failure.cannotSave
        }
    }

    static func removeSaved(from url: URL) throws {
        let directory = open(url.deletingLastPathComponent().path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
        guard directory >= 0 else {
            if errno == ENOENT { return }
            throw Failure.cannotRemove
        }
        defer { close(directory) }
        guard unlinkat(directory, url.lastPathComponent, 0) == 0 || errno == ENOENT else { throw Failure.cannotRemove }
    }

    static func loadSaved(from url: URL) throws -> CGImage {
        let (image, source) = try decodePNG(read(url, limit: 64 * 1024), limit: outputSize)
        guard image.width == outputSize, image.height == outputSize else { throw Failure.invalidImage }
        let alpha = try alphaImage(image, backgroundPolicy: .keepAlpha)
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let png = properties?[kCGImagePropertyPNGDictionary] as? [CFString: Any]
        if png?[kCGImagePropertyPNGDescription] as? String == templateFormat { return alpha.image }
        return try normalize(alpha)
    }

    static func template(fromPNG data: Data, renderedSVG: Bool = false) throws -> CGImage {
        guard data.count <= maximumFileBytes else { throw Failure.sizeLimit }
        let (image, _) = try decodePNG(data, limit: maximumDimension)
        return try normalize(alphaImage(image, backgroundPolicy: renderedSVG ? .svg : .opaqueOnly))
    }

    private static func normalize(_ source: (image: CGImage, bounds: CGRect)) throws -> CGImage {
        guard let glyph = source.image.cropping(to: source.bounds) else { throw Failure.invalidImage }
        let scale = CGFloat(visibleSize) / CGFloat(max(glyph.width, glyph.height))
        let size = CGSize(width: CGFloat(glyph.width) * scale, height: CGFloat(glyph.height) * scale)
        guard let context = context(width: outputSize, height: outputSize) else { throw Failure.invalidImage }
        let padding = CGSize(width: (CGFloat(outputSize) - size.width) / 2, height: (CGFloat(outputSize) - size.height) / 2)
        context.interpolationQuality = .high
        context.draw(glyph, in: CGRect(x: padding.width, y: padding.height, width: size.width, height: size.height))
        guard let image = context.makeImage() else { throw Failure.invalidImage }
        return image
    }

    private static func read(_ url: URL, limit: Int) throws -> Data {
        guard url.isFileURL else { throw Failure.invalidImage }
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard descriptor >= 0 else { throw Failure.invalidImage }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size > 0 else { throw Failure.invalidImage }
        guard info.st_size <= limit else { throw Failure.sizeLimit }
        guard let data = try handle.read(upToCount: limit + 1) else { throw Failure.invalidImage }
        guard data.count <= limit else { throw Failure.sizeLimit }
        return data
    }

    private static func decodePNG(_ data: Data, limit: Int) throws -> (CGImage, CGImageSource) {
        let header = Array(data.prefix(24))
        guard header.count == 24, header.prefix(16).elementsEqual([137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82]),
              data.suffix(12).elementsEqual([0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130]) else {
            throw Failure.invalidImage
        }
        let width = header[16..<20].reduce(0) { ($0 << 8) | Int($1) }
        let height = header[20..<24].reduce(0) { ($0 << 8) | Int($1) }
        guard width > 0, height > 0 else { throw Failure.invalidImage }
        guard max(width, height) <= limit, max(width, height) <= 32 * min(width, height) else { throw Failure.sizeLimit }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              CGImageSourceGetType(source) as String? == UTType.png.identifier,
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
              let image = CGImageSourceCreateImageAtIndex(source, 0, options), image.width == width,
              image.height == height else { throw Failure.invalidImage }
        return (image, source)
    }

    private static func context(width: Int, height: Int) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                    | CGBitmapInfo.byteOrder32Big.rawValue)
    }

    private enum BackgroundPolicy { case keepAlpha, opaqueOnly, svg }

    private struct RGB {
        let red: Int
        let green: Int
        let blue: Int

        init(_ pixel: UnsafePointer<UInt8>) {
            red = Int(pixel[0]); green = Int(pixel[1]); blue = Int(pixel[2])
        }

        func distance(from pixel: UnsafePointer<UInt8>) -> Int {
            let alpha = Int(pixel[3])
            return max(abs(Int(pixel[0]) - (red * alpha + 127) / 255),
                       abs(Int(pixel[1]) - (green * alpha + 127) / 255),
                       abs(Int(pixel[2]) - (blue * alpha + 127) / 255))
        }
    }

    private static func edgeBackground(_ pixels: UnsafePointer<UInt8>, width: Int, height: Int) -> RGB? {
        let inset = min(width, height) / 50
        let fractions = stride(from: 3, through: 13, by: 1)
        let edges = [
            fractions.map { inset * width + ($0 * (width - 1) / 16) },
            fractions.map { (height - 1 - inset) * width + ($0 * (width - 1) / 16) },
            fractions.map { ($0 * (height - 1) / 16) * width + inset },
            fractions.map { ($0 * (height - 1) / 16) * width + width - 1 - inset }
        ]
        for edge in edges {
            let midpoint = pixels + edge[edge.count / 2] * 4
            guard midpoint[3] == 255 else { continue }
            let color = RGB(midpoint)
            let matches = edges.allSatisfy { candidates in
                candidates.filter { index in
                    let pixel = pixels + index * 4
                    return pixel[3] >= 250 && color.distance(from: pixel) <= 18
                }.count >= 9
            }
            if matches { return color }
        }
        return nil
    }

    private static func alphaImage(_ source: CGImage, backgroundPolicy: BackgroundPolicy) throws -> (image: CGImage, bounds: CGRect) {
        let width = source.width
        let height = source.height
        guard let context = context(width: width, height: height), let data = context.data else { throw Failure.invalidImage }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        context.clear(rect)
        context.draw(source, in: rect)
        let pixels = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        let hasTransparency = (0..<(width * height)).contains { pixels[$0 * 4 + 3] < 8 }
        let background = backgroundPolicy == .svg || (backgroundPolicy == .opaqueOnly && !hasTransparency)
            ? edgeBackground(pixels, width: width, height: height) : nil
        guard hasTransparency || background != nil else { throw Failure.noVisibleShape }
        var left = width, right = -1, top = height, bottom = -1
        var ink = 0
        for row in 0..<height {
            for column in 0..<width {
                let offset = (row * width + column) * 4
                if let background {
                    let distance = background.distance(from: pixels + offset)
                    pixels[offset + 3] = UInt8(min(255, max(0, distance - 20) * 4))
                }
                let alpha = pixels[offset + 3]
                pixels[offset] = 0
                pixels[offset + 1] = 0
                pixels[offset + 2] = 0
                if alpha >= (background == nil ? 32 : 96) { ink += 1 }
                if alpha >= 8 {
                    left = min(left, column)
                    right = max(right, column)
                    top = min(top, row)
                    bottom = max(bottom, row)
                }
            }
        }
        let area = width * height
        guard ink > 0, background == nil || ((right - left + 1) * (bottom - top + 1) >= max(4, area / 1024) && ink < area * 9 / 10),
              let image = context.makeImage() else { throw Failure.noVisibleShape }
        return (image, CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1))
    }
}
