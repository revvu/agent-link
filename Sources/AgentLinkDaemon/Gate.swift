import Foundation

/// One lock per account name, held across awaits: connect, remove and open of the same account run one at a time,
/// so a removal never interleaves with a sign-in or a key replacement, and an open never reads half of either.
actor AccountGates {
    private var held: Set<String> = []
    private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]

    /// Takes the account's lock, waiting for whoever holds it.
    func acquire(_ name: String) async {
        if held.insert(name).inserted { return }
        await withCheckedContinuation { waiting[name, default: []].append($0) }
    }

    /// Takes the account's lock only if it is free.
    func tryAcquire(_ name: String) -> Bool {
        held.insert(name).inserted
    }

    /// Hands the lock to the next waiter, which then holds it, or frees it.
    func release(_ name: String) {
        if var queue = waiting[name], !queue.isEmpty {
            let next = queue.removeFirst()
            waiting[name] = queue.isEmpty ? nil : queue
            next.resume()
        } else {
            held.remove(name)
        }
    }
}
