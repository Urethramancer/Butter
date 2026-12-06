import Foundation
import os
import ButterTorrentStorage

public struct TransferResourceSnapshot: Sendable {
	public let diskOperations: Int
	public let waitingDiskOperations: Int
	public let cachedBytes: Int
	public let loadingBytes: Int
}

/// TransferResources bounds disk admission and immutable upload caches across transfers.
public final class TransferResources: Sendable {
	public static let shared = try! TransferResources()
	let disk: TransferPermits
	let web = TransferPermits(3)
	let pieces: SharedPieceCache
	let writeBuffers = DownloadWriteBufferBudget()
	public init(maximumDiskOperations: Int = 8, maximumCachedBytes: Int = 64 * 1024 * 1024) throws {
		guard (1...64).contains(maximumDiskOperations), (16 * 1024 * 1024...256 * 1024 * 1024).contains(maximumCachedBytes) else { throw PeerFailure.invalid("session resource limits") }
		disk = TransferPermits(maximumDiskOperations); pieces = SharedPieceCache(limit: maximumCachedBytes)
	}
	public func snapshot() async -> TransferResourceSnapshot {
		let active = disk.activeCount, waiting = disk.waitingCount
		let (cached, loading) = await pieces.usage
		return TransferResourceSnapshot(diskOperations: active, waitingDiskOperations: waiting, cachedBytes: cached, loadingBytes: loading)
	}
}

// Closing one transfer must cancel its own admission without closing the session budget.
final class TransferDiskScope: @unchecked Sendable {
	private let local = TransferPermits()
	private let shared: TransferPermits
	private let closed = OSAllocatedUnfairLock(initialState: false)
	init(resources: TransferResources) { shared = resources.disk }
	func acquire(isolation: isolated (any Actor)? = #isolation) async throws {
		try await local.acquire()
		do {
			try await shared.acquire()
			if closed.withLock({ $0 }) || Task.isCancelled {
				shared.releaseSync()
				if Task.isCancelled { throw CancellationError() }; throw PeerFailure.closed
			}
		} catch { local.releaseSync(); throw error }
	}
	func release(isolation: isolated (any Actor)? = #isolation) async { shared.releaseSync(); local.releaseSync() }
	func close(isolation: isolated (any Actor)? = #isolation) async { closed.withLock { $0 = true }; local.closeSync() }
}

final class PieceCacheOwner: @unchecked Sendable {
	let id = UUID()
	private let lock = NSLock()
	private var stopped = false
	var closed: Bool { lock.withLock { stopped } }
	func close() { lock.withLock { stopped = true } }
}

actor SharedPieceCache {
	typealias Reader = @Sendable (TorrentStorage, Int) async throws -> Data
	private struct Key: Hashable { let owner: UUID; let piece: Int }
	private struct Load { let id: UUID; let bytes: Int; let task: Task<Data, Error> }
	private let limit: Int
	private let read: Reader
	private var values: [Key: (Data, UInt64)] = [:]
	private var loading: [Key: Load] = [:]
	private var waiting: [(UUID, CheckedContinuation<Void, Error>)] = []
	private var bytes = 0
	private var reserved = 0
	private var order: UInt64 = 0
	var usage: (Int, Int) { (bytes, reserved) }
	var waitingCount: Int { waiting.count }
	init(limit: Int, read: @escaping Reader = { try await $0.readVerifiedPiece($1) }) { self.limit = limit; self.read = read }
	func piece(_ index: Int, storage: TorrentStorage, owner: PieceCacheOwner, load reader: Reader? = nil) async throws -> Data {
		let key = Key(owner: owner.id, piece: index), length = try storage.layout.length(of: index)
		guard length <= limit else { throw PeerFailure.limit("session piece cache bytes") }
		let load: Load
		while true {
			try Task.checkCancellation(); guard !owner.closed else { throw PeerFailure.closed }; order &+= 1
			if let value = values[key] { StorageDiagnostics.count(.cacheHits); values[key] = (value.0, order); return value.0 }
			if let current = loading[key] { StorageDiagnostics.count(.cacheLoadJoins); load = current; break }
			if loading.count >= 64 || loading.keys.filter({ $0.owner == owner.id }).count >= 4 || length > limit - reserved {
				try await waitForCapacity(); continue
			}
			while bytes + reserved + length > limit || values.keys.filter({ $0.owner == owner.id }).count >= 8 {
				let candidates = values.keys.filter({ $0.owner == owner.id }).count >= 8 ? values.filter({ $0.key.owner == owner.id }) : values
				guard let oldest = candidates.min(by: { $0.value.1 < $1.value.1 }) else { break }
				StorageDiagnostics.count(.cacheEvictions); StorageDiagnostics.count(.cacheEvictedBytes, oldest.value.0.count)
				bytes -= oldest.value.0.count; values[oldest.key] = nil
			}
			let read = reader ?? self.read
			load = Load(id: UUID(), bytes: length, task: Task { try await read(storage, index) })
			StorageDiagnostics.count(.cacheLoads); StorageDiagnostics.count(.cacheLoadedBytes, length)
			loading[key] = load; reserved += length; break
		}
		do {
			let data = try await load.task.value
			guard !owner.closed else { throw PeerFailure.closed }
			if loading[key]?.id == load.id {
				loading[key] = nil; reserved -= load.bytes
				order &+= 1; values[key] = (data, order); bytes += data.count
				wake()
			}
			try Task.checkCancellation(); return data
		} catch {
			if loading[key]?.id == load.id { loading[key] = nil; reserved -= load.bytes; wake() }
			throw error
		}
	}
	func close(_ owner: PieceCacheOwner) async {
		owner.close(); wake()
		let tasks = loading.filter { $0.key.owner == owner.id }
		for load in tasks.values { load.task.cancel() }
		for load in tasks.values { _ = try? await load.task.value }
		for (key, load) in tasks where loading[key]?.id == load.id { loading[key] = nil; reserved -= load.bytes }
		for key in values.keys.filter({ $0.owner == owner.id }) { bytes -= values.removeValue(forKey: key)!.0.count }
		wake()
	}
	private func waitForCapacity() async throws {
		guard waiting.count < 256 else { throw PeerFailure.limit("session cache waiters") }
		let id = UUID()
		try await withTaskCancellationHandler {
			try Task.checkCancellation()
			try await withCheckedThrowingContinuation { continuation in waiting.append((id, continuation)) }
		} onCancel: { Task { await self.cancel(id) } }
	}
	private func cancel(_ id: UUID) {
		if let index = waiting.firstIndex(where: { $0.0 == id }) { waiting.remove(at: index).1.resume(throwing: CancellationError()) }
	}
	private func wake() {
		let pending = waiting; waiting.removeAll()
		for (_, continuation) in pending { continuation.resume() }
	}
}
