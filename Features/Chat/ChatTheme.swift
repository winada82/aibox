import SwiftUI
import UIKit

/// ChatGPT 风格主题色
enum ChatTheme {
    /// 用户消息气泡背景（浅色模式浅灰 / 深色模式深灰）
    static let userBubble = Color(uiColor: UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.176, green: 0.176, blue: 0.184, alpha: 1)    // #2D2D2F
            : UIColor(red: 0.945, green: 0.945, blue: 0.945, alpha: 1)    // #F1F1F1
    })

    /// 输入框描边
    static let composerBorder = Color.primary.opacity(0.14)

    /// 输入框底色（与页面同色，靠描边区分）
    static let composerFill = Color(.systemBackground)

    /// 页面背景
    static let pageBackground = Color(.systemBackground)
}
