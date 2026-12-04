import SwiftUI

/// Placeholder; replaced by the full search screen in a later update.
struct SearchView: View {
    let server: MailServer
    let tagColors: [String: String]
    let onSessionExpired: (MailError) -> Void

    var body: some View {
        NavigationStack {
            Text("Search is coming in the next update")
                .foregroundStyle(Color.nmMuted)
                .navigationTitle("Search")
        }
    }
}
