import Testing
@testable import NotTennaPodCore

/// The widget's and the share extension's saved-data identifiers: a person's widgets and Control Center control are
/// found by their kinds, the app and the widget share the App Group, and links the widget drew (kept in delivered
/// timelines) and the share sheet's handoff open the app by their schemes. A rename leaves them behind.
@Suite struct ExtensionIdentifierTests {
    @Test func theWidgetKindsAppGroupAndSchemesKeepTheirValues() {
        #expect(PlayerWidget.kind == "org.nottennapod.app.player-widget")
        #expect(PlayerWidget.controlKind == "org.nottennapod.app.player-control")
        #expect(PlayerWidget.appGroup == "group.org.nottennapod.app")
        #expect(PlayerWidgetLink.scheme == "nottennapod-widget")
        #expect(PlayerWidgetLink.player.absoluteString == "nottennapod-widget://player")
        #expect(PlayerWidgetLink.speed.absoluteString == "nottennapod-widget://speed")
        #expect(ShareHandoff.scheme == "nottennapod-share")
    }
}
