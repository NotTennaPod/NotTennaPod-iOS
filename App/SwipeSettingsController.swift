import UIKit
import NotTennaPodCore

/// `SwipeActionsDialog`: one dialog for every list screen, Downloads included (its controls are named `downloadsSwipe…`,
/// the other screens' `inboxSwipe…`). Confirm saves before the dialog closes; a failed save keeps the dialog and its draft.
@MainActor enum SwipeSettingsController {
    static func identifierPrefix(_ screen: SwipeScreen) -> String { screen == .downloads ? "downloadsSwipe" : "inboxSwipe" }
    static func make(screen: SwipeScreen, store: SwipePreferenceStore,
                     saved: @escaping () -> Void, failed: @escaping (any Error) -> Void) -> SourceMessageController {
        let prefix = identifierPrefix(screen)
        let body = SwipeSettingsBody(draft: store.draft(for: screen))
        weak var presented: SourceMessageController?
        var committed = false
        let dialog = SourceMessageController(title: Appearance.text("swipeactions_label") + " - " + Appearance.text(screen.titleKey), message: "",
            positive: .init(title: Appearance.text("confirm_label"), identifier: prefix + "Confirm", perform: {
                guard !committed else { return }
                do {
                    try store.confirm(body.draft)
                    committed = true
                    presented?.dismiss(animated: true, completion: saved)
                } catch { failed(error) }
            }, dismisses: false),
            negative: .init(title: Appearance.text("cancel_label"), identifier: prefix + "Cancel"), customBody: body)
        presented = dialog
        body.pick = { [weak dialog, weak body] direction in
            guard let dialog, let body else { return }
            let choices = SwipeSettingsPickerBody(actions: screen.actions,
                selected: body.pickedDirections.contains(direction) ? body.draft.configuration.action(direction) : nil,
                identifierPrefix: prefix)
            let picker = SourceMessageController(title: Appearance.text(direction == .left ? "swipe_left" : "swipe_right"), message: "",
                positive: .init(title: Appearance.text("cancel_label"), identifier: prefix + "PickerCancel"), customBody: choices)
            choices.select = { [weak picker, weak body, weak dialog] action in
                if direction == .left { body?.draft.configuration.left = action }
                else { body?.draft.configuration.right = action }
                body?.pickedDirections.insert(direction)
                body?.refresh(); dialog?.view.setNeedsLayout(); picker?.dismiss(animated: true)
            }
            dialog.present(picker, animated: true)
        }
        return dialog
    }
}

