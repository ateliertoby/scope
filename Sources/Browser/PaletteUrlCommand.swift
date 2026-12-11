import Foundation

/// 命令面板的「前往網址」候選。只收 `OmniboxInput.parse` 判定為網址的輸入；
/// 用 `url(for:)` 會把每個查詢都變成搜尋網址，蓋過命令。
public enum PaletteUrlCommand {

    public struct Target: Equatable, Sendable {
        public let url: URL
        public let title: String
        /// 真正會載入的網址（`example.com` → `https://example.com`）。
        public let subtitle: String
    }

    private static let maxLength = 2048

    public static func target(for raw: String) -> Target? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maxLength else { return nil }
        guard let parsed = OmniboxInput.parse(trimmed), case .url(let url) = parsed else {
            return nil
        }
        return Target(url: url, title: "前往 \(trimmed)", subtitle: url.absoluteString)
    }
}
