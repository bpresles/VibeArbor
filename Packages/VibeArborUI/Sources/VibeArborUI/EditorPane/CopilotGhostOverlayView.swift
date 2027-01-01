import SwiftUI
import UIKit

/// Non-mutating UIKit overlay subview rendered inside `CodeEditorTextView` to display
/// GitHub Copilot inline ghost text and multi-line preview cards without touching `textStorage`.
@MainActor
final class CopilotGhostOverlayView: UIView {
    private static let maxPreviewLines = 10
    private static let cardCornerRadius: CGFloat = 6
    private static let cardPadding = UIEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)

    private let inlineLabel = UILabel()
    private let cardView = UIView()
    private let cardLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        layer.zPosition = 50
        isHidden = true

        inlineLabel.numberOfLines = 1
        inlineLabel.lineBreakMode = .byClipping
        inlineLabel.backgroundColor = .clear
        inlineLabel.isUserInteractionEnabled = false
        inlineLabel.isHidden = true
        addSubview(inlineLabel)

        cardView.layer.cornerRadius = Self.cardCornerRadius
        cardView.layer.borderWidth = 0.75
        cardView.clipsToBounds = true
        cardView.isUserInteractionEnabled = false
        cardView.isHidden = true
        addSubview(cardView)

        cardLabel.numberOfLines = 0
        cardLabel.lineBreakMode = .byClipping
        cardLabel.backgroundColor = .clear
        cardLabel.isUserInteractionEnabled = false
        cardView.addSubview(cardLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(
        remainingText: String?,
        caretRect: CGRect,
        textView: UITextView,
        font: UIFont,
        isMidLine: Bool,
        colorScheme: ColorScheme
    ) {
        guard let remainingText,
              !remainingText.isEmpty,
              textView.bounds.width > 0,
              !caretRect.isNull,
              !caretRect.isInfinite,
              caretRect.origin.x.isFinite,
              caretRect.origin.y.isFinite,
              caretRect.width.isFinite,
              caretRect.height.isFinite
        else {
            clear()
            return
        }

        let isDark = colorScheme == .dark
        let traits = UITraitCollection(userInterfaceStyle: isDark ? .dark : .light)
        let ghostColor = isDark
            ? UIColor(white: 1, alpha: 0.42)
            : UIColor(white: 0, alpha: 0.38)
        let cardBackground = UIColor.secondarySystemBackground
            .resolvedColor(with: traits)
            .withAlphaComponent(0.94)
        let cardBorder = UIColor.separator
            .resolvedColor(with: traits)
            .withAlphaComponent(0.6)

        let (firstLine, restLines) = splitLines(remainingText)
        let rightMargin = max(8, textView.textContainerInset.right)
        let maxContentRightX = max(0, textView.bounds.width - rightMargin)

        var hasVisibleContent = false

        if isMidLine {
            inlineLabel.isHidden = true
            inlineLabel.text = nil

            let allLines = [firstLine] + restLines
            let cardText = formatCardLines(allLines, maxLines: Self.maxPreviewLines)
            if !cardText.isEmpty {
                layoutCard(
                    text: cardText,
                    caretRect: caretRect,
                    textView: textView,
                    font: font,
                    textColor: ghostColor,
                    backgroundColor: cardBackground,
                    borderColor: cardBorder,
                    maxContentRightX: maxContentRightX
                )
                hasVisibleContent = true
            } else {
                cardView.isHidden = true
                cardLabel.text = nil
            }
        } else {
            if !firstLine.isEmpty {
                let inlineX = caretRect.minX
                let availableWidth = max(0, maxContentRightX - inlineX)
                if availableWidth > 2 {
                    inlineLabel.font = font
                    inlineLabel.textColor = ghostColor
                    inlineLabel.text = firstLine
                    inlineLabel.frame = CGRect(
                        x: inlineX,
                        y: caretRect.minY,
                        width: availableWidth,
                        height: max(caretRect.height, ceil(font.lineHeight))
                    )
                    inlineLabel.isHidden = false
                    hasVisibleContent = true
                } else {
                    inlineLabel.isHidden = true
                    inlineLabel.text = nil
                }
            } else {
                inlineLabel.isHidden = true
                inlineLabel.text = nil
            }

            if !restLines.isEmpty {
                let cardText = formatCardLines(restLines, maxLines: Self.maxPreviewLines)
                if !cardText.isEmpty {
                    layoutCard(
                        text: cardText,
                        caretRect: caretRect,
                        textView: textView,
                        font: font,
                        textColor: ghostColor,
                        backgroundColor: cardBackground,
                        borderColor: cardBorder,
                        maxContentRightX: maxContentRightX
                    )
                    hasVisibleContent = true
                } else {
                    cardView.isHidden = true
                    cardLabel.text = nil
                }
            } else {
                cardView.isHidden = true
                cardLabel.text = nil
            }
        }

        isHidden = !hasVisibleContent
    }

    func clear() {
        inlineLabel.text = nil
        inlineLabel.isHidden = true
        cardLabel.text = nil
        cardView.isHidden = true
        isHidden = true
    }

    // MARK: - Helpers

    private func splitLines(_ text: String) -> (firstLine: String, restLines: [String]) {
        guard let newlineIndex = text.firstIndex(of: "\n") else {
            return (text, [])
        }
        let firstLine = String(text[..<newlineIndex])
        let remainder = text[text.index(after: newlineIndex)...]
        let restLines = remainder.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        return (firstLine, restLines)
    }

    private func formatCardLines(_ lines: [String], maxLines: Int) -> String {
        guard !lines.isEmpty else { return "" }
        if lines.count > maxLines {
            var truncated = Array(lines.prefix(maxLines))
            truncated.append("…")
            return truncated.joined(separator: "\n")
        }
        return lines.joined(separator: "\n")
    }

    private func layoutCard(
        text: String,
        caretRect: CGRect,
        textView: UITextView,
        font: UIFont,
        textColor: UIColor,
        backgroundColor: UIColor,
        borderColor: UIColor,
        maxContentRightX: CGFloat
    ) {
        let leftInset = max(
            textView.textContainerInset.left + 6,
            textView.textContainerInset.left + textView.textContainer.lineFragmentPadding
        )
        let maxAvailableWidth = max(40, maxContentRightX - leftInset)

        cardLabel.font = font
        cardLabel.textColor = textColor
        cardLabel.text = text

        let maxLabelWidth = max(20, maxAvailableWidth - Self.cardPadding.left - Self.cardPadding.right)
        let measuredSize = (text as NSString).boundingRect(
            with: CGSize(width: maxLabelWidth, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font],
            context: nil
        ).size

        let labelWidth = min(maxLabelWidth, ceil(measuredSize.width))
        let labelHeight = ceil(max(font.lineHeight, measuredSize.height))
        let cardWidth = min(maxAvailableWidth, labelWidth + Self.cardPadding.left + Self.cardPadding.right)
        let cardHeight = labelHeight + Self.cardPadding.top + Self.cardPadding.bottom

        let visibleTop = textView.contentOffset.y + textView.adjustedContentInset.top
        let visibleBottom = textView.contentOffset.y + textView.bounds.height - textView.adjustedContentInset.bottom
        let belowY = caretRect.maxY + 2
        let spaceBelow = visibleBottom - belowY
        let spaceAbove = caretRect.minY - 2 - visibleTop
        let cardOriginY: CGFloat = if spaceBelow < cardHeight && spaceAbove > spaceBelow {
            max(visibleTop + 2, caretRect.minY - cardHeight - 2)
        } else {
            belowY
        }

        cardView.backgroundColor = backgroundColor
        cardView.layer.borderColor = borderColor.cgColor
        cardView.frame = CGRect(
            x: leftInset,
            y: cardOriginY,
            width: cardWidth,
            height: cardHeight
        )
        cardLabel.frame = CGRect(
            x: Self.cardPadding.left,
            y: Self.cardPadding.top,
            width: labelWidth,
            height: labelHeight
        )
        cardView.isHidden = false
    }
}
