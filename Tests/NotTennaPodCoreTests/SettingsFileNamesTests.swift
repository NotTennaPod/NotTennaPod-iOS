import Foundation
import Testing
@testable import NotTennaPodCore

/// The settings files a Keep at logout moves between libraries are named once, by their stores, and the app and the
/// Keep open them by those names. The names are saved-data identifiers: a renamed file loses the person's settings.
@Suite struct SettingsFileNamesTests {
    @Test func theStoresKeepTheirFilesHistoricalNames() {
        #expect(QueueInteractionPreferenceStore.fileName == "queue-interaction.json")
        #expect(ShownotesScrollStore.fileName == "shownotes-scroll.json")
        #expect(PlaybackSpeedPreferenceStore.fileName == "playback-speed-preferences.json")
        #expect(DownloadPreferenceStore.fileName == "download-preferences.json")
        #expect(LibraryLocation.accountPoliciesName == "account-policies.json")
        #expect(LibraryLocation.playbackLibraryName == "playback-library.json")
    }
}
