import SwiftUI
import UIKit

/// 短信正文输入框：随内容长高，超过 `maxLines` 行后在框内滚动，光标所在行始终可见。
///
/// 不用 `TextField(axis: .vertical)`：字多到要在框内滚动时，它会出现整框空白、只剩光标的情况
/// （正文其实还在）。这里直接用 UITextView，并指定 TextKit 1，排版和滚动由我们自己定。
struct MessageInput: View {
    let placeholder: String
    @Binding var text: String
    var maxLines = 4

    var body: some View {
        GrowingTextView(text: $text, maxLines: maxLines, label: placeholder)
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text(placeholder).foregroundStyle(Color(.placeholderText)).lineLimit(1)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            // 单行时看起来就是胶囊；多行时圆角不跟着变大，免得四角切到字。
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 19, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 19, style: .continuous).stroke(Color.secondary.opacity(0.2)))
    }
}

private struct GrowingTextView: UIViewRepresentable {
    @Binding var text: String
    let maxLines: Int
    let label: String

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeUIView(context: Context) -> InputTextView {
        let view = InputTextView(usingTextLayoutManager: false)
        view.delegate = context.coordinator
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textColor = .label
        view.tintColor = UIColor(named: "AccentColor")
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.showsHorizontalScrollIndicator = false
        view.showsVerticalScrollIndicator = false   // 会压在最右边的字上
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.text = text
        return view
    }

    func updateUIView(_ view: InputTextView, context: Context) {
        context.coordinator.text = $text
        view.accessibilityLabel = label
        if view.isEditable != context.environment.isEnabled { view.isEditable = context.environment.isEnabled }
        // 只有外面改了正文（发完清空、恢复草稿）才写回去；拼音没选完时不打断输入法，清空除外。
        if view.text != text, view.markedTextRange == nil || text.isEmpty { view.text = text }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: InputTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let content = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return CGSize(width: width, height: ceil(min(content, uiView.height(ofLines: maxLines, width: width))))
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        func textViewDidChange(_ view: UITextView) {
            if text.wrappedValue != view.text { text.wrappedValue = view.text }
        }
    }
}

private final class InputTextView: UITextView {
    private var laidOut = CGSize.zero
    private var laidOutContent: CGFloat = 0

    /// 正好放下 n 行的高度。中文行比 `font.lineHeight` 高，按字体算会露出半行字，所以用同一字体实排一遍。
    func height(ofLines count: Int, width: CGFloat) -> CGFloat {
        let sample = Array(repeating: "国A", count: count).joined(separator: "\n")
        return (sample as NSString).boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font ?? .preferredFont(forTextStyle: .body)], context: nil).height
    }

    /// 框的高度是打完字才变的：框或正文的高度一变（换行、旋转、折叠屏开合），重新对一次滚动位置。
    /// 手指滚动时两者都不变，不会被拉回去。
    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != laidOut || contentSize.height != laidOutContent else { return }
        laidOut = bounds.size
        laidOutContent = contentSize.height
        let lowest = max(0, contentSize.height - bounds.height)
        var y = min(contentOffset.y, lowest)
        if isFirstResponder, let end = selectedTextRange?.end {
            let caret = caretRect(for: end)
            if caret.minY.isFinite, caret.maxY.isFinite {
                if caret.maxY > y + bounds.height { y = caret.maxY - bounds.height }
                if caret.minY < y { y = caret.minY }
            }
        }
        y = min(max(0, y), lowest)
        if abs(y - contentOffset.y) > 0.5 { setContentOffset(CGPoint(x: 0, y: y), animated: false) }
    }
}
