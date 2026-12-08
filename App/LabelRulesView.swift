import SwiftUI

/// One tag rule of an account (`protocol::Rule`): a query, or the legacy subject prefix, adds a tag.
struct LabelRule: Decodable, Equatable {
    var prefix: String?
    var query: String?
    let tag: String

    /// What the rule matches, as desktop words it.
    var condition: String {
        if let query, !query.isEmpty { return query }
        return "Subject starts with \"\(prefix ?? "")\" (legacy)"
    }

    var effect: String { "adds " + tag }

    /// Rules keyed by account name. Decoded without key conversion: the keys are account names.
    static func decode(_ data: Data) throws -> [String: [LabelRule]] {
        try JSONDecoder().decode([String: [LabelRule]].self, from: data)
    }
}

/// Read-only list of label rules; editing stays on the desktop.
struct LabelRulesView: View {
    let server: MailServer
    let onSessionExpired: (MailError) -> Void

    @State private var rules: [String: [LabelRule]] = [:]
    @State private var loaded = false
    @State private var error: String?

    private var accounts: [String] { rules.filter { !$0.value.isEmpty }.keys.sorted() }

    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(Color.nmError).listRowBackground(Color.nmPanel) }
            if loaded && accounts.isEmpty && error == nil {
                Text("No label rules.").foregroundStyle(Color.nmMuted).listRowBackground(Color.nmPanel)
            }
            ForEach(accounts, id: \.self) { name in
                Section {
                    ForEach(Array((rules[name] ?? []).enumerated()), id: \.offset) { _, rule in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(rule.condition).font(.system(size: 13, design: .monospaced))
                            Text(rule.effect).font(.system(size: 13)).foregroundStyle(Color.nmMuted)
                        }
                        .accessibilityElement(children: .combine)
                    }
                } header: {
                    HStack(spacing: 6) {
                        Circle().fill(MailStyle.accountColor(name)).frame(width: 8, height: 8)
                        Text(name)
                    }
                }
                .listRowBackground(Color.nmPanel)
            }
            Text("Edit rules on the desktop app")
                .font(.footnote).foregroundStyle(Color.nmMuted)
                .listRowBackground(Color.clear)
        }
        .nmScreenBackground()
        .navigationTitle("Label rules")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    @MainActor private func load() async {
        do {
            let (data, _) = try await server.request(["rules"])
            rules = try LabelRule.decode(data)
            error = nil
        } catch let failure as MailError {
            if failure.expired { onSessionExpired(failure) } else { error = failure.localizedDescription }
        } catch {
            self.error = "The label rules could not be read."
        }
        loaded = true
    }
}