@MainActor final class SwipeSettingsBody: UIView {
    var draft: SwipeDraft
    var pickedDirections: Set<EpisodeSwipeDirection> = []
    var pick: ((EpisodeSwipeDirection) -> Void)?
    private let toggle = UIControl(), toggleLabel = Appearance.label(Appearance.text("enable_swipeactions"), size: 14)
    private let switchImage = PreferenceSwitchView()
    private let rows: [SwipeSettingsDirectionRow]
    init(draft: SwipeDraft) {
        self.draft = draft
        let prefix = SwipeSettingsController.identifierPrefix(draft.screen)
        rows = [.init(direction: .left, action: draft.configuration.left, identifierPrefix: prefix),
                .init(direction: .right, action: draft.configuration.right, identifierPrefix: prefix)]
        super.init(frame: .zero)
        accessibilityIdentifier = prefix + "Settings"
        toggle.accessibilityIdentifier = prefix + "Enabled"
        toggle.isAccessibilityElement = true; toggle.accessibilityLabel = toggleLabel.text; toggle.accessibilityTraits = .button
        toggleLabel.isUserInteractionEnabled = false; switchImage.isUserInteractionEnabled = false
        toggle.addSubview(toggleLabel); toggle.addSubview(switchImage); addSubview(toggle)
        toggle.addAction(UIAction { [weak self] _ in self?.draft.configuration.enabled.toggle(); self?.refresh() }, for: .touchUpInside)
        for row in rows { row.change = { [weak self, weak row] in if let row { self?.pick?(row.direction) } }; addSubview(row) }
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }
    func refresh() {
        switchImage.isOn = draft.configuration.enabled; toggle.accessibilityValue = draft.configuration.enabled ? Appearance.text("on") : Appearance.text("off")
        for row in rows { row.action = draft.configuration.action(row.direction); row.alpha = draft.configuration.enabled ? 1 : 0.4 }
        setNeedsLayout()
    }
    override func sizeThatFits(_ size: CGSize) -> CGSize { CGSize(width: size.width, height: layout(size.width, apply: false)) }
    override func layoutSubviews() { super.layoutSubviews(); _ = layout(bounds.width, apply: true) }
    private func layout(_ width: CGFloat, apply: Bool) -> CGFloat {
        let inset = min(16, width / 2), available = max(0, width - inset * 2)
        toggleLabel.font = Appearance.font(14, compatibleWith: traitCollection)
        let labelWidth = max(0, available - 68), height = max(48, toggleLabel.sizeThatFits(CGSize(width: labelWidth, height: .greatestFiniteMagnitude)).height + 16)
        if apply {
            toggle.frame = CGRect(x: inset, y: 16, width: available, height: height)
            let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
            toggleLabel.frame = CGRect(x: rtl ? 68 : 0, y: 0, width: labelWidth, height: height)
            switchImage.frame = CGRect(x: rtl ? 0 : max(0, available - 52), y: (height - 32)/2, width: 52, height: 32)
        }
        var y = 16 + height
        for row in rows {
            let height = row.sizeThatFits(CGSize(width: available, height: .greatestFiniteMagnitude)).height
            if apply { row.frame = CGRect(x: inset, y: y, width: available, height: height) }
            y += height
        }
        return y + 16
    }
}

@MainActor extension SwipeAction {
    var swipeColor: UIColor {
        switch self {
        case .queue, .removeQueue: Appearance.accent
        case .download: Appearance.color(0x008537, 0x008537)
        case .removeInbox, .removeHistory: Appearance.color(0x5f1984, 0xaa55d8)
        case .delete: Appearance.color(0xcf1800, 0xcf1800)
        case .favorite, .removeFavorite: Appearance.color(0xf59f00, 0xf59f00)
        case .played: Appearance.color(0x25365a, 0xcdd9e4)
        }
    }
}

