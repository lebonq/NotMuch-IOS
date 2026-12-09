import SwiftUI

// Shared building blocks for the iPhone screens. Colours come only from the NM* colorsets.

// MARK: Chrome modifiers

/// Applies the user's accent, appearance and the navy ground to a presented sheet.
/// Sheets do not reliably inherit the root tint, so every `.sheet` content uses `.nmSheetChrome()`.
private struct SheetChrome: ViewModifier {
    @AppStorage(AccentChoice.storageKey) private var accent = AccentChoice.default.rawValue
    @AppStorage("mail-appearance") private var theme = "system"

    func body(content: Content) -> some View {
        content
            .tint(AccentChoice(stored: accent).color)
            .preferredColorScheme(theme == "light" ? .light : theme == "dark" ? .dark : nil)
            .presentationBackground(Color.nmBackground)
    }
}

extension View {
    /// Tint + appearance + NMBackground presentation background for sheet content.
    func nmSheetChrome() -> some View { modifier(SheetChrome()) }

    /// Keeps the last row of a tab-root scroll view clear of the floating tab bar.
    /// Apply to the List/Form/ScrollView of every tab root (not to pushed screens that hide the bar).
    @ViewBuilder func nmClearsTabBar() -> some View {
        if #available(iOS 26, *) {
            self.contentMargins(.bottom, 64, for: .scrollContent)
        } else {
            self
        }
    }

    /// Inset 12pt-radius accent-soft plate for a selected row or chip.
    func nmSelectedPill(_ selected: Bool = true) -> some View {
        self.background {
            if selected {
                RoundedRectangle(cornerRadius: 12).fill(Color.nmAccentSoft).padding(.horizontal, 6)
            }
        }
    }
}

// MARK: State card

/// Empty / error / offline state: icon in an accent-soft disc, title, message and optional buttons.
struct NMStateCard: View {
    struct Action: Identifiable {
        let id = UUID()
        let title: String
        var prominent = false
        let run: () -> Void
        init(_ title: String, prominent: Bool = false, run: @escaping () -> Void) {
            self.title = title
            self.prominent = prominent
            self.run = run
        }
    }

    let systemImage: String
    let title: String
    var message: String? = nil
    var actions: [Action] = []

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 56, height: 56)
                .background(Color.nmAccentSoft, in: Circle())
                .accessibilityHidden(true)
            Text(title).font(.system(size: 17, weight: .semibold)).foregroundStyle(Color.nmText)
                .multilineTextAlignment(.center)
            if let message {
                Text(message).font(.system(size: 14)).foregroundStyle(Color.nmMuted)
                    .multilineTextAlignment(.center)
            }
            ForEach(actions) { action in
                Button(action: action.run) {
                    Text(action.title)
                        .font(.system(size: 15, weight: .semibold))
                        .frame(minWidth: 140, minHeight: 44)
                }
                .buttonStyle(NMPillButtonStyle(prominent: action.prominent))
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
    }
}

/// Pill button used by `NMStateCard`: filled accent when prominent, outlined otherwise.
struct NMPillButtonStyle: ButtonStyle {
    var prominent = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 20)
            .foregroundStyle(prominent ? Color.nmBackground : Color.accentColor)
            .background(prominent ? Color.accentColor : Color.nmRaised, in: Capsule())
            .overlay(Capsule().stroke(prominent ? Color.clear : Color.nmLine, lineWidth: 1))
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

// MARK: Bottom confirm sheet

/// Bottom sheet body: title, optional message and custom content, one filled 52pt primary button
/// (accent, or error red when `destructive`) and a quiet Cancel.
struct BottomConfirmSheet<Content: View>: View {
    let title: String
    var message: String? = nil
    let primaryTitle: String
    var destructive = false
    let onConfirm: () -> Void
    let onCancel: () -> Void
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.system(size: 20, weight: .bold)).foregroundStyle(Color.nmText)
            if let message {
                Text(message).font(.system(size: 14)).foregroundStyle(Color.nmMuted)
            }
            content()
            Button(action: onConfirm) {
                Text(primaryTitle)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(destructive ? Color.white : Color.nmBackground)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(destructive ? Color.nmError : Color.accentColor,
                                in: RoundedRectangle(cornerRadius: 14))
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
            Button("Cancel", action: onCancel)
                .font(.system(size: 16))
                .foregroundStyle(Color.nmMuted)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .padding(.horizontal, 20)
        .padding(.top, 24)
        .padding(.bottom, 8)
    }
}

private struct SheetHeight: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

extension View {
    /// Presents `sheet` as a bottom sheet whose single detent fits its content height.
    func nmFittedSheet<Sheet: View>(isPresented: Binding<Bool>, @ViewBuilder _ sheet: @escaping () -> Sheet) -> some View {
        modifier(FittedSheet(isPresented: isPresented, sheet: sheet))
    }

    /// Convenience: presents a `BottomConfirmSheet` (title, optional content, primary + Cancel).
    func bottomConfirmSheet<Content: View>(
        isPresented: Binding<Bool>, title: String, message: String? = nil,
        primaryTitle: String, destructive: Bool = false,
        onConfirm: @escaping () -> Void,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        nmFittedSheet(isPresented: isPresented) {
            BottomConfirmSheet(
                title: title, message: message, primaryTitle: primaryTitle, destructive: destructive,
                onConfirm: { isPresented.wrappedValue = false; onConfirm() },
                onCancel: { isPresented.wrappedValue = false },
                content: content
            )
        }
    }
}

