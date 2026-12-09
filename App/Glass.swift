import SwiftUI

/// Liquid Glass for controls the app draws itself (bottom bars, floating buttons), so they
/// match the system toolbars and tab bar. iOS 26 uses the real glass material; earlier
/// systems fall back to the bar material the system bars used there.
extension View {
    /// A floating glass surface in `shape`. Use it on the navigation layer only (bars and
    /// floating controls), never on mail content.
    @ViewBuilder func glassSurface<S: Shape>(in shape: S) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(Glass.regular, in: shape)
        } else {
            self
                .background(.bar, in: shape)
                .overlay(shape.stroke(Color.nmLine.opacity(0.6), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
        }
    }

    /// Groups neighbouring glass shapes so they blend and morph together on iOS 26.
    @ViewBuilder func glassGroup(spacing: CGFloat = 12) -> some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) { self }
        } else {
            self
        }
    }
}

/// A floating bar of icon buttons in a glass capsule, inset from the screen edges like the
/// iOS 26 tab bar and bottom toolbars.
struct GlassBar<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 0) { content }
            .padding(.horizontal, 6)
            .frame(height: 52)
            .glassSurface(in: Capsule())
            .glassGroup()
            .padding(.horizontal, 16)
            .padding(.bottom, 6)
    }
}

/// One icon button of a `GlassBar`: a 44 pt target, labelled for VoiceOver and UI tests.
struct GlassBarIcon: View {
    let systemImage: String
    @Environment(\.isEnabled) private var isEnabled

    init(_ systemImage: String) { self.systemImage = systemImage }

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 19, weight: .regular))
            .foregroundStyle(Color.nmText.opacity(isEnabled ? 1 : 0.35))
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
    }
}

/// The round accent-tinted floating action button (Compose), in prominent glass on iOS 26.
struct GlassActionButton: View {
    let title: String
    let systemImage: String
    /// Diameter of the round button.
    var size: CGFloat = 40
    let action: () -> Void

    var body: some View {
        if #available(iOS 26.0, *) {
            Button(action: action) {
                Image(systemName: systemImage)
                    .font(.title3.weight(.semibold))
                    // The glass style pads its label by about 6.5pt a side; size the label so the whole button is `size`.
                    .frame(width: size - 13, height: size - 13)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.circle)
            .tint(.accentColor)
            .accessibilityLabel(title)
        } else {
            Button(action: action) {
                Image(systemName: systemImage)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .background(Color.accentColor, in: Circle())
                    .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
            }
            .accessibilityLabel(title)
        }
    }
}
