import SwiftUI
import UIKit

/// Pure helpers for `#rrggbb` label colors, shared by the color picker and tests.
enum LabelHex {
    /// Returns lowercase `#rrggbb` for `rrggbb` or `#rrggbb` input (case-insensitive), else nil.
    static func normalize(_ input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespaces)
        let digits = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        guard digits.utf8.count == 6,
              digits.utf8.allSatisfy({ "0123456789abcdefABCDEF".utf8.contains($0) }) else { return nil }
        return "#" + digits.lowercased()
    }

    static func string(red: Double, green: Double, blue: Double) -> String {
        func byte(_ value: Double) -> Int { Int((min(max(value, 0), 1) * 255).rounded()) }
        return String(format: "#%02lx%02lx%02lx", byte(red), byte(green), byte(blue))
    }

    /// Channels in 0...1, or nil for an invalid string.
    static func components(_ input: String) -> (red: Double, green: Double, blue: Double)? {
        guard let hex = normalize(input), let value = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        return (
            Double((value >> 16) & 255) / 255,
            Double((value >> 8) & 255) / 255,
            Double(value & 255) / 255
        )
    }

    static func color(_ input: String) -> Color? {
        guard let parts = components(input) else { return nil }
        return Color(red: parts.red, green: parts.green, blue: parts.blue)
    }

    static func string(_ color: Color) -> String {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return string(red: Double(red), green: Double(green), blue: Double(blue))
    }
}

/// Pure helpers for label name lists.
enum LabelCatalog {
    /// Union of the lists without empty names, sorted case-insensitively.
    static func merge(_ lists: [String]...) -> [String] {
        Set(lists.joined().filter { !$0.isEmpty }).sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
    }

    /// Names containing the trimmed query, ignoring case; all names for a blank query.
    static func filter(_ names: [String], query: String) -> [String] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return names }
        return names.filter { $0.localizedCaseInsensitiveContains(needle) }
    }
}

/// Request and response shapes of the label management routes.
enum LabelContract {
    struct RenameRequest: Encodable {
        let source: String
        let destination: String
    }

    struct RenamePreview: Decodable {
        let token: String
        let expiresInSeconds: Int
        let affected: Int
        let destinationCount: Int
        let overlap: Int
        let colorCollision: Bool
        var needsMerge: Bool { destinationCount > 0 }
    }

    /// `color` is "source" or "destination" and only sent on a color collision.
    struct RenameApply: Encodable {
        let token: String
        let confirm: Bool
        let merge: Bool
        let color: String?
    }

    struct Operation: Decodable {
        let id: String
        let state: String
        let error: String?
    }

    struct CountEntry: Decodable {
        let name: String
        let total: Int?
        let error: String?
    }

    struct Metadata: Decodable {
        let queries: [CountEntry]
    }

    /// Tag and color names are data: build bodies with JSONSerialization so key
    /// strategies never rewrite them.
    static func preferencesPatch(colors: [String: String]?, hidden: [String]?) throws -> Data {
        var patch: [String: Any] = [:]
        if let colors { patch["tag_colors"] = colors }
        if let hidden { patch["hidden_tags"] = hidden }
        return try JSONSerialization.data(withJSONObject: patch, options: [.sortedKeys])
    }

    static func countsBody(tags: [String]) throws -> Data {
        let queries = tags.enumerated().map { index, tag -> [String: String] in
            ["name": "q\(index)", "query": "tag:" + quoted(tag)]
        }
        let body: [String: Any] = ["account": NSNull(), "queries": queries, "labels": [String]()]
        return try JSONSerialization.data(withJSONObject: body)
    }

    static func quoted(_ tag: String) -> String {
        let plain = !tag.isEmpty && tag.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" || $0 == "."
        }
        return plain ? tag : "\"" + tag.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    struct Preferences {
        var version: String
        var colors: [String: String]
        var hidden: [String]

        /// Reads `tag_colors` (or legacy `custom_tags`) and `hidden_tags` without key conversion.
        static func parse(_ data: Data, version: String) -> Preferences? {
            guard let document = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            let colors = (document["tag_colors"] as? [String: String])
                ?? (document["custom_tags"] as? [String: String]) ?? [:]
            let hidden = (document["hidden_tags"] as? [String]) ?? []
            return Preferences(version: version, colors: colors, hidden: hidden)
        }
    }
}

struct LabelManagementView: View {
    let server: MailServer
    let onChange: () async -> Void
    let onSessionExpired: (MailError) -> Void

