import SwiftUI

/// Палитра в духе DARIUS: глубокий чёрный + красный акцент.
enum Theme {
    static let red = Color(red: 0.898, green: 0.247, blue: 0.259)
    static let redDeep = Color(red: 0.56, green: 0.09, blue: 0.11)
    static let bg = Color(red: 0.039, green: 0.027, blue: 0.031)
    static let surface = Color(red: 0.094, green: 0.063, blue: 0.067)
    static let surfaceRaised = Color(red: 0.135, green: 0.075, blue: 0.082)
    static let stroke = Color.white.opacity(0.08)
    static let text = Color.white.opacity(0.92)
    static let muted = Color.white.opacity(0.48)
    static let green = Color(red: 0.27, green: 0.80, blue: 0.47)
}

struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 18)
            .padding(.vertical, 9)
            .background(
                LinearGradient(colors: [Theme.red, Theme.redDeep], startPoint: .top, endPoint: .bottom),
                in: RoundedRectangle(cornerRadius: 9)
            )
            .shadow(color: Theme.red.opacity(0.45), radius: 10, y: 2)
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

struct SecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(Theme.stroke))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

struct PillButton: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(selected ? .white : Theme.muted)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(selected ? Theme.red : Theme.surface, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(selected ? Color.clear : Theme.stroke))
        }
        .buttonStyle(.plain)
    }
}
