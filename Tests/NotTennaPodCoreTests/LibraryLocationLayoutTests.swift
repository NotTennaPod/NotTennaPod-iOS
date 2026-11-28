import Foundation
import Testing
@testable import NotTennaPodCore

/// Where a library's files are (PROTOCOL §15.4), named once by `LibraryLocation`: the on-disk layout is saved data,
/// and the owned-path rewrite, the Keep's moves and background transfers' routing all use these folders.
@Suite struct LibraryLocationLayoutTests {
    private let root = URL(fileURLWithPath: "/tmp/LayoutRoot", isDirectory: true)
    private let id = "0b5a3c1e-7c43-4a5e-9d1f-2b9a0e7f6c11"

    @Test func everyLibraryKeepsItsHistoricalFolders() {
        let standalone = LibraryLocation(root: root, reference: .standalone)
        #expect(standalone.media.path == "/tmp/LayoutRoot/media" && standalone.streamingCache.path == "/tmp/LayoutRoot/streaming-cache")
        #expect(standalone.database.path == "/tmp/LayoutRoot/library.sqlite" && standalone.syncDatabase == nil && standalone.staging == nil)
        let server = LibraryLocation(root: root, reference: .server(id))
        let folder = "/tmp/LayoutRoot/Server Libraries/\(id)"
        #expect(server.media.path == folder + "/media" && server.streamingCache.path == folder + "/streaming-cache")
        #expect(server.syncDatabase?.path == folder + "/sync.sqlite" && server.staging?.path == folder + "/staging")
        let previous = PreviousLibraryLocation(root: root, id: id)
        #expect(previous.media.path == "/tmp/LayoutRoot/Previous Libraries/\(id)/media")
        #expect(previous.streamingCache.path == "/tmp/LayoutRoot/Previous Libraries/\(id)/streaming-cache")
        // Owned paths are rewritten under exactly that `media/`.
        #expect(LibraryOwnedPaths.resolve("/old/media/a.mp3", writtenUnder: "/old", current: "/new") == "/new/media/a.mp3")
        #expect(LibraryOwnedPaths.resolve("/old/other/a.mp3", writtenUnder: "/old", current: "/new") == "/old/other/a.mp3")
    }

    @Test func onlyAServerLibraryThatIsNotConvertedSyncsWithTheServer() {
        #expect(!LibraryLocation(root: root, reference: .standalone).syncsWithServer)
        #expect(LibraryLocation(root: root, reference: .server(id)).syncsWithServer)
        let files = LibraryLocation.ConvertedFiles(database: root.appendingPathComponent("library.sqlite"),
                                                   media: root.appendingPathComponent("media"), streamingCache: root.appendingPathComponent("streaming-cache"))
        let converted = LibraryLocation(root: root, convertedLibrary: id, files: files)
        #expect(converted.reference == .server(id) && !converted.syncsWithServer)
    }
}
