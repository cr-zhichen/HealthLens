import SwiftUI
import UIKit

extension HealthCategory {
    var shortSummary: String {
        let preview = itemLabels.prefix(2).joined(separator: "、")
        if itemLabels.count > 2 {
            return "\(preview) 等 \(itemLabels.count) 项"
        }
        return preview
    }
}

enum QuietPalette {
    static let toggleTint = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.24, green: 0.60, blue: 0.40, alpha: 1.0)
            : UIColor(red: 0.18, green: 0.49, blue: 0.31, alpha: 1.0)
    })

    static let statusOnline = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.28, green: 0.72, blue: 0.46, alpha: 1.0)
            : UIColor(red: 0.16, green: 0.56, blue: 0.33, alpha: 1.0)
    })

    static let warning = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.94, green: 0.67, blue: 0.26, alpha: 1.0)
            : UIColor(red: 0.74, green: 0.43, blue: 0.06, alpha: 1.0)
    })

    static let destructive = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.94, green: 0.42, blue: 0.42, alpha: 1.0)
            : UIColor(red: 0.80, green: 0.18, blue: 0.18, alpha: 1.0)
    })
}

struct PanelCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(.secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color(.separator).opacity(0.55), lineWidth: 0.5)
        )
    }
}

struct SectionHeaderLabel: View {
    let title: String
    var trailing: String? = nil

    var body: some View {
        HStack {
            Text(title)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.secondary)
            Spacer()
            if let trailing {
                Text(trailing)
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 2)
    }
}

struct SectionFooterLabel: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineSpacing(2)
            .padding(.horizontal, 2)
    }
}

struct PrimaryWideButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color(.systemBackground))
            .frame(maxWidth: .infinity, minHeight: 44)
            .padding(.horizontal, 16)
            .background(
                Color.primary.opacity(configuration.isPressed ? 0.80 : 1.0),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .opacity(isEnabled ? 1.0 : 0.38)
    }
}

struct SecondaryWideButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity, minHeight: 44)
            .padding(.horizontal, 16)
            .background(
                Color(.secondarySystemGroupedBackground)
                    .opacity(configuration.isPressed ? 0.72 : 1.0),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color(.separator).opacity(0.65), lineWidth: 0.5)
            )
            .opacity(isEnabled ? 1.0 : 0.38)
    }
}
