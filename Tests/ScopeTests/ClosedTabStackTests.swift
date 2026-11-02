import Foundation
import Testing

@testable import Browser

private func record(_ host: String, index: Int = 0) -> ClosedTabRecord {
    ClosedTabRecord(
        url: URL(string: "https://\(host).example")!,
        title: host,
        index: index
    )
}

@Test
func stackIsLastInFirstOut() {
    var stack = ClosedTabStack()
    stack.push(record("a"))
    stack.push(record("b"))

    #expect(stack.pop()?.title == "b")
    #expect(stack.pop()?.title == "a")
    #expect(stack.pop() == nil)
}

@Test
func stackDropsOldestBeyondLimit() {
    var stack = ClosedTabStack(limit: 3)
    for host in ["a", "b", "c", "d"] {
        stack.push(record(host))
    }

    #expect(stack.count == 3)
    #expect(stack.pop()?.title == "d")
    #expect(stack.pop()?.title == "c")
    #expect(stack.pop()?.title == "b")
    #expect(stack.pop() == nil)
}

@Test
func stackStartsEmpty() {
    let stack = ClosedTabStack()
    #expect(stack.isEmpty)
    #expect(stack.count == 0)
}
