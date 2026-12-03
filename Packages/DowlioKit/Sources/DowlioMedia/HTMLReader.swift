import Foundation

struct HTMLReader {
    private(set) var media: [ScannedMedia] = []
    private(set) var title: String?
    private(set) var image: URL?
    private(set) var duration: Double?
    private(set) var embeddedJSON: [String] = []
    private(set) var scriptMedia: [URL] = []
    private(set) var frames: [Frame] = []
    private(set) var hasVideoElement = false
    private(set) var redirect: URL?
    private(set) var isDirectoryListing = false
    let html: String
    let base: URL

    init(_ html: String, base: URL) {
        self.html = html
        self.base = base
        var pageTitle: String?
        var openMedia = ScannedMedia.Kind.video
        var players = 0
        var player: Int?
        for tag in Self.tags(in: html) {
            let attributes = tag.attributes
            func link(_ name: String) -> URL? { attributes[name].flatMap { Self.resolve($0, against: base) } }
            switch tag.name {
            case "video", "audio":
                openMedia = tag.name == "audio" ? .audio : .video
                if openMedia == .video { hasVideoElement = true }
                players += 1
                player = players
                if let url = link("src") {
                    add(ScannedMedia(url: url, kind: openMedia, poster: link("poster"), group: player))
                }
                if image == nil { image = link("poster") }
            case "source":
                guard let url = link("src") else { continue }
                let type = attributes["type"]?.lowercased() ?? ""
                add(ScannedMedia(url: url, kind: type.hasPrefix("audio/") ? .audio : type.hasPrefix("video/") ? .video : openMedia, group: player))
            case "/video", "/audio":
                player = nil
            case "a":
                continue
            case "iframe":
                if let url = link("src"), !frames.contains(where: { $0.url == url }) {
                    frames.append(Frame(url: url, width: Self.pixels(attributes["width"]), height: Self.pixels(attributes["height"])))
                }
            case "meta":
                readMeta(attributes, base: base)
            default:
                continue
            }
        }
        let anchors = Self.anchors(in: html)
        for anchor in anchors {
            guard let url = Self.resolve(anchor.href, against: base), let kind = MediaFile.kind(of: url) else { continue }
            let described = anchor.text + " " + url.path
            let height = MediaFile.height(in: described)
            add(ScannedMedia(url: url, kind: kind, group: height == nil ? nil : Self.downloadLinks, height: height, codecs: MediaFile.codecs(in: described)))
        }
        if let range = html.range(of: #"<title[^>]*>([^<]*)</title>"#, options: [.regularExpression, .caseInsensitive]) {
            let inner = html[range].replacingOccurrences(of: #"</?title[^>]*>"#, with: "", options: [.regularExpression, .caseInsensitive])
            pageTitle = Self.decode(inner).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        isDirectoryListing = Self.listsDirectory(titled: pageTitle, html: html, anchors: anchors)
        for block in Self.jsonLD(in: html) { readJSONLD(block, base: base) }
        embeddedJSON = Self.scripts(ofType: "application/json", in: html)
        redirect = Self.refresh(in: html, base: base)
        scriptMedia = ScriptMedia.addresses(in: html, base: base).filter { url in !media.contains { $0.url == url } }
        if title == nil, let pageTitle, !pageTitle.isEmpty { title = pageTitle }
    }

    private static func listsDirectory(titled title: String?, html: String, anchors: [(href: String, text: String)]) -> Bool {
        if title?.firstMatch(of: /^(?:index of|directory listing for)\b/.ignoresCase()) != nil { return true }
        if html.range(of: "powered by h5ai", options: .caseInsensitive) != nil { return true }
        return anchors.contains { anchor in
            ["parent directory", "[to parent directory]", "..", "../"].contains(anchor.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
    }

    private mutating func add(_ found: ScannedMedia) {
        guard !media.contains(where: { $0.url == found.url }) else { return }
        media.append(found)
    }

    private mutating func readMeta(_ attributes: [String: String], base: URL) {
        guard let key = (attributes["property"] ?? attributes["name"] ?? attributes["itemprop"])?.lowercased(),
              let content = attributes["content"] else { return }
        switch key {
        case "og:video", "og:video:url", "og:video:secure_url", "twitter:player:stream":
            if let url = Self.resolve(content, against: base), MediaFile.kind(of: url) != .audio || key.hasPrefix("og:video") {
                add(ScannedMedia(url: url, kind: .video))
            }
        case "og:audio", "og:audio:url", "og:audio:secure_url":
            if let url = Self.resolve(content, against: base) { add(ScannedMedia(url: url, kind: .audio)) }
        case "og:image", "twitter:image":
            if image == nil { image = Self.resolve(content, against: base) }
        case "og:title", "twitter:title":
            if title == nil, !content.isEmpty { title = content }
        case "og:duration", "og:video:duration", "video:duration", "duration":
            if duration == nil { duration = Double(content) ?? Self.isoDuration(content) }
        default:
            break
        }
    }

    private mutating func readJSONLD(_ text: String, base: URL) {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed]) else { return }
        for entry in Self.mediaObjects(in: object) {
            let kind: ScannedMedia.Kind = (entry["@type"] as? String) == "AudioObject" ? .audio : .video
            if let content = entry["contentUrl"] as? String, let url = Self.resolve(content, against: base) {
                add(ScannedMedia(url: url, kind: kind))
            }
            if duration == nil, let text = entry["duration"] as? String { duration = Self.isoDuration(text) }
            if image == nil {
                let thumbnail = (entry["thumbnailUrl"] as? String) ?? (entry["thumbnailUrl"] as? [String])?.first
                image = thumbnail.flatMap { Self.resolve($0, against: base) }
            }
            if title == nil, let name = entry["name"] as? String, !name.isEmpty { title = name }
        }
    }

    private static func mediaObjects(in object: Any) -> [[String: Any]] {
        if let list = object as? [Any] { return list.flatMap(mediaObjects) }
        guard let entry = object as? [String: Any] else { return [] }
        let type = entry["@type"] as? String
        let own = type == "VideoObject" || type == "AudioObject" ? [entry] : []
        return own + entry.values.flatMap { value in value is [Any] || value is [String: Any] ? mediaObjects(in: value) : [] }
    }

    struct PlayForm {
        var url: URL
        var fields: [(name: String, value: String)]

        var body: Data {
            var allowed = CharacterSet.urlQueryAllowed
            allowed.remove(charactersIn: "&=+")
            let pairs = fields.map { field in
                [field.name, field.value].map { $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0 }.joined(separator: "=")
            }
            return Data(pairs.joined(separator: "&").utf8)
        }
    }

    /// A player that shows only a press-to-play button, posting a form of hidden fields back to
    /// its own page, which answers with the real player.
    var playForm: PlayForm? {
        guard media.isEmpty, scriptMedia.isEmpty, frames.isEmpty, !hasVideoElement else { return nil }
        let forms = html.matches(of: /(?is)<form\b([^>]*)>(.*?)<\/form\s*>/)
        guard forms.count == 1, let form = forms.first,
              let opening = Self.tags(in: "<form" + form.output.1 + ">", named: ["form"]).first,
              opening.attributes["method"]?.lowercased() == "post" else { return nil }
        let action = opening.attributes["action"].flatMap { $0.isEmpty ? nil : $0 }
        guard let target = action.map({ Self.resolve($0, against: base) }) ?? base, Self.samePage(target, base) else { return nil }
        let inner = String(form.output.2)
        guard inner.range(of: #"<(textarea|select)\b"#, options: [.regularExpression, .caseInsensitive]) == nil else { return nil }
        let inputs = Self.tags(in: inner, named: ["input"])
        guard !inputs.isEmpty, inputs.allSatisfy({ $0.attributes["type"]?.lowercased() == "hidden" }) else { return nil }
        return PlayForm(url: target, fields: inputs.compactMap { input in
            input.attributes["name"].map { ($0, input.attributes["value"] ?? "") }
        })
    }

    private static func samePage(_ one: URL, _ other: URL) -> Bool {
        func withoutFragment(_ url: URL) -> String {
            var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
            parts?.fragment = nil
            return parts?.string ?? url.absoluteString
        }
        return withoutFragment(one) == withoutFragment(other)
    }

    func playerFrames(recognisedBy readers: [any SiteReader]) -> [Frame] {
        func post(_ url: URL) -> String? {
            readers.first { $0.recognises(url) }.flatMap { reader in reader.post(in: url).map { "\(reader.name) \($0)" } }
        }
        let usable = frames.filter { !AdSites.hosts($0.url) }
        var recognised: [Frame] = []
        var seen = Set([post(base)].compactMap { $0 })
        for frame in usable.filter({ frame in readers.contains { $0.recognises(frame.url) } }) + readers.flatMap({ $0.embeds(in: html) }).map({ Frame(url: $0) }) {
            guard !recognised.contains(where: { $0.url == frame.url }), seen.insert(post(frame.url) ?? frame.url.absoluteString).inserted else { continue }
            recognised.append(frame)
        }
        guard recognised.isEmpty, !hasVideoElement else { return recognised }
        let players = usable.filter(\.canHoldAPlayer)
        if players.count == 1 { return players }
        let landscape = players.filter(\.isLandscape)
        return landscape.count == 1 ? landscape : []
    }

    struct Frame {
        static let smallestPlayer = (width: 300, height: 150)

        var url: URL
        var width: Int?
        var height: Int?

        var canHoldAPlayer: Bool {
            (width ?? Self.smallestPlayer.width) >= Self.smallestPlayer.width && (height ?? Self.smallestPlayer.height) >= Self.smallestPlayer.height
        }

        var isLandscape: Bool {
            guard let width, let height, height > 0 else { return false }
            return Double(width) / Double(height) >= 1.3
        }
    }

    private static func pixels(_ value: String?) -> Int? {
        guard let value, let match = value.firstMatch(of: /^\s*(\d+)(px)?\s*$/) else { return nil }
        return Int(match.1)
    }

    struct Tag {
        var name: String
        var attributes: [String: String]
    }

    static func tags(in html: String, named names: [String] = ["/?video", "/?audio", "meta", "source", "a", "iframe"]) -> [Tag] {
        let pattern = try! NSRegularExpression(pattern: #"<("# + names.joined(separator: "|") + #")(?![-\w])([^>]*)>"#, options: [.caseInsensitive])
        let attribute = try! NSRegularExpression(pattern: #"([A-Za-z_:][-\w:.]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))"#)
        let text = html as NSString
        return pattern.matches(in: html, range: NSRange(location: 0, length: text.length)).map { match in
            let name = text.substring(with: match.range(at: 1)).lowercased()
            let body = text.substring(with: match.range(at: 2))
            let inner = body as NSString
            var attributes: [String: String] = [:]
            for found in attribute.matches(in: body, range: NSRange(location: 0, length: inner.length)) {
                let key = inner.substring(with: found.range(at: 1)).lowercased()
                let value = (2...4).lazy.map { found.range(at: $0) }.first { $0.location != NSNotFound }.map(inner.substring(with:)) ?? ""
                if attributes[key] == nil { attributes[key] = decode(value) }
            }
            return Tag(name: name, attributes: attributes)
        }
    }

    static let downloadLinks = 1_000_000

    static func anchors(in html: String) -> [(href: String, text: String)] {
        let pattern = try! NSRegularExpression(pattern: #"<a\b([^>]*)>(.*?)</a>"#, options: [.caseInsensitive, .dotMatchesLineSeparators])
        let text = html as NSString
        return pattern.matches(in: html, range: NSRange(location: 0, length: text.length)).compactMap { match in
            let attributes = tags(in: "<a" + text.substring(with: match.range(at: 1)) + ">").first?.attributes ?? [:]
            guard let href = attributes["href"] else { return nil }
            let inner = text.substring(with: match.range(at: 2)).replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
            return (href, decode(inner))
        }
    }

    static func jsonLD(in html: String) -> [String] {
        scripts(ofType: "application/ld+json", in: html)
    }

    static func scripts(ofType type: String, in html: String) -> [String] {
        let pattern = try! NSRegularExpression(
            pattern: #"<script[^>]*type\s*=\s*["']"# + NSRegularExpression.escapedPattern(for: type) + #"["'][^>]*>(.*?)</script>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        )
        let text = html as NSString
        return pattern.matches(in: html, range: NSRange(location: 0, length: text.length)).map { text.substring(with: $0.range(at: 1)) }
    }

    private static let longestRefreshWait = 5.0

    private static func refresh(in html: String, base: URL) -> URL? {
        let shown = html.replacingOccurrences(of: #"(?s)<noscript\b.*?</noscript\s*>"#, with: "", options: [.regularExpression, .caseInsensitive])
        return tags(in: shown, named: ["meta"]).lazy
            .filter { $0.attributes["http-equiv"]?.lowercased() == "refresh" }
            .compactMap { $0.attributes["content"].flatMap(refreshTarget(in:)).flatMap { resolve($0, against: base) } }
            .first
    }

    static func refreshTarget(in content: String) -> String? {
        guard let separator = content.firstIndex(where: { $0 == ";" || $0 == "," }),
              let wait = Double(content[..<separator].trimmingCharacters(in: .whitespacesAndNewlines)), wait <= longestRefreshWait
        else { return nil }
        var target = content[content.index(after: separator)...].trimmingCharacters(in: .whitespacesAndNewlines)
        if let named = target.firstMatch(of: /^(?i)url\s*=\s*/) { target = String(target[named.range.upperBound...]) }
        if let quote = target.first, quote == "'" || quote == "\"" {
            target = String(target.dropFirst().prefix { $0 != quote })
        }
        return target.isEmpty ? nil : target
    }

    static func resolve(_ value: String, against base: URL) -> URL? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed, relativeTo: base)?.absoluteURL,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        return url
    }

    static func decode(_ text: String) -> String {
        let named = text.replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&nbsp;", with: " ")
        return numbered(named).replacingOccurrences(of: "&amp;", with: "&")
    }

    private static let numberedEntity = try! NSRegularExpression(pattern: #"&#(x[0-9a-fA-F]{1,6}|[0-9]{1,7});"#)

    private static func numbered(_ text: String) -> String {
        guard text.contains("&#") else { return text }
        let ns = text as NSString
        var result = ""
        var last = 0
        for match in numberedEntity.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            result += ns.substring(with: NSRange(location: last, length: match.range.location - last))
            let body = ns.substring(with: match.range(at: 1))
            let value = body.hasPrefix("x") ? UInt32(body.dropFirst(), radix: 16) : UInt32(body)
            result += value.flatMap(Unicode.Scalar.init).map { String(Character($0)) } ?? ns.substring(with: match.range)
            last = match.range.location + match.range.length
        }
        return result + ns.substring(from: last)
    }

    static func isoDuration(_ text: String) -> Double? {
        let pattern = try! NSRegularExpression(pattern: #"^P(?:T(?:(\d+(?:\.\d+)?)H)?(?:(\d+(?:\.\d+)?)M)?(?:(\d+(?:\.\d+)?)S)?)$"#)
        let ns = text as NSString
        guard let match = pattern.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let parts = (1...3).map { match.range(at: $0).location == NSNotFound ? 0 : Double(ns.substring(with: match.range(at: $0))) ?? 0 }
        let seconds = parts[0] * 3600 + parts[1] * 60 + parts[2]
        return seconds > 0 ? seconds : nil
    }
}
