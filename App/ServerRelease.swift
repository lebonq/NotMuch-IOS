import Foundation

struct ServerRelease: Decodable {
    let version: String?

    func warning(expected: String, appVersion: String) -> String? {
        guard let version = version?.trimmingCharacters(in: .whitespacesAndNewlines),
              !version.isEmpty, version != expected else { return nil }
        return "iPhone app \(appVersion) was built for server \(expected). Connected server: \(version). Update the app or server to matching releases."
    }
}
