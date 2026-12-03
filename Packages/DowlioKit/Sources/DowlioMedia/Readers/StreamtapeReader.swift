import Foundation

public struct StreamtapeReader: SiteReader {
    public static let knownHosts: Set<String> = [
        "streamtape.com", "streamtape.to", "streamtape.net", "streamtape.xyz", "streamtape.cc", "streamtape.site",
        "strtape.cloud", "strtape.tech", "strtpe.link", "streamta.pe", "shavetape.cash", "tapewithadblock.org",
    ]

    public let name = "Streamtape"
    private let hosts: Set<String>
    private let embedAddress: NSRegularExpression

    public init(hosts: Set<String> = knownHosts) {
        self.hosts = hosts
        let names = hosts.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        embedAddress = try! NSRegularExpression(pattern: #"((?:https?:)?//(?:www\.)?(?:\#(names))(?::\d+)?/e/[A-Za-z0-9]{6,})"#)
    }

    public func recognises(_ page: URL) -> Bool {
        page.isOn(hosts) && post(in: page) != nil
    }

    public func post(in page: URL) -> String? {
        let parts = Array(page.pathComponents.dropFirst())
        guard parts.count >= 2, ["e", "v"].contains(parts[0]) else { return nil }
        let id = parts[1]
        return id.count >= 6 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } ? id : nil
    }

    public func embeds(in html: String) -> [URL] {
        EmbedAddresses.found(embedAddress, in: html) { address in
            URL(string: address.hasPrefix("//") ? "https:" + address : address)
        }
    }

    public func read(_ page: SitePage) async throws -> [SiteVideo] {
        let html = try await page.loadedHTML()
        guard let written = Self.writtenLink(in: html), let file = Self.file(from: written, on: page.url) else { return [] }
        let reading = HTMLReader(html, base: page.url)
        return [SiteVideo(
            label: reading.title, thumbnail: reading.image,
            versions: [Version(source: .file(file), contentType: "video/mp4", referrer: page.url)]
        )]
    }

    private static let playerElements = ["botlink", "robotlink"]

    static func writtenLink(in html: String) -> String? {
        for element in playerElements {
            let assignment = #"getElementById\(\s*['"]\#(element)['"]\s*\)\.innerHTML\s*=\s*([^;\n]+)"#
            let values = html.matches(of: try! Regex(assignment)).compactMap { match in
                (match.output[1].substring).flatMap { evaluated(String($0)) }
            }
            if let last = values.last { return last }
        }
        return nil
    }

    static func evaluated(_ expression: String) -> String? {
        let piece = /\(\s*(?:'([^']*)'|"([^"]*)")\s*\)((?:\.substring\(\s*\d+\s*(?:,\s*\d+\s*)?\))*)|'([^']*)'|"([^"]*)"/
        var text = ""
        var rest = expression[...]
        while true {
            rest = rest.drop { $0.isWhitespace || $0 == "+" }
            guard !rest.isEmpty else { return text.isEmpty ? nil : text }
            guard let match = rest.prefixMatch(of: piece) else { return nil }
            if let quoted = match.output.1 ?? match.output.2 {
                text += cut(String(quoted), by: String(match.output.3 ?? ""))
            } else {
                text += String(match.output.4 ?? match.output.5 ?? "")
            }
            rest = rest[match.range.upperBound...]
        }
    }

    private static func cut(_ text: String, by calls: String) -> String {
        var cut = Array(text)
        for call in calls.matches(of: /\.substring\(\s*(\d+)\s*(?:,\s*(\d+)\s*)?\)/) {
            let start = min(Int(call.output.1) ?? 0, cut.count)
            let end = call.output.2.flatMap { Int($0) }.map { min(max($0, start), cut.count) } ?? cut.count
            cut = Array(cut[start..<end])
        }
        return String(cut)
    }

    private static func file(from written: String, on page: URL) -> URL? {
        let address = written.hasPrefix("//") ? "\(page.scheme ?? "https"):\(written)" : written
        guard var parts = URLComponents(string: address), parts.host != nil, parts.path.hasSuffix("/get_video") else { return nil }
        var items = parts.queryItems ?? []
        if !items.contains(where: { $0.name == "stream" }) { items.append(URLQueryItem(name: "stream", value: "1")) }
        parts.queryItems = items
        return parts.url
    }
}
