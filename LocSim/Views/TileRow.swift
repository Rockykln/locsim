import SwiftUI

/// The colored square in front of a row: a feature in What's New, a setup step.
struct RowTile: View {
    private let symbol: String?
    private let number: Int?
    private let color: Color
    // Grows with the text size, so the number is not cut off at the largest sizes.
    @ScaledMetric(relativeTo: .headline) private var size: CGFloat = 32

    /// A feature or an action.
    init(symbol: String, color: Color) {
        self.symbol = symbol
        self.number = nil
        self.color = color
    }

    /// A step; once done it turns green with a checkmark, found undone it turns red.
    init(step number: Int, done: Bool = false, failed: Bool = false) {
        self.symbol = done ? "checkmark" : failed ? "exclamationmark" : nil
        self.number = number
        self.color = done ? .green : failed ? .red : .blue
    }

    var body: some View {
        Group {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.47, weight: .semibold))
            } else if let number {
                Text(verbatim: "\(number)")
                    .font(.system(size: size * 0.5, weight: .bold, design: .rounded))
                    .monospacedDigit()
            }
        }
        .foregroundStyle(.white)
        .frame(width: size, height: size)
        .background(color.gradient, in: RoundedRectangle(cornerRadius: size / 4, style: .continuous))
    }
}

/// A setup step as a row of What's New: the tile, the title, the text and at most one action.
struct StepRow<Action: View>: View {
    let number: Int
    let title: LocalizedStringKey
    let text: LocalizedStringKey
    var done = false
    /// Checked and found not done, e.g. Developer Mode is off.
    var failed = false
    @ViewBuilder let action: () -> Action

    var body: some View {
        TileRowLayout(title: title, text: text, action: action) {
            RowTile(step: number, done: done, failed: failed)
                .accessibilityLabel(done ? String(localized: "Step \(number), done")
                                    : failed ? String(localized: "Step \(number), not done")
                                    : String(localized: "Step \(number)"))
        }
    }
}

extension StepRow where Action == EmptyView {
    init(number: Int, title: LocalizedStringKey, text: LocalizedStringKey, done: Bool = false, failed: Bool = false) {
        self.init(number: number, title: title, text: text, done: done, failed: failed) { EmptyView() }
    }
}

/// A row of What's New outside the numbered steps, e.g. something to do first.
struct TileRow<Action: View>: View {
    let symbol: String
    let color: Color
    let title: LocalizedStringKey
    let text: LocalizedStringKey
    @ViewBuilder let action: () -> Action

    var body: some View {
        TileRowLayout(title: title, text: text, action: action) {
            RowTile(symbol: symbol, color: color)
                .accessibilityHidden(true)
        }
    }
}

private struct TileRowLayout<Tile: View, Action: View>: View {
    let title: LocalizedStringKey
    let text: LocalizedStringKey
    let action: () -> Action
    @ViewBuilder let tile: () -> Tile

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            tile()
            VStack(alignment: .leading, spacing: 6) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.headline)
                    Text(text)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // Each step has at most one action, so the whole row can take the tap: the
                // button alone is less than 44 pt high.
                action()
            }
        }
        .padding(.vertical, 4)
    }
}
