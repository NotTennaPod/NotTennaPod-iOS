import Foundation
import Testing
@testable import NotTennaPodCore

/// A file served without an entity tag resumes as AntennaPod resumes it (`If-Range: <Last-Modified>`), but only when the
/// date is strong by RFC 9110 §8.8.2.2: the same response's `Date` at least a minute later. A date that may be weak, or a
/// resource that changed, never has bytes appended to an earlier prefix.
@Suite struct MediaDownloadDateIdentityTests {
    private static let modified = "Fri, 11 Sep 2026 00:00:00 GMT"
    private static let later = "Sat, 12 Sep 2026 00:00:00 GMT"

    private func destination() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DownloadDateIdentity-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root.appendingPathComponent("episode")
    }

    /// The first, full response gives its bytes a date identity; the next attempt sends that date and appends the rest.
    @Test func aStrongDateIdentifiesTheBytesAndTheNextAttemptResumesWithIt() async throws {
        let server = try await LoopbackHTTPServer.start { request in
            if request.headers["range"] == "bytes=3-", request.headers["if-range"] == Self.modified {
                return .init(status: 206, headers: ["Content-Range": "bytes 3-5/6", "Last-Modified": Self.modified, "Date": Self.later],
                             body: Data("def".utf8))
            }
            return .init(headers: ["Last-Modified": Self.modified, "Date": Self.later], body: Data("abcdef".utf8))
        }
        defer { server.stop() }
        let file = try destination()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let first = try await MediaDownloadTransfer().download(.init(source: server.url.absoluteString, destination: file))
        let identity = try #require(first.representation, "a strong date identifies the bytes")
        #expect(identity == .init(resource: server.url, entityTag: "", total: 6, lastModified: Self.modified))
        // The attempt ended after three bytes.
        try Data("abc".utf8).write(to: file)
        let second = try await MediaDownloadTransfer().download(.init(source: server.url.absoluteString, destination: file,
                                                                      representation: identity))
        #expect(try Data(contentsOf: file) == Data("abcdef".utf8))
        #expect(second.size == 6)
        #expect(server.requests.map { $0.headers["range"] } == [nil, "bytes=3-"])
        #expect(server.requests.map { $0.headers["if-range"] } == [nil, Self.modified])
    }

    /// No identity without a credible clock: no `Date`, one too close to the date, one before it, or a date in an
    /// obsolete format. The next attempt then starts again from the first byte.
    @Test(arguments: [nil, "Fri, 11 Sep 2026 00:00:59 GMT", "Thu, 10 Sep 2026 00:00:00 GMT", "Saturday, 12-Sep-26 00:00:00 GMT"])
    func aDateThatMayBeWeakIdentifiesNothing(date: String?) async throws {
        let server = try await LoopbackHTTPServer.start { _ in
            var headers = ["Last-Modified": Self.modified]
            if let date { headers["Date"] = date }
            return .init(headers: headers, body: Data("abcdef".utf8))
        }
        defer { server.stop() }
        let file = try destination()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let first = try await MediaDownloadTransfer().download(.init(source: server.url.absoluteString, destination: file))
        #expect(first.representation == nil)
        try Data("abc".utf8).write(to: file)
        _ = try await MediaDownloadTransfer().download(.init(source: server.url.absoluteString, destination: file,
                                                             representation: first.representation))
        #expect(server.requests.map { $0.headers["range"] } == [nil, nil])
        #expect(try Data(contentsOf: file) == Data("abcdef".utf8))
    }

    /// The resource changed: its 206 names another date, so the prefix is never extended with it; the whole new file is
    /// asked for and replaces the prefix.
    @Test func aChangedDateRestartsWithoutAppending() async throws {
        let server = try await LoopbackHTTPServer.start { request in
            if request.headers["range"] != nil {
                return .init(status: 206, headers: ["Content-Range": "bytes 3-5/6", "Last-Modified": Self.later], body: Data("XYZ".utf8))
            }
            return .init(headers: ["Last-Modified": Self.later, "Date": "Sun, 13 Sep 2026 00:00:00 GMT"], body: Data("UVWXYZ".utf8))
        }
        defer { server.stop() }
        let file = try destination()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        try Data("abc".utf8).write(to: file)
        let result = try await MediaDownloadTransfer().download(.init(source: server.url.absoluteString, destination: file,
            representation: .init(resource: server.url, entityTag: "", total: 6, lastModified: Self.modified)))
        #expect(try Data(contentsOf: file) == Data("UVWXYZ".utf8))
        #expect(result.representation == .init(resource: server.url, entityTag: "", total: 6, lastModified: Self.later))
        #expect(server.requests.map { $0.headers["range"] } == ["bytes=3-", nil])
        #expect(server.requests.map { $0.headers["if-range"] } == [Self.modified, nil])
    }

    /// An entity tag stays the identity when the response has one; an identity names exactly one validator.
    @Test func anEntityTagWinsAndAnIdentityHasOneValidator() {
        let url = URL(string: "https://media.example/a.mp3")!
        #expect(MediaDownloadRepresentation.of(resource: url, entityTag: "\"v1\"", lastModified: Self.modified, date: Self.later, total: 6)
                == .init(resource: url, entityTag: "\"v1\"", total: 6))
        #expect(MediaDownloadRepresentation.of(resource: url, entityTag: "W/\"v1\"", lastModified: Self.modified, date: Self.later, total: 6)
                == .init(resource: url, entityTag: "", total: 6, lastModified: Self.modified))
        #expect(!MediaDownloadRepresentation(resource: url, entityTag: "\"v1\"", lastModified: Self.modified).isValid)
        #expect(!MediaDownloadRepresentation(resource: url, entityTag: "", lastModified: nil).isValid)
        #expect(!MediaDownloadRepresentation(resource: url, entityTag: "", lastModified: "yesterday").isValid)
    }
}