    @State private var tags: [String] = []
    @State private var preferences: LabelContract.Preferences?
    @State private var counts: [String: Int] = [:]
    @State private var error: String?
    @State private var notice: String?
    @State private var busy = false
    @State private var loaded = false
    @State private var query = ""
    @State private var offline = false
    @State private var savedColors: [String: String] = [:]

    private var colors: [String: String] { preferences?.colors ?? savedColors }
    private var names: [String] { LabelCatalog.merge(tags, Array(colors.keys)) }
    private var shownNames: [String] { LabelCatalog.filter(names, query: query) }
    private var userNames: [String] { shownNames.filter { !MailStyle.systemTags.contains($0) } }
    private var systemNames: [String] { shownNames.filter { MailStyle.systemTags.contains($0) } }
    private var allUserCount: Int { names.filter { !MailStyle.systemTags.contains($0) }.count }
    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    @ViewBuilder private func labelRow(_ name: String) -> some View {
        if preferences != nil {
            NavigationLink {
                LabelInlineEditor(
                    server: server, name: name,
                    color: preferences?.colors[name],
                    hidden: preferences?.hidden.contains(name) == true,
                    otherLabels: names.filter { $0 != name && !MailStyle.systemTags.contains($0) },
                    onSave: { color, hidden in await saveAppearance(name, color: color, hidden: hidden) },
                    onRenamed: {
                        notice = "Label renamed."
                        await load()
                        await onChange()
                    },
                    onSessionExpired: onSessionExpired
                )
            } label: { labelRowContent(name) }
            .listRowInsets(Self.denseInsets)
        } else {
            labelRowContent(name).listRowInsets(Self.denseInsets)
        }
    }

