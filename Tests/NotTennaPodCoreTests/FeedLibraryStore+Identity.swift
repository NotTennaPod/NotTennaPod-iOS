@testable import NotTennaPodCore

extension FeedLibraryStore {
    /// The library's identity row as it is now, read through the store's own connection (tests; the app reads the
    /// identity a library had when it opened, `identityAtOpen`, or a closed library's through `LibraryDatabaseInspection`).
    func libraryIdentity() throws -> LibraryIdentity {
        guard let identity = try database.libraryIdentity() else { throw FeedLibraryError.corruptRecord }
        return identity
    }
}
