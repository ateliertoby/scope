import Foundation

/// 已關閉 tab 的記錄，供 ⌘⇧T 重開。
public struct ClosedTabRecord: Equatable, Sendable {
    public let url: URL
    public let title: String
    /// 關閉前在 strip 中的位置，重開時盡量插回原位。
    public let index: Int

    public init(url: URL, title: String, index: Int) {
        self.url = url
        self.title = title
        self.index = index
    }
}

/// 有上限的 LIFO 堆疊。
struct ClosedTabStack {

    private(set) var records: [ClosedTabRecord] = []
    let limit: Int

    init(limit: Int = 25) {
        self.limit = limit
    }

    var isEmpty: Bool { records.isEmpty }
    var count: Int { records.count }

    /// 推入並在超出上限時丟棄最舊的。
    mutating func push(_ record: ClosedTabRecord) {
        records.append(record)
        if records.count > limit {
            records.removeFirst(records.count - limit)
        }
    }

    mutating func pop() -> ClosedTabRecord? {
        records.popLast()
    }
}
