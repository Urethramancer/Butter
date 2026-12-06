import Foundation
import os

// One cancellable clock task serves a connection's open/read/write deadlines.
// Completing ordinary I/O removes an entry without cancelling/recreating its timer.
final class ConnectionDeadlines: @unchecked Sendable {
	enum Slot: UInt8, Equatable, Sendable { case open = 0, read = 1, write = 2 }
	private enum Key: Equatable {
		case slot(Slot)
		case uuid(UUID)
	}
	private struct Entry { let key: Key; let time: TimeInterval; let fail: @Sendable (Error) -> Void }
	private struct State {
		var entries: [Entry] = []
		var timer: Task<Void, Never>?
		var sleepingUntil: TimeInterval?
		var generation: UInt64 = 0
		var closed: Error?
	}
	private let state = OSAllocatedUnfairLock(initialState: State())
	private let clock: any TransportClock
	init(clock: any TransportClock) {
		self.clock = clock
		state.withLock { $0.entries.reserveCapacity(3) }
	}
	func insert(slot: Slot, timeout: TimeInterval, fail: @escaping @Sendable (Error) -> Void) throws {
		try insert(.slot(slot), timeout: timeout, fail: fail)
	}
	func remove(slot: Slot) { remove(.slot(slot)) }
	func insert(_ id: UUID, timeout: TimeInterval, fail: @escaping @Sendable (Error) -> Void) throws {
		try insert(.uuid(id), timeout: timeout, fail: fail)
	}
	func remove(_ id: UUID) { remove(.uuid(id)) }
	private func insert(_ key: Key, timeout: TimeInterval, fail: @escaping @Sendable (Error) -> Void) throws {
		guard timeout.isFinite, timeout > 0, timeout <= 86400 else { throw NetworkFailure.invalid("deadline") }
		let until = try time() + timeout
		let previous: Task<Void, Never>? = try state.withLock { state in
			if let closed = state.closed { throw closed }
			guard !state.entries.contains(where: { $0.key == key }), state.entries.count < 3 else {
				throw NetworkFailure.limit("connection deadlines")
			}
			state.entries.append(Entry(key: key, time: until, fail: fail))
			guard state.sleepingUntil == nil || until < state.sleepingUntil! else { return nil }
			let previous = state.timer; state.generation &+= 1; let epoch = state.generation
			state.sleepingUntil = until
			state.timer = Task { [self] in await run(epoch) }
			return previous
		}
		previous?.cancel()
	}
	private func remove(_ key: Key) {
		state.withLock { state in
			if let index = state.entries.firstIndex(where: { $0.key == key }) {
				state.entries.remove(at: index)
			}
		}
	}
	func close(_ error: Error) {
		close(error, epoch: nil)
	}
	private func close(_ error: Error, epoch: UInt64?) {
		let pending = state.withLock { state -> (Task<Void, Never>?, [Entry]) in
			guard state.closed == nil, epoch == nil || epoch == state.generation else { return (nil, []) }
			state.closed = error; state.generation &+= 1
			let pending = state.entries, previous = state.timer
			state.entries.removeAll(keepingCapacity: false); state.timer = nil; state.sleepingUntil = nil
			return (previous, pending)
		}
		pending.0?.cancel()
		for entry in pending.1 { entry.fail(error) }
	}
	private func run(_ epoch: UInt64) async {
		while !Task.isCancelled {
			let until: TimeInterval? = state.withLock { state in
				guard state.closed == nil, state.generation == epoch else { return nil }
				guard var next = state.entries.first?.time else { state.timer = nil; state.sleepingUntil = nil; return nil }
				for entry in state.entries.dropFirst() where entry.time < next { next = entry.time }
				state.sleepingUntil = next; return next
			}
			guard let until else { return }
			do {
				let remaining = until - (try time())
				if remaining > 0 { try await clock.sleep(for: remaining) }
				let now = try time()
				let expired: [Entry] = state.withLock { state in
					guard state.generation == epoch, state.closed == nil else { return [] }
					var expired: [Entry] = []
					var kept: [Entry] = []
					for entry in state.entries {
						if entry.time <= now { expired.append(entry) } else { kept.append(entry) }
					}
					state.entries = kept
					state.sleepingUntil = nil
					return expired
				}
				for entry in expired { entry.fail(NetworkFailure.timedOut) }
			} catch {
				// A superseded timer must never fail the replacement's operations.
				close(error, epoch: epoch); return
			}
		}
	}
	private func time() throws -> TimeInterval {
		let now = clock.now()
		guard now.isFinite else { throw NetworkFailure.invalid("deadline clock") }; return now
	}
}