    /// No extra vertical padding: the 44pt row content sets the height.
    private static let denseInsets = EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16)

    private func labelRowContent(_ name: String) -> some View {
        HStack {
            TagBadge(name: name, override: colors[name])
            Spacer()
            if preferences?.hidden.contains(name) == true {
                Image(systemName: "eye.slash").foregroundStyle(Color.nmMuted)
                    .accessibilityLabel("Hidden")
            }
            if let count = counts[name] {
                Text("\(count)").font(.system(size: 13).monospacedDigit()).foregroundStyle(Color.nmMuted)
            }
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(Color.nmError) }
            if let notice { Text(notice).foregroundStyle(Color.nmMuted) }
            if offline && preferences == nil {
                Text("Offline \u{2014} showing saved labels. Editing needs a connection.")
                    .foregroundStyle(Color.nmMuted)
            }
            Section {
                ForEach(userNames, id: \.self) { name in
                    labelRow(name)
                }
            } header: {
                SectionHeader("Labels \u{00B7} \(allUserCount)")
            }
            if !systemNames.isEmpty {
                Section {
                    ForEach(systemNames, id: \.self) { name in
                        HStack {
                            TagBadge(name: name, override: nil)
                            Spacer()
                            Image(systemName: "lock.fill").font(.caption).foregroundStyle(Color.nmFaint)
                        }
                        .frame(minHeight: 44)
                        .opacity(0.5)
                        .listRowInsets(Self.denseInsets)
                    }
                } header: {
                    SectionHeader("System")
                }
            }
            Text("Shared by every account \u{00B7} changes apply to all messages")
                .font(.footnote).foregroundStyle(Color.nmMuted)
            if loaded && names.isEmpty { Text("No labels yet.").foregroundStyle(.secondary) }
            else if !trimmedQuery.isEmpty && shownNames.isEmpty {
                Text("No label matches \u{201C}\(trimmedQuery)\u{201D}.").foregroundStyle(.secondary)
            }
        }
        .nmScreenBackground()
        .listSectionSpacing(.compact)
        .environment(\.defaultMinListRowHeight, 44)
        .navigationTitle("Labels")
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search labels")
        .disabled(busy)
        .refreshable { await load() }
        .task { await load() }
    }

    @MainActor private func load() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        error = nil
        if tags.isEmpty, let saved = await ConversationCache.shared.catalog(session: server.token) {
            tags = saved.labels ?? []
            savedColors = saved.tagColors
            loaded = true
        }
        do {
            let fresh: [String] = try await server.get(["tags"])
            tags = fresh
            try await loadPreferences()
            offline = false
            loaded = true
            if var saved = await ConversationCache.shared.catalog(session: server.token) {
                saved.labels = LabelCatalog.merge(fresh)
                try? await ConversationCache.shared.storeCatalog(saved, session: server.token)
            }
        } catch {
            if OfflineMailbox.isUnreachable(error) { offline = true }
            else { present(error) }
        }
        await loadCounts()
    }

    @MainActor private func loadPreferences() async throws {
        let (data, response) = try await server.request(["preferences"])
        guard let version = response.value(forHTTPHeaderField: "ETag"),
              let loaded = LabelContract.Preferences.parse(data, version: version) else {
            throw MailError("The server did not return a preferences version. Check server compatibility.")
        }
        preferences = loaded
    }

    /// Counts are optional decoration: failures leave the numbers blank.
    @MainActor private func loadCounts() async {
        let list = names
        guard !list.isEmpty else { return }
        do {
            let (data, _) = try await server.request(
                ["search", "metadata"], method: "POST", body: LabelContract.countsBody(tags: list)
            )
            let metadata = try MailServer.decode(LabelContract.Metadata.self, from: data)
            guard metadata.queries.count == list.count else { return }
            var next: [String: Int] = [:]
            for (index, entry) in metadata.queries.enumerated() {
                if let total = entry.total { next[list[index]] = total }
            }
            counts = next
        } catch {}
    }

    /// Saves color and/or hidden state. Returns true when the server accepted the write.
    @MainActor private func saveAppearance(_ name: String, color: String?, hidden: Bool) async -> Bool {
        guard !busy else { return false }
        busy = true
        defer { busy = false }
        error = nil
        notice = nil
        do {
            guard let current = preferences else { throw MailError("Refresh labels before editing.") }
            var colors: [String: String]?
            if current.colors[name] != color {
                var next = current.colors
                next[name] = color
                colors = next
            }
            var hiddenTags: [String]?
            if current.hidden.contains(name) != hidden {
                var next = current.hidden.filter { $0 != name }
                if hidden { next.append(name) }
                hiddenTags = next
            }
            if colors == nil && hiddenTags == nil { return true }
            do {
                let (data, _) = try await server.request(
                    ["preferences"], method: "PUT",
                    body: LabelContract.preferencesPatch(colors: colors, hidden: hiddenTags),
                    headers: ["If-Match": current.version, "Idempotency-Key": UUID().uuidString.lowercased()]
                )
                let result = try MailServer.decode(OperationStatus.self, from: data)
                guard result.state == "succeeded" else {
                    throw MailError(result.error ?? "The label settings could not be saved.")
                }
            } catch let failure as MailError where failure.isConflict {
                try? await loadPreferences()
                throw MailError(
                    "Labels changed on the server, so nothing was saved. The current colors are shown; edit again. "
                        + failure.message
                )
            }
            try await loadPreferences()
            notice = "Label settings saved."
            await onChange()
            return true
        } catch {
            present(error)
            return false
        }
    }

    @MainActor private func present(_ failure: Error) {
        if let failure = failure as? MailError, failure.expired { onSessionExpired(failure) }
        else { error = failure.localizedDescription }
    }
}

/// Pushed "Edit label" screen: live preview chip, colour swatches, hex field, visibility and a
/// Manage section for rename and merge.
private struct LabelInlineEditor: View {
    let server: MailServer
    let name: String
    let color: String?
    let hidden: Bool
    let otherLabels: [String]
    let onSave: (String?, Bool) async -> Bool
    let onRenamed: () async -> Void
    let onSessionExpired: (MailError) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var hex = ""
    @State private var isHidden = false
    @State private var saving = false

    private static let palette = [
        "#e5484d", "#f76b15", "#f5b700", "#30a46c", "#12a594", "#3e63dd", "#8e4ec6", "#6b7280"
    ]

    private var chosen: String? { LabelHex.normalize(hex) }