extension View {
    /// `bottomConfirmSheet` without custom content.
    func bottomConfirmSheet(
        isPresented: Binding<Bool>, title: String, message: String? = nil,
        primaryTitle: String, destructive: Bool = false, onConfirm: @escaping () -> Void
    ) -> some View {
        bottomConfirmSheet(isPresented: isPresented, title: title, message: message, primaryTitle: primaryTitle,
                           destructive: destructive, onConfirm: onConfirm) { EmptyView() }
    }
}

private struct FittedSheet<Sheet: View>: ViewModifier {
    @Binding var isPresented: Bool
    let sheet: () -> Sheet
    @State private var height: CGFloat = 320

    func body(content: Content) -> some View {
        content.sheet(isPresented: $isPresented) {
            sheet()
                .background(GeometryReader { Color.clear.preference(key: SheetHeight.self, value: $0.size.height) })
                .onPreferenceChange(SheetHeight.self) { if $0 > 0 { height = $0 } }
                .presentationDetents([.height(height)])
                .presentationDragIndicator(.visible)
                .nmSheetChrome()
        }
    }
}

// MARK: Settings row

/// Settings list row: 32pt accent-soft icon tile, title, one-line description, chevron.
struct SettingsRow: View {
    let systemImage: String
    let title: String
    var detail: String? = nil

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 32, height: 32)
                .background(Color.nmAccentSoft, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 16)).foregroundStyle(Color.nmText)
                if let detail {
                    Text(detail).font(.system(size: 13)).foregroundStyle(Color.nmMuted).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.nmFaint)
                .accessibilityHidden(true)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

// MARK: Tri-state check

/// Whether a label is on none, all, or some of the selected messages.
enum TriState: Equatable {
    case off, on, mixed

    /// `tag` against the tag sets of each selected message. No messages means off.
    static func compute(tag: String, in messageTags: [Set<String>]) -> TriState {
        guard !messageTags.isEmpty else { return .off }
        let count = messageTags.filter { $0.contains(tag) }.count
        if count == 0 { return .off }
        return count == messageTags.count ? .on : .mixed
    }

    /// The state after a tap: mixed and off both become on, on becomes off.
    var toggled: TriState { self == .on ? .off : .on }
}

/// 48pt label row: coloured dot, name and a check ring showing off / on / mixed.
struct TriStateCheckRow: View {
    let name: String
    let dot: Color
    let state: TriState
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                Circle().fill(dot).frame(width: 12, height: 12)
                Text(name).font(.system(size: 16)).foregroundStyle(Color.nmText).lineLimit(1)
                Spacer(minLength: 8)
                ring
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityValue(state == .on ? "On" : state == .mixed ? "Some messages" : "Off")
        .accessibilityAddTraits(state == .off ? [] : .isSelected)
    }

    private var ring: some View {
        ZStack {
            Circle().stroke(state == .off ? Color.nmLine : Color.accentColor, lineWidth: 2)
            if state != .off {
                Circle().fill(Color.accentColor)
                Image(systemName: state == .on ? "checkmark" : "minus")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Color.nmBackground)
            }
        }
        .frame(width: 24, height: 24)
    }
}

// MARK: Toast

/// Short result text for the toast shown after a mail change, from the request path.
enum MutationToast {
    static let fallback = "Change applied"

    /// `["actions", "archive"]` reads "Archived"; `["tags"]` reads "Labels changed".
    static func message(forPath path: [String]) -> String {
        if path.first == "tags" { return "Labels changed" }
        guard path.first == "actions", path.count > 1 else { return fallback }
        switch path[1] {
        case "archive": return "Archived"
        case "trash": return "Moved to Trash"
        case "junk": return "Marked as junk"
        case "mark_read": return "Marked read"
        case "mark_unread": return "Marked unread"
        case "star": return "Starred"
        case "unstar": return "Star removed"
        default: return fallback
        }
    }
}

/// Floating glass card for the result of an action, in a fixed slot above the tab bar so it never
/// moves the list. The undo style carries an Undo button (the caller dismisses it after a few
/// seconds); the error style stays until its close button is tapped. VoiceOver announces it.
struct NMToast: View {
    let message: String
    var isError = false
    let onAction: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            if isError {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color.nmError)
                    .padding(.leading, 14)
                    .accessibilityHidden(true)
            }
            Text(message)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(isError ? Color.nmError : Color.nmText)
                .lineLimit(3)
                .padding(.leading, isError ? 4 : 16)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: onAction) {
                Group {
                    if isError {
                        Image(systemName: "xmark").font(.system(size: 14, weight: .bold))
                    } else {
                        Text("Undo").font(.system(size: 15, weight: .bold))
                    }
                }
                .foregroundStyle(isError ? Color.nmMuted : Color.accentColor)
                .frame(minWidth: 44, minHeight: 44)
                .padding(.horizontal, isError ? 0 : 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isError ? "Dismiss" : "Undo")
        }
        .frame(minHeight: 48)
        .glassSurface(in: RoundedRectangle(cornerRadius: 24))
        .accessibilityElement(children: .contain)
        .onAppear { UIAccessibility.post(notification: .announcement, argument: message) }
    }
}
