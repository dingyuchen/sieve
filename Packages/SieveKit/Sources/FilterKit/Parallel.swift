import Foundation

/// `(0..<count).map(body)`, with the calls spread over the CPU's cores. Results keep their order.
func concurrentMap<T: Sendable>(_ count: Int, _ body: @Sendable (Int) -> T) -> [T] {
    let results = LockedResults<T>(count: count)
    DispatchQueue.concurrentPerform(iterations: count) { i in
        results.set(i, body(i))
    }
    return results.values
}

/// Splits `0..<count` into ranges of at most `pieceSize` and calls `body` on each range in
/// parallel. Results keep the ranges' order.
func concurrentPieces<T: Sendable>(count: Int, pieceSize: Int, _ body: @Sendable (Range<Int>) -> T) -> [T] {
    let ranges = stride(from: 0, to: count, by: pieceSize).map { $0..<min(count, $0 + pieceSize) }
    return concurrentMap(ranges.count) { body(ranges[$0]) }
}

/// Runs `first` and `second` at the same time and returns both results.
public func concurrently<A: Sendable, B: Sendable>(_ first: @Sendable () -> A, _ second: @Sendable () -> B) -> (A, B) {
    let a = LockedResults<A>(count: 1), b = LockedResults<B>(count: 1)
    DispatchQueue.concurrentPerform(iterations: 2) { i in
        if i == 0 { a.set(0, first()) } else { b.set(0, second()) }
    }
    return (a.values[0], b.values[0])
}

/// One slot per task, written from several threads.
private final class LockedResults<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var slots: [T?]

    init(count: Int) { slots = Array(repeating: nil, count: count) }

    func set(_ index: Int, _ value: T) { lock.withLock { slots[index] = value } }

    /// Every slot's value; call once all tasks are done.
    var values: [T] { lock.withLock { slots.map { $0! } } }
}