    var body: some View {
        Form {
            Section {
                HStack {
                    Spacer()
                    TagBadge(name: name, override: chosen)
                        .scaleEffect(1.3)
                        .frame(minHeight: 44)
                    Spacer()
                }
                .listRowBackground(Color.nmPanel)
                .accessibilityLabel("Preview of \(name)")
            } header: { SectionHeader("Preview") }
            Section {
                HStack {
                    Text("Name").foregroundStyle(Color.nmMuted)
                    Spacer()
                    Text(name).foregroundStyle(Color.nmText)
                }
                .frame(minHeight: 44)
                .listRowBackground(Color.nmPanel)
            }
            Section {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 8)], spacing: 8) {
                    ForEach(Self.palette, id: \.self) { swatch in
                        Button { hex = swatch } label: {
                            Circle()
                                .fill(LabelHex.color(swatch) ?? Color.nmMuted)
                                .frame(width: 36, height: 36)
                                .overlay {
                                    if chosen == swatch {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 14, weight: .bold)).foregroundStyle(.white)
                                    }
                                }
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Colour \(swatch)")
                        .accessibilityAddTraits(chosen == swatch ? .isSelected : [])
                    }
                }
                .listRowBackground(Color.nmPanel)
                TextField("#rrggbb", text: $hex)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.system(size: 15))
                    .nmListField()
                Button("Pick automatically") { hex = "" }
                    .foregroundStyle(Color.accentColor)
                    .frame(minHeight: 44, alignment: .leading)
                    .disabled(hex.isEmpty)
                    .listRowBackground(Color.nmPanel)
                Toggle("Hide from lists", isOn: $isHidden)
                    .frame(minHeight: 44)
                    .listRowBackground(Color.nmPanel)
            } header: { SectionHeader("Colour") }
            Section {
                Button {
                    Task {
                        saving = true
                        _ = await onSave(chosen, isHidden)
                        saving = false
                    }
                } label: {
                    Text("Save").frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(NMPillButtonStyle(prominent: true))
                .disabled(saving || (!hex.isEmpty && chosen == nil))
                .listRowBackground(Color.clear)
            }
            Section {
                NavigationLink {
                    renameView(.rename)
                } label: { manageRow("pencil", "Rename\u{2026}", "Change the label on every message") }
                NavigationLink {
                    renameView(.merge)
                } label: { manageRow("arrow.triangle.merge", "Merge into\u{2026}", "Fold this label into another one") }
            } header: { SectionHeader("Manage") }
        }
        .nmScreenBackground()
        .navigationTitle("Edit label")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            hex = color ?? ""
            isHidden = hidden
        }
    }

    private func manageRow(_ icon: String, _ title: String, _ detail: String) -> some View {
        SettingsRow(systemImage: icon, title: title, detail: detail)
            .listRowBackground(Color.nmPanel)
    }

    private func renameView(_ mode: RenameLabelView.Mode) -> some View {
        RenameLabelView(
            server: server, source: name, mode: mode, otherLabels: otherLabels,
            onDone: { await onRenamed(); dismiss() },
            onSessionExpired: onSessionExpired
        )
    }
}

private struct RenameLabelView: View {
    enum Mode { case rename, merge }

    let server: MailServer
    let source: String
    var mode: Mode = .rename
    var otherLabels: [String] = []
    let onDone: () async -> Void
    let onSessionExpired: (MailError) -> Void

    @State private var destination = ""
    @State private var version: String?
    @State private var preview: LabelContract.RenamePreview?
    @State private var previewed: String?
    @State private var mergeConsent = false
    @State private var showConfirm = false
    @State private var colorChoice = "source"
    @State private var error: String?
    @State private var status: String?
    @State private var busy = false

