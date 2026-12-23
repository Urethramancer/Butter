import Foundation
import ButterTorrentStorage

struct PiecePicker {
	enum BlockOwners {
		case one(UUID, TimeInterval)
		case many([UUID: TimeInterval])
		var count: Int {
			switch self {
			case .one: return 1
			case .many(let map): return map.count
			}
		}
		var isEmpty: Bool {
			switch self {
			case .one: return false
			case .many(let map): return map.isEmpty
			}
		}
		func contains(_ peer: UUID) -> Bool {
			switch self {
			case .one(let id, _): return id == peer
			case .many(let map): return map[peer] != nil
			}
		}
		var singleTimestamp: TimeInterval? {
			switch self {
			case .one(_, let sent): return sent
			case .many(let map): return map.count == 1 ? map.values.first : nil
			}
		}
		mutating func insert(_ peer: UUID, at now: TimeInterval) {
			switch self {
			case .one(let id, let sent):
				if id == peer { self = .one(peer, now) }
				else { self = .many([id: sent, peer: now]) }
			case .many(var map):
				map[peer] = now
				self = .many(map)
			}
		}
		mutating func remove(_ peer: UUID) -> Bool {
			switch self {
			case .one(let id, _):
				return id == peer
			case .many(var map):
				map[peer] = nil
				if map.isEmpty { return true }
				if map.count == 1, let first = map.first { self = .one(first.key, first.value) }
				else { self = .many(map) }
				return false
			}
		}
		func others(excluding peer: UUID) -> [UUID] {
			switch self {
			case .one(let id, _): return id == peer ? [] : [id]
			case .many(let map): return map.keys.filter { $0 != peer }
			}
		}
	}
	struct Active {
		var received: Set<Int> = []
		var writing: Set<Int> = []
		var owners: [Int: BlockOwners] = [:]
		var contributors: Set<UUID> = []
		var verifying = false
	}
	let layout: StorageLayout
	let wanted: Set<Int>
	let maximumActive: Int
	let lengths: [Int: Int]
	private(set) var completed: Set<Int>
	private var missingWanted: Int
	private let allPiecesWanted: Bool
	private var completedPrefix = 0
	private(set) var staged: Set<Int> = []
	private(set) var active: [Int: Active] = [:]
	private var peers: [UUID: PieceBitfield] = [:]
	private(set) var availability: [Int]
	private(set) var priorities: [UInt8]
	private var hasCustomPriorities: Bool
	init(layout: StorageLayout, wanted: Set<Int>, completed: Set<Int>, maximumActive: Int = 8, lengths: [Int: Int] = [:], priorities: [UInt8]? = nil) {
		self.layout = layout; self.wanted = wanted; self.completed = completed; self.maximumActive = maximumActive
		missingWanted = wanted.reduce(0) { $0 + (completed.contains($1) ? 0 : 1) }
		availability = Array(repeating: 0, count: layout.pieceCount)
		let resolved = priorities?.count == layout.pieceCount ? priorities! : Array(repeating: UInt8(StorageFilePriority.normal.rawValue), count: layout.pieceCount)
		self.priorities = resolved
		hasCustomPriorities = resolved.contains { $0 != UInt8(StorageFilePriority.normal.rawValue) }
		self.lengths = lengths
		allPiecesWanted = wanted.count == layout.pieceCount && wanted.allSatisfy { (0..<layout.pieceCount).contains($0) }
		if allPiecesWanted { advanceCompletedPrefix() }
	}
	mutating func setPriorities(_ priorities: [UInt8]) {
		guard priorities.count == layout.pieceCount else { return }
		self.priorities = priorities
		hasCustomPriorities = priorities.contains { $0 != UInt8(StorageFilePriority.normal.rawValue) }
	}
	var complete: Bool { missingWanted == 0 }
	mutating func update(_ peer: UUID, bits: PieceBitfield) {
		if let previous = peers[peer] { for piece in previous.pieces { availability[piece] -= 1 } }
		peers[peer] = bits; for piece in bits.pieces { availability[piece] += 1 }
	}
	mutating func have(_ peer: UUID, piece: Int) throws {
		guard (0..<layout.pieceCount).contains(piece), var bits = peers[peer] else { throw PeerFailure.invalid("have index or peer") }
		if !bits.contains(piece) { bits.insert(piece); peers[peer] = bits; availability[piece] += 1 }
	}
	mutating func remove(_ peer: UUID) {
		if let bits = peers.removeValue(forKey: peer) { for piece in bits.pieces { availability[piece] -= 1 } }
		release(peer)
		for piece in active.keys where availability[piece] == 0 && active[piece]!.writing.isEmpty && !active[piece]!.verifying { active[piece] = nil }
	}
	mutating func release(_ peer: UUID) {
		for piece in Array(active.keys) {
			guard var item = active[piece] else { continue }
			var changed = false
			for block in Array(item.owners.keys) {
				if var entry = item.owners[block] {
					if entry.remove(peer) { item.owners[block] = nil; changed = true }
					else { item.owners[block] = entry; changed = true }
				}
			}
			if changed { active[piece] = item }
		}
	}
	func interested(_ peer: UUID) -> Bool {
		guard missingWanted > 0, let bits = peers[peer] else { return false }
		return wanted.contains { !completed.contains($0) && !staged.contains($0) && bits.contains($0) }
	}
	func has(_ peer: UUID, piece: Int) -> Bool { peers[peer]?.contains(piece) == true }
	func pieceLength(_ piece: Int) -> Int {
		lengths[piece] ?? ((try? layout.length(of: piece)) ?? 0)
	}
	func blockCount(of piece: Int) -> Int {
		(pieceLength(piece) + 16383) / 16384
	}
	func blocks(_ piece: Int) -> [PeerBlock] {
		let length = pieceLength(piece)
		return stride(from: 0, to: length, by: 16384).map { PeerBlock(piece: piece, offset: $0, length: min(16384, length - $0)) }
	}
	mutating func allocate(_ peer: UUID, limit: Int, now: TimeInterval, eligible: Set<Int>? = nil, allowed: Set<Int>? = nil, suggestions: Set<Int> = [], excluding: Set<Int> = []) -> [PeerBlock] {
		guard let bits = peers[peer], limit > 0 else { return [] }
		let permitted: (Int) -> Bool = { !excluding.contains($0) && bits.contains($0) && (eligible?.contains($0) ?? true) && (allowed?.contains($0) ?? true) }
		let order: (Int, Int) -> Bool = { [availability, priorities] in
			if priorities[$0] != priorities[$1] { return priorities[$0] > priorities[$1] }
			if availability[$0] != availability[$1] { return availability[$0] < availability[$1] }
			if suggestions.contains($0) != suggestions.contains($1) { return suggestions.contains($0) }; return $0 < $1
		}
		let candidates = active.keys.filter(permitted).sorted(by: order)
		var result = reserve(peer, candidates: candidates, limit: limit, now: now)
		if result.count == limit { return result }
		if active.count < maximumActive {
			// Only this bounded prefix can be admitted. Avoid sorting the whole torrent
			// again for each received block while preserving rarest/suggested/index order.
			let capacity = min(maximumActive - active.count, limit - result.count)
			let fresh = allPiecesWanted
				? freshCandidates(completedPrefix..<layout.pieceCount, capacity: capacity, ascending: true, suggestions: suggestions, permitted: permitted, order: order)
				: freshCandidates(wanted, capacity: capacity, ascending: false, suggestions: suggestions, permitted: permitted, order: order)
			result += reserve(peer, candidates: fresh, limit: limit - result.count, now: now)
			if result.count == limit { return result }
		}
		// Duplicate the final bounded tail, or rescue a saturated active-piece budget
		// when a stalled owner otherwise prevents a newly available peer making progress.
		// Saturation alone is normal: give fresh requests a second to arrive before
		// duplicating them throughout the download. The final tail stays immediate.
		let tail: Bool
		if missingWanted - staged.count <= active.count {
			let remaining = wanted.subtracting(completed).subtracting(staged)
			tail = remaining.allSatisfy({ active[$0] != nil }) && remaining.reduce(0, { $0 + blockCount(of: $1) - active[$1]!.received.count }) <= 32
		} else {
			tail = false
		}
		if tail || (result.isEmpty && active.count >= maximumActive) {
			for piece in candidates {
				guard var item = active[piece], !item.verifying else { continue }
				let length = pieceLength(piece)
				var changed = false
				for offset in stride(from: 0, to: length, by: 16384) where !item.received.contains(offset) && !item.writing.contains(offset) {
					if var entry = item.owners[offset], entry.count == 1, !entry.contains(peer),
						let sent = entry.singleTimestamp, tail || now - sent >= 1 {
						entry.insert(peer, at: now)
						item.owners[offset] = entry
						changed = true
						result.append(PeerBlock(piece: piece, offset: offset, length: min(16384, length - offset)))
						if result.count == limit { active[piece] = item; return result }
					}
				}
				if changed { active[piece] = item }
			}
		}
		return result
	}
	private func freshCandidates<S: Sequence>(_ pieces: S, capacity: Int, ascending: Bool, suggestions: Set<Int>, permitted: (Int) -> Bool, order: (Int, Int) -> Bool) -> [Int] where S.Element == Int {
		var fresh: [Int] = []; fresh.reserveCapacity(capacity)
		for piece in pieces where !completed.contains(piece) && !staged.contains(piece) && active[piece] == nil && permitted(piece) {
			if fresh.count == capacity, !order(piece, fresh.last!) { continue }
			let position = fresh.firstIndex { order(piece, $0) } ?? fresh.endIndex
			fresh.insert(piece, at: position)
			if fresh.count > capacity { fresh.removeLast() }
			// The requesting peer supplies availability >= 1. In ascending index order,
			// no later unsuggested piece can beat a full prefix at maximum priority and minimum rarity.
			let maxPriority = hasCustomPriorities ? UInt8(StorageFilePriority.high.rawValue) : UInt8(StorageFilePriority.normal.rawValue)
			if ascending && suggestions.isEmpty && fresh.count == capacity && availability[fresh.last!] == 1 && priorities[fresh.last!] == maxPriority { break }
		}
		return fresh
	}
	// Extend an existing reservation for one HTTP range without crossing a piece
	// boundary or taking blocks already assigned to another source.
	mutating func extendContiguousAllocation(_ peer: UUID, block: PeerBlock, limit: Int, now: TimeInterval) -> [PeerBlock] {
		guard limit > 0, var item = active[block.piece], item.owners[block.offset]?.contains(peer) == true else { return [] }
		var result = [block]
		let length = pieceLength(block.piece)
		for offset in stride(from: block.offset + 16384, to: length, by: 16384) {
			guard result.count < limit, !item.received.contains(offset),
				!item.writing.contains(offset), item.owners[offset]?.isEmpty ?? true else { break }
			item.owners[offset] = .one(peer, now)
			result.append(PeerBlock(piece: block.piece, offset: offset, length: min(16384, length - offset)))
		}
		if result.count > 1 { active[block.piece] = item }
		return result
	}
	private mutating func reserve(_ peer: UUID, candidates: [Int], limit: Int, now: TimeInterval) -> [PeerBlock] {
		var result: [PeerBlock] = []
		result.reserveCapacity(min(limit, 32))
		for piece in candidates {
			var item: Active
			var created = false
			if let existing = active[piece] {
				guard !existing.verifying else { continue }
				item = existing
			} else {
				guard active.count < maximumActive else { break }
				item = Active(); created = true
			}
			let length = pieceLength(piece)
			var modified = created
			for offset in stride(from: 0, to: length, by: 16384) where !item.received.contains(offset) && !item.writing.contains(offset) {
				if item.owners[offset]?.isEmpty ?? true {
					item.owners[offset] = .one(peer, now); modified = true
					result.append(PeerBlock(piece: piece, offset: offset, length: min(16384, length - offset)))
					if result.count == limit { active[piece] = item; return result }
				}
			}
			if modified { active[piece] = item }
		}
		return result
	}
	mutating func begin(_ peer: UUID, block: PeerBlock) -> [UUID]? {
		guard var item = active[block.piece], !item.received.contains(block.offset), !item.writing.contains(block.offset),
			let entry = item.owners[block.offset], entry.contains(peer) else { return nil }
		let cancel = entry.others(excluding: peer)
		item.owners[block.offset] = nil; item.writing.insert(block.offset); item.contributors.insert(peer); active[block.piece] = item
		return cancel
	}
	// Predict only from accepted, staged blocks; do not advance picker state before
	// their disk job succeeds. Other in-flight writes must finish separately.
	func firstCompletedPiece(afterWriting blocks: [PeerBlock]) -> Int? {
		guard let first = blocks.first else { return nil }
		if blocks.allSatisfy({ $0.piece == first.piece }) {
			guard let item = active[first.piece] else { return nil }
			let needed = blockCount(of: first.piece)
			guard item.received.count + item.writing.count == needed, blocks.count >= item.writing.count else { return nil }
			if blocks.count == item.writing.count {
				for index in blocks.indices {
					let offset = blocks[index].offset
					guard item.writing.contains(offset) else { return nil }
					for prior in 0..<index where blocks[prior].offset == offset { return nil }
				}
				return first.piece
			}
		}
		var written: [Int: Set<Int>] = [:]
		for block in blocks {
			guard let item = active[block.piece], item.writing.contains(block.offset) else { continue }
			written[block.piece, default: []].insert(block.offset)
			let offsets = written[block.piece]!
			let length = lengths[block.piece] ?? ((try? layout.length(of: block.piece)) ?? 0)
			if offsets == item.writing, item.received.count + offsets.count == (length + 16383) / 16384 { return block.piece }
		}
		return nil
	}
	mutating func written(_ block: PeerBlock) -> Bool {
		guard var item = active[block.piece] else { return false }
		item.writing.remove(block.offset); item.received.insert(block.offset)
		let ready = item.received.count == blockCount(of: block.piece) && item.writing.isEmpty
		if ready { item.verifying = true }; active[block.piece] = item; return ready
	}
	mutating func abortedWrite(_ block: PeerBlock) {
		guard var item = active[block.piece] else { return }
		item.writing.remove(block.offset); item.owners[block.offset] = nil
		if availability[block.piece] == 0 && item.writing.isEmpty { active[block.piece] = nil } else { active[block.piece] = item }
	}
	mutating func rejected(_ peer: UUID, block: PeerBlock) {
		guard var item = active[block.piece], var entry = item.owners[block.offset] else { return }
		if entry.remove(peer) { item.owners[block.offset] = nil } else { item.owners[block.offset] = entry }
		active[block.piece] = item
	}
	mutating func verified(_ piece: Int, valid: Bool) -> Set<UUID> {
		let contributors = active.removeValue(forKey: piece)?.contributors ?? []
		if valid { recordCompletion(piece) }; return contributors
	}
	mutating func stage(_ piece: Int) -> Set<UUID> {
		staged.insert(piece)
		return active.removeValue(forKey: piece)?.contributors ?? []
	}
	mutating func settleStaged(_ piece: Int, valid: Bool) -> Bool {
		guard staged.remove(piece) != nil else { return false }
		if valid { recordCompletion(piece) }
		return true
	}
	private mutating func recordCompletion(_ piece: Int) {
		if completed.insert(piece).inserted && wanted.contains(piece) { missingWanted -= 1 }
		if allPiecesWanted && piece == completedPrefix { advanceCompletedPrefix() }
	}
	private mutating func advanceCompletedPrefix() {
		while completedPrefix < layout.pieceCount && completed.contains(completedPrefix) { completedPrefix += 1 }
	}
	mutating func expired(now: TimeInterval, timeout: TimeInterval) -> [(UUID, PeerBlock)] {
		var expired: [(UUID, PeerBlock)] = []
		for piece in Array(active.keys) {
			guard var item = active[piece] else { continue }
			let length = pieceLength(piece)
			var changed = false
			for offset in Array(item.owners.keys) {
				guard let entry = item.owners[offset] else { continue }
				let block = PeerBlock(piece: piece, offset: offset, length: min(16384, length - offset))
				switch entry {
				case .one(let peer, let sent):
					if now - sent >= timeout {
						item.owners[offset] = nil; changed = true
						expired.append((peer, block))
					}
				case .many(var map):
					var entryChanged = false
					for (peer, sent) in map where now - sent >= timeout {
						map[peer] = nil; entryChanged = true
						expired.append((peer, block))
					}
					if entryChanged {
						if map.isEmpty { item.owners[offset] = nil }
						else if map.count == 1, let first = map.first { item.owners[offset] = .one(first.key, first.value) }
						else { item.owners[offset] = .many(map) }
						changed = true
					}
				}
			}
			if changed { active[piece] = item }
		}
		return expired
	}
}
