import Foundation

/// Actor-owned FIFO for operations that must stay mutually exclusive across
/// suspension points (e.g. finishing a movie while append is suspended).
/// Neither entering nor leaving blocks a thread.
package final class OperationGate {
    private var occupied = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    package init() {}

    package nonisolated(nonsending) func enter() async {
        if occupied {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            occupied = true
        }
    }

    package func leave() {
        if waiters.isEmpty { occupied = false } else { waiters.removeFirst().resume() }
    }
}
