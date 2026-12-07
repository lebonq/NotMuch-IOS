import SwiftUI

struct TagBadge: View {
    let name: String
    let override: String?

    var body: some View {
        let rgb = configuredColor ?? generatedColor
        let red = Double((rgb >> 16) & 255) / 255
        let green = Double((rgb >> 8) & 255) / 255
        let blue = Double(rgb & 255) / 255
        let luminance = 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
        let useBlack = (luminance + 0.05) / 0.05 >= 1.05 / (luminance + 0.05)

        Text(name)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(useBlack ? Color.black : Color.white)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color(red: red, green: green, blue: blue), in: Capsule())
    }

    var resolvedColor: UInt32 { configuredColor ?? generatedColor }

    private var configuredColor: UInt32? {
        guard let override else { return nil }
        let hex = override.hasPrefix("#") ? override.dropFirst() : override[...]
        guard [6, 8].contains(hex.utf8.count),
              hex.utf8.allSatisfy({ "0123456789abcdefABCDEF".utf8.contains($0) }) else {
            return nil
        }
        return UInt32(hex.prefix(6), radix: 16)
    }

    // Match core::TagColor::generate and the PWA over the UTF-8 bytes.
    private var generatedColor: UInt32 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in name.utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x100000001b3
        }
        hash ^= hash >> 33
        hash = hash &* 0xff51afd7ed558ccd
        hash ^= hash >> 33
        func channel(_ shift: Int) -> UInt32 {
            48 + UInt32(((hash >> shift) & 255) * 175 / 255)
        }
        return channel(0) << 16 | channel(8) << 8 | channel(16)
    }

    private func linear(_ channel: Double) -> Double {
        channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
    }
}
