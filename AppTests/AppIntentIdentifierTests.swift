import AppIntents
import Testing
@testable import NotTennaPod

/// The App Intents identifiers that configured widgets, the Control Center control and saved Shortcuts refer to
/// (AGENTS.md): each intent's persistent identifier, its parameters' names and types, and the stored raw values of
/// `AntennaPodPage`. The system keeps a person's widget settings and shortcuts under these; a plain rename loses them.
/// Read from the compiled declarations (the widget extension's configuration intent is compiled into this target).
@MainActor @Suite struct AppIntentIdentifierTests {
    /// The stored parameters of an intent: each `@Parameter`'s name and value type, in declaration order.
    private func parameters(_ intent: some AppIntent) -> [String] {
        Mirror(reflecting: intent).children.map { "\($0.label ?? "?"): \(type(of: $0.value))" }
    }

    @Test func theEntryIntentsKeepTheirIdentifiersParametersAndPages() {
        #expect(OpenPageIntent.persistentIdentifier == "OpenPageIntent")
        #expect(parameters(OpenPageIntent()) == ["_page: IntentParameter<AntennaPodPage>"])
        #expect(SearchLibraryIntent.persistentIdentifier == "SearchLibraryIntent")
        #expect(parameters(SearchLibraryIntent()) == ["_query: IntentParameter<String>"])
        #expect(String(describing: AntennaPodPage.self) == "AntennaPodPage")
        #expect(AntennaPodPage.allCases.map(\.rawValue) == ["QUEUE", "EPISODES", "DOWNLOADS", "SUBSCRIPTIONS", "HISTORY"])
    }

    @Test func theWidgetAndControlIntentsKeepTheirIdentifiersAndParameters() {
        #expect(PlayerWidgetPlayPauseIntent.persistentIdentifier == "PlayerWidgetPlayPauseIntent")
        #expect(parameters(PlayerWidgetPlayPauseIntent()) == ["_play: IntentParameter<Optional<Bool>>"])
        #expect(PlayerWidgetRewindIntent.persistentIdentifier == "PlayerWidgetRewindIntent")
        #expect(PlayerWidgetFastForwardIntent.persistentIdentifier == "PlayerWidgetFastForwardIntent")
        #expect(PlayerWidgetSkipIntent.persistentIdentifier == "PlayerWidgetSkipIntent")
        for intent in [parameters(PlayerWidgetRewindIntent()), parameters(PlayerWidgetFastForwardIntent()), parameters(PlayerWidgetSkipIntent())] {
            #expect(intent.isEmpty)
        }
        #expect(PlayerControlToggleIntent.persistentIdentifier == "PlayerControlToggleIntent")
        #expect(parameters(PlayerControlToggleIntent()) == ["_value: IntentParameter<Bool>"])
    }

    @Test func theWidgetSettingsKeepTheirIdentifierAndParameters() {
        #expect(PlayerWidgetConfigurationIntent.persistentIdentifier == "PlayerWidgetConfigurationIntent")
        #expect(parameters(PlayerWidgetConfigurationIntent()) == [
            "_opacity: IntentParameter<Double>", "_playbackSpeed: IntentParameter<Bool>", "_rewind: IntentParameter<Bool>",
            "_fastForward: IntentParameter<Bool>", "_skip: IntentParameter<Bool>", "_coverAsBackground: IntentParameter<Bool>"
        ])
    }
}
