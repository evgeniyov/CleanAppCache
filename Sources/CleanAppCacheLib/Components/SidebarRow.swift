import SwiftUI

// MARK: - Sidebar
//
// Five top-level hubs with SF Symbol icons, plus Settings in the footer.
// Active rows use a solid macOS accent pill with white glyph and label.

/// Navigation hub item — 34pt, SF Symbol + 13pt title + optional trailing badge.
struct SidebarItemRow<Badge: View>: View {
    let title: String
    let icon: String
    let isSelected: Bool
    let rowHeight: CGFloat
    let action: () -> Void
    let badge: Badge

    @State private var hovered = false

    init(title: String, icon: String, isSelected: Bool, rowHeight: CGFloat = Metric.sidebarRow,
         action: @escaping () -> Void,
         @ViewBuilder badge: () -> Badge) {
        self.title = title
        self.icon = icon
        self.isSelected = isSelected
        self.rowHeight = rowHeight
        self.action = action
        self.badge = badge()
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: icon)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(isSelected ? Color.white : Palette.accent)
                    .frame(width: 18, alignment: .center)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? Color.white : Palette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                badge
            }
            .padding(.horizontal, 10)
            .frame(height: rowHeight)
            .background(
                RoundedRectangle(cornerRadius: Metric.control, style: .continuous)
                    .fill(background)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(Motion.rowHover, value: hovered)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    private var background: Color {
        if isSelected { return Palette.accent }
        return hovered ? Palette.surfaceRaised.opacity(0.65) : .clear
    }
}

extension SidebarItemRow where Badge == EmptyView {
    init(title: String, icon: String, isSelected: Bool, rowHeight: CGFloat = Metric.sidebarRow, action: @escaping () -> Void) {
        self.init(title: title, icon: icon, isSelected: isSelected, rowHeight: rowHeight, action: action) { EmptyView() }
    }
}

/// Counter at the trailing edge of a hub row — 11pt SF Mono.
///
/// Generic over the view model so each badge observes exactly one object: the
/// sidebar must not re-render because an unrelated scanner published a change.
struct SidebarCounter<VM: ObservableObject>: View {
    @ObservedObject var vm: VM
    let isSelected: Bool
    let value: (VM) -> String?

    init(vm: VM, isSelected: Bool = false, value: @escaping (VM) -> String?) {
        self.vm = vm
        self.isSelected = isSelected
        self.value = value
    }

    var body: some View {
        if let text = value(vm) {
            Text(text)
                .font(Typo.numeric(11, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? Color.white.opacity(0.88) : Palette.textTertiary)
                .lineLimit(1)
                .fixedSize()
        }
    }
}

// MARK: - Monogram
//
// The app mark: a "C" built from three interface strokes — top, left and bottom
// — forming a brace open to the right. White on solid accent, square ends, no
// gradient. The proportions are drawn for a 20pt tile: the glyph is
// half the tile, inset a quarter, with a stroke an eighth wide.

public struct Monogram: View {
    let size: CGFloat

    public init(size: CGFloat = 20) { self.size = size }

    public var body: some View {
        let glyph = size * 0.5
        let inset = size * 0.25
        let stroke = size * 0.125

        return ZStack(alignment: .topLeading) {
            Rectangle().fill(Palette.accent)
            Group {
                Rectangle().frame(width: glyph, height: stroke)
                    .offset(x: inset, y: inset)
                Rectangle().frame(width: stroke, height: glyph)
                    .offset(x: inset, y: inset)
                Rectangle().frame(width: glyph, height: stroke)
                    .offset(x: inset, y: inset + glyph - stroke)
            }
            .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.25, style: .continuous))
        .accessibilityHidden(true)
    }
}
