import SwiftUI
import UIKit

public enum AppTheme {
  static let background = Color(uiColor: .systemBackground)
  static let secondaryBackground = Color(uiColor: .secondarySystemBackground)
  static let separator = Color(uiColor: .separator)
  public static let accent: Color = Color(uiColor: UIColor { traits in
    if traits.userInterfaceStyle == .dark {
      return UIColor(red: 0.68, green: 0.77, blue: 0.66, alpha: 1)
    }
    return UIColor(red: 0.32, green: 0.43, blue: 0.31, alpha: 1)
  })

  static let pagePadding: CGFloat = 20
  static let photoCornerRadius: CGFloat = 12
}