@MainActor final class SwipeSettingsDirectionRow: UIView {
    let direction: EpisodeSwipeDirection
    var change: (() -> Void)?
    var action: SwipeAction { didSet { update() } }
    private let heading: UILabel, summary = Appearance.label(nil, size: 14)
    private let changeButton = UIButton(type: .system), preview = UIControl(), iconRegion = UIView(), icon = UIImageView()
    private let mock = SwipeSettingsMockEpisode()
    private let topLine = UIView(), bottomLine = UIView()
    init(direction: EpisodeSwipeDirection, action: SwipeAction, identifierPrefix: String) {
        self.action = action; self.direction = direction; heading = Appearance.label(Appearance.text(direction == .left ? "swipe_left" : "swipe_right"), size: 18)
        super.init(frame: .zero)
        changeButton.setTitle(Appearance.text("change_setting"), for: .normal); changeButton.tintColor = Appearance.accent
        changeButton.accessibilityIdentifier = identifierPrefix + "Change-" + direction.rawValue
        changeButton.addAction(UIAction { [weak self] _ in self?.change?() }, for: .touchUpInside)
        preview.addAction(UIAction { [weak self] _ in self?.change?() }, for: .touchUpInside)
        preview.accessibilityIdentifier = identifierPrefix + "Preview-" + direction.rawValue
        preview.isAccessibilityElement = true; preview.accessibilityTraits = .button
        preview.backgroundColor = Appearance.background
        iconRegion.backgroundColor = Appearance.elevated
        icon.contentMode = .scaleAspectFit; icon.isUserInteractionEnabled = false
        mock.alpha = 0.3; mock.isUserInteractionEnabled = false; iconRegion.isUserInteractionEnabled = false
        preview.addSubview(mock); preview.addSubview(iconRegion); iconRegion.addSubview(icon)
        summary.textColor = Appearance.secondary
        [heading, summary, changeButton, preview, topLine, bottomLine].forEach(addSubview)
        topLine.backgroundColor = Appearance.secondary; bottomLine.backgroundColor = topLine.backgroundColor
        update()
    }
    required init?(coder: NSCoder) { fatalError() }
    private func update() {
        summary.text = Appearance.text(action.titleKey); icon.image = UIImage(named: action.icon); icon.tintColor = action.swipeColor
        preview.accessibilityLabel = heading.text; preview.accessibilityValue = summary.text; setNeedsLayout()
    }
    override func sizeThatFits(_ size: CGSize) -> CGSize {
        heading.font = Appearance.font(18, compatibleWith: traitCollection); summary.font = Appearance.font(14, compatibleWith: traitCollection)
        let w = max(0, size.width - 80)
        return CGSize(width: size.width, height: 16 + max(48, heading.sizeThatFits(CGSize(width: w, height: .greatestFiniteMagnitude)).height + summary.sizeThatFits(CGSize(width: w, height: .greatestFiniteMagnitude)).height) + 8 + 78)
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft, textWidth = max(0, bounds.width - 80)
        let headHeight = heading.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height
        let headerHeight = bounds.height - 102
        heading.frame = CGRect(x: rtl ? 80 : 0, y: 16, width: textWidth, height: headHeight)
        summary.frame = CGRect(x: rtl ? 80 : 0, y: 16 + headHeight, width: textWidth, height: max(0, headerHeight - headHeight))
        changeButton.titleLabel?.font = Appearance.font(14, medium: true, compatibleWith: traitCollection)
        changeButton.frame = CGRect(x: rtl ? 0 : textWidth, y: 16, width: min(80, bounds.width), height: headerHeight)
        let y = 16 + headerHeight + 8
        topLine.frame = CGRect(x: 0, y: y, width: bounds.width, height: 1)
        preview.frame = CGRect(x: 0, y: y + 1, width: bounds.width, height: 76)
        bottomLine.frame = CGRect(x: 0, y: y + 77, width: bounds.width, height: 1)
        let iconWidth = bounds.width * 0.3
        let iconLeft = direction == .right
        iconRegion.frame = CGRect(x: iconLeft ? 0 : bounds.width - iconWidth, y: 0, width: iconWidth, height: 76)
        icon.frame = iconRegion.bounds.insetBy(dx: min(22, iconWidth/2), dy: 22)
        mock.frame = CGRect(x: iconLeft ? iconWidth : 0, y: 0, width: bounds.width - iconWidth, height: 76)
    }
}

