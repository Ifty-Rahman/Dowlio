import DowlioCore
import DowlioEngine
import DowlioMedia
import DowlioTestSupport
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1)))
struct FileHostReaderTests {
    private static let embed = "/e/pj07qYreMqsrawZ/"

    private func site() async throws -> ReaderSite {
        let site = try await ReaderSite { _ in StreamtapeReader(hosts: ["127.0.0.1"]) }
        let address = site.url("/")
        try site.serve(fixture: "streamtape-embed.html", at: Self.embed, replacing: [
            "{{server}}": String(address.absoluteString.dropLast()), "{{host}}": "\(site.host):\(address.port!)",
        ])
        site.site.serve(video: 4_000_000, at: "/get_video")
        return site
    }

    private func gate(action: String = "") -> String {
        """
        <title>Play</title>
        <div id="play-button">Press to play</div>
        <form method="post" \(action.isEmpty ? "" : #"action="\#(action)""#) id="form-button-click">
            <input type="hidden" value="" name="play" class="input-button-click">
        </form>
        """
    }

    @Test func anEmbedPageGivesTheFileItsPlayerScriptWritesNotTheDecoys() async throws {
        let site = try await site()

        let candidates = try await site.candidates(Self.embed)

        let video = try #require(candidates.first)
        #expect(candidates.count == 1)
        #expect(video.label == "Harbour at dawn (sample clip)")
        #expect(video.thumbnail == site.url("/thumbs/harbour.jpg"))
        let version = try #require(video.versions.first { !$0.isAudio })
        let query = URLComponents(url: version.source.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(version.source.url.path == "/get_video")
        #expect(query.first { $0.name == "token" }?.value == "LIZ9RRQYHlHs")
        #expect(query.first { $0.name == "stream" }?.value == "1")
        #expect(version.referrer == site.url(Self.embed))
    }

    @Test func aPageThatFramesTheEmbedFindsItsFile() async throws {
        let site = try await site()
        site.site.serve(html: #"<title>Harbour</title><iframe src="\#(Self.embed)" width="640" height="360"></iframe>"#, at: "/watch/harbour")

        let candidates = try await site.candidates("/watch/harbour")

        #expect(candidates.flatMap(\.versions).contains { $0.source.url.path == "/get_video" })
    }

    @Test func aPressToPlayFrameIsSubmittedOnceAndTheEmbedItShowsIsRead() async throws {
        let site = try await site()
        site.site.serve(html: #"<title>Harbour</title><iframe src="/player?video=7" width="640" height="360"></iframe>"#, at: "/watch/harbour")
        site.site.server.serve(TestServer.File(
            data: Data(gate().utf8), headers: ["Content-Type": "text/html; charset=utf-8"],
            answerToPost: Data(#"<iframe src="\#(Self.embed)" width="100%" height="100%"></iframe>"#.utf8)
        ), at: "/player")

        let candidates = try await site.candidates("/watch/harbour")

        #expect(candidates.flatMap(\.versions).contains { $0.source.url.path == "/get_video" })
        let posts = site.site.server.requests.filter { $0.method == "POST" }
        #expect(posts.map(\.path) == ["/player?video=7"])
        #expect(posts.first.map { String(decoding: $0.body, as: UTF8.self) } == "play=")
    }

    @Test func aHiddenFormThatPostsSomewhereElseIsNeverSent() async throws {
        let site = try await site()
        site.site.serve(html: #"<title>Harbour</title><iframe src="/player?video=7" width="640" height="360"></iframe>"#, at: "/watch/harbour")
        site.site.server.serve(TestServer.File(
            data: Data(gate(action: "/account/sign-out").utf8), headers: ["Content-Type": "text/html; charset=utf-8"],
            answerToPost: Data(#"<iframe src="\#(Self.embed)"></iframe>"#.utf8)
        ), at: "/player")

        _ = try await site.site.analyze("/watch/harbour")

        #expect(!site.site.server.requests.contains { $0.method == "POST" })
    }

    @Test func theSameVideoFramedAndNamedAgainOnThePageIsReadOnce() async throws {
        let site = try await site()
        let again = "//\(site.host):\(site.url("/").port!)/e/pj07qYreMqsrawZ"
        site.site.serve(html: #"<title>Harbour</title><iframe src="\#(Self.embed)" width="640" height="360"></iframe><a href="\#(again)">Embed</a>"#, at: "/watch/harbour")

        let candidates = try await site.candidates("/watch/harbour")

        #expect(candidates.count == 1)
        #expect(site.site.server.requests.filter { $0.path.hasPrefix("/e/") }.count == 1)
    }

    @Test func theOneLandscapeFrameBesideSquareAdSlotsIsReadAsThePlayer() async throws {
        let site = try await site()
        site.site.serve(html: """
            <title>Harbour</title>
            <iframe src="/player?video=7" width="640" height="360"></iframe>
            <iframe src="/slots/320.html" width="320" height="320"></iframe>
            """, at: "/watch/harbour")
        site.site.serve(html: #"<title>Player</title><iframe src="\#(Self.embed)"></iframe>"#, at: "/player")
        site.site.serve(html: "<title>Ad</title>", at: "/slots/320.html")

        let candidates = try await site.candidates("/watch/harbour")

        #expect(candidates.flatMap(\.versions).contains { $0.source.url.path == "/get_video" })
        #expect(!site.site.server.requests.contains { $0.path.hasPrefix("/slots/") })
    }

    @Test func aSentPageWhoseBrowserMediaComesToNothingStillReadsItsPlayerFrame() async throws {
        let site = try await site()
        site.site.serve(html: #"<title>Harbour</title><iframe src="/player?video=7" width="640" height="360"></iframe>"#, at: "/watch/harbour")
        site.site.serve(html: #"<title>Player</title><iframe src="\#(Self.embed)"></iframe>"#, at: "/player")
        let gone = site.url("/media/gone.mp4")

        let candidates = try await site.candidates("/watch/harbour") {
            $0.throughDowlioConnect = true
            $0.scan = [ScannedMedia(url: gone, kind: .video)]
        }

        #expect(candidates.flatMap(\.versions).contains { $0.source.url.path == "/get_video" })
    }
}
