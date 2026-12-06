import Foundation
import ButterTorrentNetworking

// A bounded, cancellable connector shared by tracker and discovery services.
actor PeerCandidateQueue<Item: Hashable & Sendable> {
	private let connect: @Sendable (Item) async -> Void
	private let maximumPending: Int
	private var pending = RingBuffer<Item>()
	private var queued: Set<Item> = []
	private var worker: Task<Void, Never>?
	private var closed = false
	private var resetting: Task<Void, Never>?
	init(maximumPending: Int = 2000, connect: @escaping @Sendable (Item) async -> Void) {
		precondition(maximumPending > 0); self.maximumPending = maximumPending; self.connect = connect
	}
	func enqueue(_ items: [Item]) {
		guard !closed, resetting == nil else { return }
		for item in items.shuffled() where !queued.contains(item) {
			if pending.count >= maximumPending, let oldest = pending.popFirst() { queued.remove(oldest) }; pending.append(item); queued.insert(item)
		}
		start()
	}
	func halt() { closed = true; worker?.cancel() }
	func stop() async { halt(); await worker?.value; worker = nil; pending.removeAll(); queued.removeAll() }
	func reset() async {
		if let resetting { await resetting.value; return }
		guard !closed else { return }
		worker?.cancel(); pending.removeAll(); queued.removeAll()
		let previous = worker, operation = Task { await previous?.value; self.resetFinished() }
		resetting = operation; await operation.value
	}
	private func resetFinished() { worker = nil; resetting = nil }
	private func start() {
		guard worker == nil, !closed, resetting == nil, !pending.isEmpty else { return }
		worker = Task { [weak self] in await self?.run() }
	}
	private func next() -> Item? {
		guard !closed, !Task.isCancelled, let item = pending.popLast() else { return nil }; queued.remove(item); return item
	}
	private func run() async {
		let connect = connect
		await withTaskGroup(of: Void.self) { group in
			for _ in 0..<2 { if let item = next() { group.addTask { await connect(item) } } }
			while await group.next() != nil {
				if Task.isCancelled { group.cancelAll(); break }
				if let item = next() { group.addTask { await connect(item) } }
			}
		}
		worker = nil; start()
	}
	deinit { worker?.cancel() }
}
