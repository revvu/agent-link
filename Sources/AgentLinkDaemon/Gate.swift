import Foundation

/// One lock per account name, held across awaits: connect, remove and open of the same account run one at a time,
/// so a removal never interleaves with a sign-in or a key replacement, and an open never reads half of either.
/// A sign-in, which waits on a person, is never queued behind: while one holds the lock, others are refused at once.
actor AccountGates {
    private var held: Set<String> = []
    private var signingIn: Set<String> = []
    private var waiting: [String: [(id: UUID, resume: CheckedContinuation<Bool, Never>)]] = [:]

    /// Takes the account's lock, waiting for whoever holds it. False, holding nothing, while a sign-in holds it or
    /// when the calling task is cancelled before the lock is handed over.
    func acquire(_ name: String) async -> Bool {
        if signingIn.contains(name) { return false }
        if held.insert(name).inserted { return true }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                if Task.isCancelled { c.resume(returning: false) } else { waiting[name, default: []].append((id, c)) }
            }
        } onCancel: {
            Task { await self.drop(name, id) }
        }
    }

    /// Takes the account's lock for a sign-in, only if it is free.
    func tryAcquireSignIn(_ name: String) -> Bool {
        guard held.insert(name).inserted else { return false }
        signingIn.insert(name)
        return true
    }

    /// Hands the lock to the next waiter, which then holds it, or frees it.
    func release(_ name: String) {
        signingIn.remove(name)
        if var queue = waiting[name], !queue.isEmpty {
            let next = queue.removeFirst()
            waiting[name] = queue.isEmpty ? nil : queue
            next.resume.resume(returning: true)
        } else {
            held.remove(name)
        }
    }

    /// How many calls wait for the account's lock.
    func waiters(_ name: String) -> Int { waiting[name]?.count ?? 0 }

    /// A cancelled waiter leaves the queue; one already handed the lock is not in it and keeps the lock.
    private func drop(_ name: String, _ id: UUID) {
        guard let i = waiting[name]?.firstIndex(where: { $0.id == id }) else { return }
        let gone = waiting[name]!.remove(at: i)
        if waiting[name]!.isEmpty { waiting[name] = nil }
        gone.resume.resume(returning: false)
    }
}
