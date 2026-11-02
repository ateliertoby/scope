import Foundation
import Testing

@testable import Browser

private let commands: [PaletteCandidate] = [
    PaletteCandidate(title: "新分頁", keywords: ["new", "tab"]),
    PaletteCandidate(title: "關閉分頁", keywords: ["close", "tab"]),
    PaletteCandidate(title: "重新載入", keywords: ["reload"]),
    PaletteCandidate(title: "切換到 Google", keywords: ["google.com"]),
    PaletteCandidate(title: "新視窗", keywords: ["window"])
]

@Test
func emptyQueryReturnsEverythingInOrder() {
    #expect(PaletteFilter.filter(commands, query: "") == [0, 1, 2, 3, 4])
    #expect(PaletteFilter.filter(commands, query: "   ") == [0, 1, 2, 3, 4])
}

@Test
func chinesePrefixMatches() {
    // 「新」：前綴符合的是 新分頁(0)、新視窗(4)；
    // 而「重新載入」(2) 也含「新」字，所以它會在 contains 組排最後。
    // 我最初把手寫的期望值寫成 [0, 4]，是測試幫我發現自己看漏了「重新」。
    #expect(PaletteFilter.filter(commands, query: "新") == [0, 4, 2])
    #expect(PaletteFilter.filter(commands, query: "關閉") == [1])
}

@Test
func keywordMatches() {
    // "tab" 命中 0、1 的關鍵字（標題沒有 "tab"）
    #expect(PaletteFilter.filter(commands, query: "tab") == [0, 1])
    #expect(PaletteFilter.filter(commands, query: "google.com") == [3])
}

@Test
func matchingIsCaseInsensitive() {
    #expect(PaletteFilter.filter(commands, query: "GOOGLE") == [3])
    #expect(PaletteFilter.filter(commands, query: "Reload") == [2])
}

@Test
func prefixRanksAboveTitleContainment() {
    let candidates = [
        PaletteCandidate(title: "開啟新視窗"),
        PaletteCandidate(title: "新分頁")
    ]
    // 「新」在前者只是包含、在後者是前綴 → 後者排前
    #expect(PaletteFilter.filter(candidates, query: "新") == [1, 0])
}

@Test
func titleRanksAboveKeywordMatch() {
    let candidates = [
        PaletteCandidate(title: "編輯設定", keywords: []),
        PaletteCandidate(title: "開啟偏好", keywords: ["設定"])
    ]
    #expect(PaletteFilter.filter(candidates, query: "設定") == [0, 1])
}

@Test
func noMatchReturnsEmpty() {
    #expect(PaletteFilter.filter(commands, query: "zzzz").isEmpty)
}

@Test
func leadingWhitespaceIsTrimmed() {
    #expect(PaletteFilter.filter(commands, query: "  reload " ) == [2])
}
