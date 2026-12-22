import UIKit
import Testing
@testable import NotTennaPod

@MainActor
@Suite(.serialized)
struct MessageTitleViewTests {
    private func element<T: UIView>(_ id: String, in view: UIView, as: T.Type = T.self) -> T? {
        if let value = view as? T, value.accessibilityIdentifier == id { return value }
        return view.subviews.lazy.compactMap { element(id, in: $0, as: T.self) }.first
    }
    private func normalText(_ controller: UIViewController) {
        controller.loadViewIfNeeded()
        controller.view.traitOverrides.preferredContentSizeCategory = .large
    }
    private func layout(_ controller: UIViewController, width: CGFloat) {
        controller.view.frame = CGRect(x: 0, y: 0, width: width, height: 700)
        controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()
    }
    @MainActor private final class PaddedBody: UIView {
        let marker = UILabel()
        init() {
            super.init(frame: .zero)
            marker.text = "Custom content"; addSubview(marker)
        }
        required init?(coder: NSCoder) { fatalError() }
        override func sizeThatFits(_ size: CGSize) -> CGSize { CGSize(width: size.width, height: 100) }
        override func layoutSubviews() {
            super.layoutSubviews()
            marker.frame = CGRect(x: 24, y: 24, width: max(0, bounds.width - 48), height: 24)
        }
    }
    @Test func freshFittingTitlesKeepSingleLineAndOriginalAccessibilityText() throws {
        for text in ["Warning", "First line\nSecond line", "First\rSecond"] {
            let controller = SourceMessageController(title: text, message: "Body text")
            normalText(controller)
            layout(controller, width: 700)
            let title = try #require(element("sourceMessageTitle", in: controller.view, as: UILabel.self))
            #expect(title.numberOfLines == 1 && title.font.pointSize == 24)
            #expect(title.text == text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: "\u{feff}"))
            #expect(title.accessibilityLabel == text)
        }
    }
    @Test func customContentDoesNotClipTheFallbackTitle() throws {
        let body = PaddedBody()
        let controller = SourceMessageController(title: "A long warning that requires two title lines",
            message: "", positive: .init(title: "OK", identifier: "OK"), customBody: body)
        normalText(controller); layout(controller, width: 320)
        let title = try #require(element("sourceMessageTitle", in: controller.view, as: UILabel.self))
        try #require(title.numberOfLines == 2 && title.font.pointSize == 18)
        let measured = title.sizeThatFits(CGSize(width: title.bounds.width, height: .greatestFiniteMagnitude))
        #expect(title.bounds.height >= ceil(measured.height))
        #expect(body.convert(body.bounds, to: controller.view).minY >= title.convert(title.bounds, to: controller.view).maxY - 0.5)
    }
    @Test(arguments: [false, true])
    func fallbackPersistsAcrossWideningWithoutReplacingBodyOrActions(rtl: Bool) throws {
        let text = "First line\nSecond line\nThird line"
        let controller = SourceMessageController(title: text,
            message: String(repeating: "A long body with independently scrolling content.\n", count: 80))
        normalText(controller)
        controller.view.semanticContentAttribute = rtl ? .forceRightToLeft : .forceLeftToRight
        layout(controller, width: 700)
        let title = try #require(element("sourceMessageTitle", in: controller.view, as: UILabel.self))
        let message = try #require(element("sourceMessage", in: controller.view, as: UILabel.self))
        let body = try #require(message.superview as? UIScrollView)
        let action = try #require(element("sourceMessageOK", in: controller.view, as: UIButton.self))
        #expect(title.numberOfLines == 1 && title.font.pointSize == 24)
        body.contentOffset.y = 100
        layout(controller, width: 188)
        #expect(title.numberOfLines == 2 && title.font.pointSize == 18)
        #expect(title.text == text && title.accessibilityLabel == text)
        #expect(title.lineBreakMode == .byTruncatingTail)
        #expect(title.bounds.height <= ceil(title.font.lineHeight * 2))
        #expect(title.convert(title.bounds, to: controller.view).maxY <= body.convert(body.bounds, to: controller.view).minY)
        layout(controller, width: 700)
        #expect(title.numberOfLines == 2 && title.font.pointSize == 18)
        #expect(element("sourceMessage", in: controller.view, as: UILabel.self) === message)
        #expect(element("sourceMessageOK", in: controller.view, as: UIButton.self) === action)
        #expect(body.contentOffset.y == 100)
        let fresh = SourceMessageController(title: text, message: "Body text")
        normalText(fresh)
        layout(fresh, width: 700)
        let freshTitle = try #require(element("sourceMessageTitle", in: fresh.view, as: UILabel.self))
        #expect(freshTitle.numberOfLines == 1 && freshTitle.font.pointSize == 24)
    }
    @Test func localTextSizeChangeUsesLocalMetricsAndRetainsFallback() async throws {
        let text = "Warning message"
        let controller = SourceMessageController(title: text, message: "Body text")
        normalText(controller)
        try await withViewTestWindow { host, window in
            host.addChild(controller); host.view.addSubview(controller.view); controller.didMove(toParent: host)
            layout(controller, width: 320)
            let title = try #require(element("sourceMessageTitle", in: controller.view, as: UILabel.self))
            #expect(title.numberOfLines == 1 && title.font.pointSize == 24)
            controller.view.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
            layout(controller, width: 320)
            try #require(title.traitCollection.preferredContentSizeCategory == .accessibilityExtraExtraExtraLarge)
            let initialBase = try #require(UIFont(name: "Roboto-Regular", size: 24))
            let initialScaled = UIFontMetrics(forTextStyle: .body).scaledFont(for: initialBase, compatibleWith: title.traitCollection)
            let scaledWidth = (text as NSString).size(withAttributes: [.font: initialScaled]).width
            try #require(scaledWidth > title.bounds.width, "This fixture must actually need fallback")
            let base = try #require(UIFont(name: "Roboto-Regular", size: 18))
            let expected = UIFontMetrics(forTextStyle: .body).scaledFont(for: base, compatibleWith: title.traitCollection)
            #expect(title.numberOfLines == 2)
            #expect(title.font.pointSize == expected.pointSize && title.font.pointSize > 24)
            controller.view.traitOverrides.preferredContentSizeCategory = .large
            layout(controller, width: 320)
            #expect(title.font.pointSize == 18 && title.numberOfLines == 2)
        }
    }
    @Test(arguments: [false, true], ["Warning", "الحلقة غير متاحة للاستماع الآن حاول مرة أخرى لاحقًا"])
    func alignmentUsesTheContainerLeadingEdge(rtl: Bool, text: String) {
        let title = SourceDialogTitle(text)
        title.traitOverrides.preferredContentSizeCategory = .large
        title.semanticContentAttribute = rtl ? .forceRightToLeft : .forceLeftToRight
        _ = title.measuredSize(width: 512)
        #expect(title.textAlignment == (rtl ? .right : .left))
        #expect(title.font.pointSize == 24 && title.numberOfLines == 1)
        _ = title.measuredSize(width: 80)
        #expect(title.textAlignment == (rtl ? .right : .left))
        #expect(title.font.pointSize == 18 && title.numberOfLines == 2)
    }

}
