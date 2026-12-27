import SwiftUI

struct MarkdownStyle: Equatable {
    let role: ConversationMessage.Role
    let textColor: Color
    let secondaryColor: Color
    let linkColor: Color
    let underlinesLinks: Bool
    let codeForeground: Color
    let codeBackground: Color
    let tableBackground: Color
    let planCardBackground: Color
    let planCardBorder: Color
    let quoteBar: Color
    let dividerColor: Color
    let bodySize: CGFloat
    let blockSpacing: CGFloat
    let textLineSpacing: CGFloat
    let fontScale: Double

    static func make(
        role: ConversationMessage.Role,
        colorScheme: ColorScheme,
        fontScale: Double = 1.0,
        tokens: ThemeTokens? = nil,
        isCommentary: Bool = false
    ) -> MarkdownStyle {
        let isUser = role == .user
        let fallbackAccent = colorScheme == .dark
            ? Color(red: 0.77, green: 0.56, blue: 0.84)
            : Color(red: 0.38, green: 0.12, blue: 0.41)
        let textColor = isUser
            ? (tokens?.userBubbleForeground ?? .primary)
            : (tokens?.conversationPrimaryText ?? .primary)
        let secondaryColor = isUser ? textColor.opacity(0.68) : (tokens?.conversationSecondaryText ?? .secondary)
        return MarkdownStyle(
            role: role,
            textColor: isCommentary ? secondaryColor : textColor,
            secondaryColor: secondaryColor,
            linkColor: tokens?.accent ?? fallbackAccent,
            underlinesLinks: tokens?.underlinesLinks ?? false,
            codeForeground: tokens?.codeText ?? .primary,
            codeBackground: tokens?.codeBlock ?? Color(.tertiarySystemBackground),
            tableBackground: tokens?.elevatedSurface ?? Color(.secondarySystemBackground),
            planCardBackground: tokens?.planCardBackground ?? tokens?.elevatedSurface ?? Color(.secondarySystemBackground),
            planCardBorder: tokens?.planCardBorder ?? tokens?.border ?? Color(.separator),
            quoteBar: tokens?.accent.opacity(colorScheme == .dark ? 0.76 : 0.64)
                ?? fallbackAccent.opacity(colorScheme == .dark ? 0.76 : 0.64),
            dividerColor: tokens?.border ?? Color(.separator),
            bodySize: isCommentary ? ConversationMetrics.commentarySize : ConversationMetrics.bodySize,
            blockSpacing: ConversationMetrics.paragraphSpacing,
            textLineSpacing: ConversationMetrics.textLineSpacing,
            fontScale: fontScale
        )
    }

    var bodyFont: Font {
        .system(size: scaled(bodySize))
    }

    var codeFont: Font {
        // 行内代码与代码块统一使用 15pt，避免代码在正文排版中显得过小。
        .system(size: scaled(15), design: .monospaced)
    }

    var captionFont: Font {
        .system(size: scaled(ConversationMetrics.metadataSize), weight: .medium)
    }

    func headingSize(level: Int) -> CGFloat {
        switch level {
        case 1: bodySize + 7
        case 2: bodySize + 4
        case 3: bodySize + 2
        case 4: bodySize + 1
        default: bodySize
        }
    }

    func headingFont(level: Int) -> Font {
        .system(size: scaled(headingSize(level: level)), weight: level <= 2 ? .bold : .semibold)
    }

    func scaled(_ baseSize: CGFloat) -> CGFloat {
        baseSize * CGFloat(fontScale)
    }
}
