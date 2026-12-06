import Foundation

// Bounded, serial-worker-only mirror of recently written 16 KiB-aligned blocks so
// verify(piece:) can hash complete pieces without a redundant pread + second observe.
struct StoragePieceAssemblyCache {
	private struct Entry {
		var buffer: UnsafeMutableRawBufferPointer
		var mask: UInt64 = 0
		let length: Int
		let expectedMask: UInt64
		var isComplete: Bool { mask == expectedMask }
	}
	private let maxBytes: Int
	private var totalBytes = 0
	private var entries: [Int: Entry] = [:]
	private var order: [Int] = []
	private var pool: [UnsafeMutableRawBufferPointer] = []

	init(maxBytes: Int = 2 * 1_048_576) {
		self.maxBytes = maxBytes
	}

	mutating func record(piece: Int, pieceLength: Int, offset: Int, data: Data) {
		guard pieceLength > 0, pieceLength <= 1_048_576, pieceLength <= maxBytes else {
			discard(piece: piece)
			return
		}
		guard offset >= 0, offset % 16384 == 0,
			!data.isEmpty,
			(data.count == 16384 || offset + data.count == pieceLength),
			offset + data.count <= pieceLength else {
			discard(piece: piece)
			return
		}
		let blockIndex = offset / 16384
		guard blockIndex < 64 else {
			discard(piece: piece)
			return
		}
		var entry: Entry
		if let existing = entries.removeValue(forKey: piece), existing.length == pieceLength {
			entry = existing
			if let idx = order.firstIndex(of: piece) { order.remove(at: idx) }
		} else {
			if let existing = entries.removeValue(forKey: piece) {
				totalBytes -= existing.length
				recycle(existing.buffer)
				if let idx = order.firstIndex(of: piece) { order.remove(at: idx) }
			}
			while totalBytes + pieceLength > maxBytes, let oldest = order.first {
				order.removeFirst()
				if let evicted = entries.removeValue(forKey: oldest) {
					totalBytes -= evicted.length
					recycle(evicted.buffer)
				}
			}
			let blockCount = (pieceLength + 16383) / 16384
			let expectedMask: UInt64 = blockCount == 64 ? UInt64.max : (UInt64(1) << blockCount) - 1
			let buffer = borrow(byteCount: pieceLength)
			entry = Entry(buffer: buffer, mask: 0, length: pieceLength, expectedMask: expectedMask)
			totalBytes += pieceLength
		}
		data.withUnsafeBytes { source in
			if let src = source.baseAddress, let dst = entry.buffer.baseAddress {
				dst.advanced(by: offset).copyMemory(from: src, byteCount: data.count)
			}
		}
		entry.mask |= UInt64(1) << blockIndex
		entries[piece] = entry
		order.append(piece)
	}

	mutating func takeComplete(piece: Int, expectedLength: Int) -> UnsafeMutableRawBufferPointer? {
		guard let entry = entries.removeValue(forKey: piece) else { return nil }
		totalBytes -= entry.length
		if let idx = order.firstIndex(of: piece) { order.remove(at: idx) }
		guard entry.length == expectedLength, entry.isComplete, entry.buffer.baseAddress != nil else {
			recycle(entry.buffer)
			return nil
		}
		return entry.buffer
	}

	mutating func recycle(_ buffer: UnsafeMutableRawBufferPointer) {
		if pool.count < 8 {
			pool.append(buffer)
		} else {
			buffer.deallocate()
		}
	}

	mutating func discard(piece: Int) {
		guard let entry = entries.removeValue(forKey: piece) else { return }
		totalBytes -= entry.length
		if let idx = order.firstIndex(of: piece) { order.remove(at: idx) }
		recycle(entry.buffer)
	}

	mutating func clear() {
		for entry in entries.values { recycle(entry.buffer) }
		entries.removeAll(keepingCapacity: true)
		order.removeAll(keepingCapacity: true)
		totalBytes = 0
	}

	mutating func releaseAll() {
		for entry in entries.values { entry.buffer.deallocate() }
		entries.removeAll(keepingCapacity: false)
		order.removeAll(keepingCapacity: false)
		totalBytes = 0
		for buffer in pool { buffer.deallocate() }
		pool.removeAll(keepingCapacity: false)
	}

	private mutating func borrow(byteCount: Int) -> UnsafeMutableRawBufferPointer {
		if let idx = pool.firstIndex(where: { $0.count >= byteCount }) {
			return pool.remove(at: idx)
		}
		return UnsafeMutableRawBufferPointer.allocate(byteCount: byteCount, alignment: 16)
	}
}