    private var trimmed: String { destination.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var canApply: Bool {
        guard let preview, previewed == trimmed else { return false }
        return !preview.needsMerge || mergeConsent
    }

    var body: some View {
        Form {
            if let error { Text(error).foregroundStyle(.red) }
            if let status { Text(status).foregroundStyle(.secondary) }
            Section {
                TextField(mode == .merge ? "Existing label to merge into" : "New label name", text: $destination)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .nmListField()
                if mode == .merge {
                    ForEach(LabelCatalog.filter(otherLabels, query: trimmed).prefix(6), id: \.self) { label in
                        Button { destination = label } label: {
                            TagBadge(name: label, override: nil).frame(minHeight: 44)
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(Color.nmPanel)
                    }
                }
                HStack(spacing: 10) {
                    TagBadge(name: source, override: nil)
                    Image(systemName: "arrow.right").foregroundStyle(Color.nmMuted)
                    TagBadge(name: trimmed.isEmpty ? "\u{2026}" : trimmed, override: nil)
                    Spacer()
                }
                .frame(minHeight: 44)
                .listRowBackground(Color.nmPanel)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(source) becomes \(trimmed.isEmpty ? "unset" : trimmed)")
                Label(
                    mode == .merge
                        ? "Merging changes the tag on every message in every account"
                        : "Renaming changes the tag on every message in every account",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.system(size: 13))
                .foregroundStyle(Color.nmWarn)
                .listRowBackground(Color.nmPanel)
                Button { Task { await runPreview() } } label: { Text("Review").nmSecondaryButton() }
                    .buttonStyle(.borderless)
                    .disabled(trimmed.isEmpty || trimmed == source || busy)
            } header: {
                SectionHeader(mode == .merge ? "Merge \"\(source)\" into" : "New name for \"\(source)\"")
            }
            if let preview, previewed == trimmed {
                Section("Preview") {
                    Text("\(preview.affected) messages carry \"\(source)\" and will change.")
                    Text("\"\(trimmed)\" is already on \(preview.destinationCount) messages.")
                    Text("\(preview.overlap) messages already have both labels.")
                    if preview.colorCollision {
                        Text("Both labels have a custom color.").foregroundStyle(.orange)
                        Picker("Keep the color of", selection: $colorChoice) {
                            Text("\"\(source)\" (source)").tag("source")
                            Text("\"\(trimmed)\" (destination)").tag("destination")
                        }
                    }
                }
                Section("Confirm") {
                    if preview.needsMerge {
                        Toggle("Merge into the existing label \"\(trimmed)\"", isOn: $mergeConsent)
                    }
                    Button(mode == .merge ? "Merge" : "Rename", role: .destructive) { showConfirm = true }
                        .frame(minHeight: 44)
                        .disabled(!canApply || busy)
                }
            }
        }
        .bottomConfirmSheet(
            isPresented: $showConfirm,
            title: mode == .merge ? "Merge \"\(source)\"?" : "Rename \"\(source)\"?",
            message: "This changes the tag on every message in every account.",
            primaryTitle: mode == .merge ? "Merge into \"\(trimmed)\"" : "Rename to \"\(trimmed)\"",
            destructive: true,
            onConfirm: { if let preview { Task { await apply(preview) } } }
        ) {
            HStack(spacing: 10) {
                TagBadge(name: source, override: nil)
                Image(systemName: "arrow.right").foregroundStyle(Color.nmMuted)
                TagBadge(name: trimmed, override: nil)
            }
        }
        .nmScreenBackground()
        .navigationTitle(mode == .merge ? "Merge label" : "Rename label")
        .navigationBarTitleDisplayMode(.inline)
        .disabled(busy)
    }

    @MainActor private func runPreview() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        error = nil
        status = nil
        preview = nil
        previewed = nil
        mergeConsent = false
        do {
            let (_, versionResponse) = try await server.request(["preferences"])
            guard let current = versionResponse.value(forHTTPHeaderField: "ETag") else {
                throw MailError("The server did not return a preferences version. Check server compatibility.")
            }
            let target = trimmed
            let (data, _) = try await server.request(
                ["tags", "rename", "preview"], method: "POST",
                body: MailServer.json(LabelContract.RenameRequest(source: source, destination: target)),
                headers: ["If-Match": current]
            )
            preview = try MailServer.decode(LabelContract.RenamePreview.self, from: data)
            version = current
            previewed = target
        } catch { present(error) }
    }

    @MainActor private func apply(_ reviewed: LabelContract.RenamePreview) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        error = nil
        status = nil
        do {
            guard let version else { throw MailError("Preview the rename again.") }
            let body = LabelContract.RenameApply(
                token: reviewed.token, confirm: true,
                merge: reviewed.needsMerge && mergeConsent,
                color: reviewed.colorCollision ? colorChoice : nil
            )
            let (data, _) = try await server.request(
                ["tags", "rename"], method: "POST", body: MailServer.json(body),
                headers: ["If-Match": version, "Idempotency-Key": UUID().uuidString.lowercased()]
            )
            var operation = try MailServer.decode(LabelContract.Operation.self, from: data)
            var attempts = 0
            while operation.state == "accepted" || operation.state == "running", attempts < 60 {
                status = "Renaming..."
                try await Task.sleep(for: .seconds(1))
                let (polled, _) = try await server.request(["operations", operation.id])
                operation = try MailServer.decode(LabelContract.Operation.self, from: polled)
                attempts += 1
            }
            switch operation.state {
            case "succeeded":
                await onDone()
            case "accepted", "running":
                throw MailError("The rename is still running. Reload labels later. Reference \(operation.id).")
            default:
                throw MailError(
                    "Rename \(operation.state). \(operation.error ?? "Review the labels before retrying.") Reference \(operation.id)."
                )
            }
        } catch {
            if let failure = error as? MailError, failure.isConflict {
                preview = nil
                previewed = nil
                self.error = failure.message + " Preview the rename again."
            } else {
                present(error)
            }
        }
    }

    @MainActor private func present(_ failure: Error) {
        if let failure = failure as? MailError, failure.expired { onSessionExpired(failure) }
        else { error = failure.localizedDescription }
    }
}
