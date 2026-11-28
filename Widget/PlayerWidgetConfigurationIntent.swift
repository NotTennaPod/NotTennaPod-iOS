import AppIntents
import WidgetKit
#if !WIDGET_EXTENSION
import NotTennaPodCore
#endif

// The player widget's settings. Its type name, its parameters' names and types are saved-data identifiers: the system
// keeps each configured widget's settings under them (AGENTS.md). Compiled into the widget extension and, so a
// rename fails a test there, into the view tests.

/// "Widget settings" (`WidgetConfigActivity`), in Android's order and with its defaults.
struct PlayerWidgetConfigurationIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "widget_settings"
    @Parameter(title: "widget_opacity", default: 100, controlStyle: .slider, inclusiveRange: (0, 100))
    var opacity: Double
    @Parameter(title: "playback_speed", default: false) var playbackSpeed: Bool
    @Parameter(title: "rewind_label", default: false) var rewind: Bool
    @Parameter(title: "fast_forward_label", default: false) var fastForward: Bool
    @Parameter(title: "skip_episode_label", default: false) var skip: Bool
    @Parameter(title: "cover_as_background", default: false) var coverAsBackground: Bool

    init() {}

    /// Android's order. iOS cannot grey out a row (`WidgetConfigActivity.java:131-137`); with a conditional summary
    /// the Simulator's settings sheet dropped the last row, so Opacity stays visible and, as on Android, the
    /// background is opaque while Cover as background is on (`PlayerWidgetConfiguration.backgroundAlpha`).
    static var parameterSummary: some ParameterSummary {
        Summary {
            \.$opacity
            \.$playbackSpeed
            \.$rewind
            \.$fastForward
            \.$skip
            \.$coverAsBackground
        }
    }

    var settings: PlayerWidgetConfiguration {
        .init(opacity: opacity, playbackSpeed: playbackSpeed, rewind: rewind, fastForward: fastForward, skip: skip,
              coverAsBackground: coverAsBackground)
    }
}
