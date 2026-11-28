import UIKit
import Testing
@testable import NotTennaPod
@testable import NotTennaPodCore

@MainActor @Suite(.serialized)
struct DownloadsSwipeViewTests {
    private func find<T: UIView>(_ id: String, _ view: UIView) -> T? {
        if view.accessibilityIdentifier == id, let result = view as? T { return result }
        for child in view.subviews { if let result: T = find(id, child) { return result } }; return nil
    }
    private func wait(_ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(8)
        while !condition(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition())
    }
    /// The swipe settings of the screen whose Downloads value is in `root`'s download settings file.
    private func store(_ root: URL, downloads: String = "download-preferences.json") throws -> (SwipePreferenceStore, URL) {
        let file = root.appendingPathComponent(downloads)
        return (try SwipePreferenceStore(file: root.appendingPathComponent("swipe.json"), downloads: try DownloadPreferenceStore(file: file)), file)
    }
    @Test(arguments: [CGSize(width: 393, height: 852), CGSize(width: 834, height: 1194), CGSize(width: 720, height: 420)])
    func configurationDraftCancelPickerAndConfirmedEnableState(size: CGSize) async throws {
        let pacing = DialogWalkPacing(); defer { pacing.restore() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DownloadsSwipeView-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (swipes, file) = try store(root)
        var saves = 0, errors = 0
        var saved: SwipeConfiguration? { (try? DownloadPreferenceStore(file: file))?.value.swipe }
        try await withViewTestWindow { host, _ in
            let controller = UIViewController(); host.addChild(controller); host.view.addSubview(controller.view); controller.didMove(toParent: host)
            controller.view.frame = CGRect(origin: .zero, size: size)
            defer { controller.dismiss(animated: false); controller.willMove(toParent: nil); controller.view.removeFromSuperview(); controller.removeFromParent() }
            let first = SwipeSettingsController.make(screen: .downloads, store: swipes, saved: { saves += 1 }, failed: { _ in errors += 1 })
            controller.present(first, animated: false)
            try await wait { first.view.window != nil && !first.isBeingPresented }
            first.view.frame = CGRect(origin: .zero, size: size); first.view.setNeedsLayout(); first.view.layoutIfNeeded()
            #expect(first.view.bounds.size == size)
            let body: SwipeSettingsBody = try #require(find("downloadsSwipeSettings", first.view))
            #expect(body.draft.configuration == SwipeScreen.downloads.defaultConfiguration)
            let preview: UIControl = try #require(find("downloadsSwipePreview-left", first.view))
            #expect(preview.isAccessibilityElement && preview.accessibilityTraits.contains(.button))
            #expect(preview.accessibilityLabel == "Swipe left" && preview.accessibilityValue == "Delete")
            let toggle: UIControl = try #require(find("downloadsSwipeEnabled", first.view))
            toggle.sendActions(for: .touchUpInside)
            #expect(!body.draft.configuration.enabled && saved == nil)
            let left: UIButton = try #require(find("downloadsSwipeChange-left", first.view))
            left.sendActions(for: .touchUpInside)
            try await wait { first.presentedViewController != nil && first.presentedViewController?.isBeingPresented == false }
            let picker = try #require(first.presentedViewController)
            picker.view.frame = CGRect(origin: .zero, size: size); picker.view.setNeedsLayout(); picker.view.layoutIfNeeded()
            for action in SwipeScreen.downloads.actions { #expect(find("downloadsSwipeChoice-" + action.rawValue, picker.view) as UIButton? != nil) }
            let favorite: UIButton = try #require(find("downloadsSwipeChoice-MARK_FAV", picker.view))
            favorite.sendActions(for: .touchUpInside)
            try await wait { first.presentedViewController == nil }
            pacing.firstRoundTripEnded()
            #expect(body.draft.configuration.left == .favorite && body.draft.configuration.right == .delete && saved == nil)
            #expect(preview.accessibilityValue == "Add to favorites")
            preview.sendActions(for: .touchUpInside)
            try await wait { first.presentedViewController != nil && first.presentedViewController?.isBeingPresented == false }
            let reopenedPicker = try #require(first.presentedViewController)
            let selected: UIButton = try #require(find("downloadsSwipeChoice-MARK_FAV", reopenedPicker.view))
            // The current choice is highlighted: its icon is tinted differently from the other choices.
            let unselected: UIButton = try #require(find("downloadsSwipeChoice-ADD_TO_QUEUE", reopenedPicker.view))
            let tint = try #require(selected.subviews.compactMap { $0 as? UIImageView }.first?.tintColor)
            let other = try #require(unselected.subviews.compactMap { $0 as? UIImageView }.first?.tintColor)
            #expect(tint.resolvedColor(with: selected.traitCollection) != other.resolvedColor(with: unselected.traitCollection))
            let pickerCancel: UIButton = try #require(find("downloadsSwipePickerCancel", reopenedPicker.view))
            pickerCancel.sendActions(for: .touchUpInside)
            try await wait { first.presentedViewController == nil }
            let cancel: UIButton = try #require(find("downloadsSwipeCancel", first.view)); cancel.sendActions(for: .touchUpInside)
            try await wait { controller.presentedViewController == nil }
            #expect(saved == nil && saves == 0)
            let initial = SwipeConfiguration(left: .queue, right: .played)
            var value = try DownloadPreferenceStore(file: file).value; value.swipe = initial
            try DownloadPreferenceStore(file: file).update(value)
            let (reread, _) = try store(root)
            let second = SwipeSettingsController.make(screen: .downloads, store: reread, saved: { saves += 1 }, failed: { _ in errors += 1 })
            controller.present(second, animated: false); try await wait { second.view.window != nil }
            second.view.frame = CGRect(origin: .zero, size: size); second.view.setNeedsLayout(); second.view.layoutIfNeeded()
            #expect(second.view.bounds.size == size)
            let secondBody: SwipeSettingsBody = try #require(find("downloadsSwipeSettings", second.view))
            #expect(secondBody.draft.configuration == initial)
            let secondToggle: UIControl = try #require(find("downloadsSwipeEnabled", second.view)); secondToggle.sendActions(for: .touchUpInside)
            let confirm: UIButton = try #require(find("downloadsSwipeConfirm", second.view)); confirm.sendActions(for: .touchUpInside)
            try await wait { saves == 1 && controller.presentedViewController == nil }
            #expect(saved?.enabled == false && saved?.left == .queue && saved?.right == .played && errors == 0)
        }
    }

    /// A Confirm whose save fails keeps the dialog and its draft for another try, and saves nothing (as every list's).
    @Test func aFailedConfirmKeepsTheDialogAndItsDraft() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DownloadsSwipeView-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (swipes, file) = try store(root, downloads: "missing/download-preferences.json")
        var saves = 0, failures = 0
        try await withViewTestWindow { host, _ in
            let dialog = SwipeSettingsController.make(screen: .downloads, store: swipes, saved: { saves += 1 }, failed: { _ in failures += 1 })
            host.present(dialog, animated: false); defer { host.dismiss(animated: false) }
            try await wait { dialog.view.window != nil }
            let body: SwipeSettingsBody = try #require(find("downloadsSwipeSettings", dialog.view))
            let toggle: UIControl = try #require(find("downloadsSwipeEnabled", dialog.view)); toggle.sendActions(for: .touchUpInside)
            let confirm: UIButton = try #require(find("downloadsSwipeConfirm", dialog.view)); confirm.sendActions(for: .touchUpInside)
            #expect(failures == 1 && saves == 0 && !body.draft.configuration.enabled)
            // Still open once any dismissal would have finished, not only while one would be running.
            #expect(!dialog.isBeingDismissed, "the dialog is not closing")
            try await wait { !dialog.isBeingDismissed && dialog.transitionCoordinator == nil }
            #expect(host.presentedViewController === dialog && dialog.view.window != nil && swipes.configuration(for: .downloads) == nil)
            #expect(!FileManager.default.fileExists(atPath: file.path))
        }
    }
}