/// Source's unbound episode-row preview: visible status icons, block text and empty progress.
@MainActor private final class SwipeSettingsMockEpisode: UIView {
    private let cover = UIView(), progress = UIView()
    private let icons = ["ic_videocam", "ic_star", "ic_playlist_play"].map { UIImageView(image: UIImage(named: $0)) }
    private let dots = [Appearance.label("·", size: 11), Appearance.label("·", size: 11)]
    private let titleBlocks = (0..<7).map { _ in UIView() }, positionBlocks = (0..<5).map { _ in UIView() }
    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        cover.backgroundColor = Appearance.color(0xbfbfbf, 0xbfbfbf); cover.layer.cornerRadius = 8
        icons.forEach { $0.tintColor = Appearance.secondary; $0.contentMode = .scaleAspectFit; addSubview($0) }
        dots.forEach { $0.textColor = Appearance.secondary; addSubview($0) }
        titleBlocks.forEach { $0.backgroundColor = Appearance.foreground; addSubview($0) }
        positionBlocks.forEach { $0.backgroundColor = Appearance.secondary; addSubview($0) }
        progress.backgroundColor = Appearance.color(0xd3dce0, 0x3c4e68); progress.layer.cornerRadius = 2
        addSubview(cover); addSubview(progress)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = Appearance.font(16, compatibleWith: traitCollection).pointSize / 16
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
            CGRect(x: rtl ? bounds.width-x-w : x, y: y, width: w, height: h)
        }
        cover.frame = rect(16, (bounds.height-56)/2, 56, 56)
        let x: CGFloat = 88, top = (bounds.height-50*scale)/2
        for (i, icon) in icons.enumerated() { icon.frame = rect(x+CGFloat(i)*12*scale, top+scale, 12*scale, 12*scale) }
        for (i, dot) in dots.enumerated() {
            dot.font = Appearance.font(11, medium: true, compatibleWith: traitCollection)
            dot.frame = rect(x+(40+CGFloat(i)*11.5)*scale, top, 4*scale, 15*scale)
        }
        // Android's fallback U+2588 glyph has separate narrow advances. Draw the
        // literal placeholder blocks so Apple font fallback cannot merge/widen them.
        for (i, block) in titleBlocks.enumerated() { block.frame = rect(x+CGFloat(i)*11.8*scale, top+17*scale, 11.4*scale, 19*scale) }
        for (i, block) in positionBlocks.enumerated() { block.frame = rect(x+CGFloat(i)*8.5*scale, top+38*scale, 8.1*scale, 12*scale) }
        let progressX = x+42.5*scale+4
        progress.frame = rect(progressX, top+42*scale, max(0, bounds.width-progressX-12), 4)
    }
}

@MainActor final class SwipeSettingsPickerBody: UIView {
    var select: ((SwipeAction) -> Void)?
    private var buttons: [UIButton] = []
    init(actions: [SwipeAction], selected: SwipeAction?, identifierPrefix: String) {
        super.init(frame: .zero)
        for action in actions {
            let button = UIButton(type: .custom), icon = UIImageView(image: UIImage(named: action.icon)), label = Appearance.label(Appearance.text(action.titleKey), size: 14)
            button.accessibilityIdentifier = identifierPrefix + "Choice-" + action.rawValue
            button.accessibilityLabel = label.text; label.textAlignment = .center; label.isUserInteractionEnabled = false
            icon.tintColor = action == selected ? action.swipeColor : Appearance.foreground
            label.textColor = icon.tintColor
            icon.contentMode = .scaleAspectFit; icon.isUserInteractionEnabled = false
            button.addSubview(icon); button.addSubview(label); button.addAction(UIAction { [weak self] _ in self?.select?(action) }, for: .touchUpInside)
            addSubview(button); buttons.append(button)
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    override func sizeThatFits(_ size: CGSize) -> CGSize { CGSize(width: size.width, height: layout(size.width, apply: false)) }
    override func layoutSubviews() { super.layoutSubviews(); _ = layout(bounds.width, apply: true) }
    private func layout(_ width: CGFloat, apply: Bool) -> CGFloat {
        let w = max(0, (width - 32)/2), rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        var y: CGFloat = 16
        for row in 0..<((buttons.count + 1)/2) {
            let items = buttons[(row*2)..<min(buttons.count, row*2+2)]
            let textHeight = items.map { button in
                let label = button.subviews[1] as! UILabel; label.font = Appearance.font(14, compatibleWith: traitCollection)
                return label.sizeThatFits(CGSize(width: max(0,w-16), height: .greatestFiniteMagnitude)).height
            }.max() ?? 0
            let h = 64 + textHeight
            if apply { for (column,button) in items.enumerated() {
                button.frame = CGRect(x: 16 + CGFloat(rtl ? 1-column : column)*w, y: y, width: w, height: h)
                button.subviews[0].frame = CGRect(x: (w-32)/2, y: 16, width: 32, height: 32)
                button.subviews[1].frame = CGRect(x: 8, y: 56, width: max(0,w-16), height: textHeight)
            } }
            y += h
        }
        return y + 16
    }
}
