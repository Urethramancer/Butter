import Foundation
import Darwin
import CryptoKit
import ButterTorrentMetadata

/// TorrentStorage exposes serial, bounded disk operations without GUI dependencies.
public actor TorrentStorage {
	let worker: StorageWorker
	let state: StorageState
	let checkpointClock: any StorageCheckpointClock
	var checkpointTimer: Task<Void, Never>?
	var checkpointTimerID: UUID?
	var checkpointTimerDeadline: TimeInterval?
	var closing = false
	var shutdownCompleted = false
	public nonisolated let layout: StorageLayout
	public nonisolated let infoHashes: InfoHashes
	public nonisolated let merkleIndex: MerkleIndex
	#if BUTTER_STORAGE_REPLAY_CAPTURE
	public func capturedWriteJobs() async throws -> [[Int]] {
		try await worker.run { [state] _ in state.capturedWriteJobs }
	}
	#endif
	private init(state: StorageState, worker: StorageWorker, clock: any StorageCheckpointClock) { self.state = state; self.worker = worker; checkpointClock = clock; layout = state.layout; infoHashes = state.metadata.hashes; merkleIndex = state.merkle.index }
	public static func open(metadata: TorrentMetadata, destination: URL, stateDirectory: URL, selected: [Bool]? = nil,
		coordinator: StorageCoordinator = .shared, preparedState: PreparedTransferState? = nil, checkpointPolicy: StorageCheckpointPolicy = .immediate,
		verificationPolicy: StorageVerificationPolicy = .eager, readPolicy: StorageReadPolicy = .strict,
		checkpointClock: any StorageCheckpointClock = ContinuousStorageCheckpointClock(), event: @escaping @Sendable (StorageEvent) -> Void = { _ in }) async throws -> TorrentStorage {
		try checkpointPolicy.validate()
		guard preparedState == nil || preparedState?.directory == stateDirectory else { throw StorageFailure.invalid("prepared checkpoint directory") }
		let worker = StorageWorker()
		let state = try await worker.run(bulk: true) { cancellation in
			let layout = try StorageLayout(metadata: metadata)
			let state = try StorageState(metadata: metadata, layout: layout, destination: destination, stateDirectory: stateDirectory, selected: selected, coordinator: coordinator, anchoredState: preparedState?.anchor, checkpointPolicy: checkpointPolicy, verificationPolicy: verificationPolicy, readPolicy: readPolicy, checkpointClock: checkpointClock, event: event, check: cancellation.check)
			try cancellation.check(); return state
		}
		return TorrentStorage(state: state, worker: worker, clock: checkpointClock)
	}
	public func snapshot() async throws -> StorageSnapshot { try await worker.run { [state] _ in try state.snapshot() } }
	public func read(piece: Int, offset: Int, count: Int, verifiedOnly: Bool = true) async throws -> Data {
		try await worker.run { [state] cancellation in try state.read(piece: piece, offset: offset, count: count, verifiedOnly: verifiedOnly, check: cancellation.check) }
	}
	public func write(piece: Int, offset: Int, data: Data) async throws {
		try await worker.run(write: true) { [state] cancellation in try state.write(piece: piece, offset: offset, data: data, check: cancellation.check) }
	}
	/// Returns one immutable, hash-checked piece, bounded by the layout's 32 MiB limit.
	public func readVerifiedPiece(_ piece: Int) async throws -> Data {
		try await worker.run { [state] cancellation in try state.verifiedPiece(piece, check: cancellation.check) }
	}
	@discardableResult public func verify(piece: Int) async throws -> Bool {
		let result = try await worker.run { [state] cancellation in
			let valid = try state.verify(piece: piece, check: cancellation.check); return (valid, state.checkpointDeadline)
		}
		armCheckpointTimer(result.1); return result.0
	}
	public func checkpoint(downloaded: Int64, uploaded: Int64, corruptBytes: Int64? = nil, redundantBytes: Int64? = nil) async throws {
		let deadline = checkpointTimerDeadline
		await drainCheckpointTimer()
		do { try await worker.run { [state] cancellation in
			try state.ready(allowCheckpointRetry: true); try cancellation.check()
			let corrupt = corruptBytes ?? state.record.corruptBytes ?? 0, redundant = redundantBytes ?? state.record.redundantBytes ?? 0
			guard downloaded >= 0, uploaded >= 0, corrupt >= 0, redundant >= 0, corrupt <= downloaded, redundant <= downloaded - corrupt else { throw StorageFailure.invalid("payload counters") }
			state.record.corruptBytes = corrupt; state.record.redundantBytes = redundant
			state.record.downloaded = downloaded; state.record.uploaded = uploaded; try state.save()
		} } catch { armCheckpointTimer(deadline); throw error }
	}
	public func shutdown(allowPendingJournal: Bool = false) async throws {
		closing = true; await drainCheckpointTimer()
		do { try await worker.run { [state] _ in
			if state.closed { return }
			if state.hasJournal {
				guard allowPendingJournal else { throw StorageFailure.recoveryRequired("a filesystem operation is pending") }
			} else {
				try state.save()
			}
			state.closed = true; state.closeOpenWriteFiles(); state.releaseScratch(); state.coordinator.release(state.owner); state.lease.release()
		}; shutdownCompleted = true } catch { closing = shutdownCompleted; throw error }
	}
	deinit { checkpointTimer?.cancel() }
}

// Access is confined to the session's serial disk worker after initialisation.
final class StorageState: @unchecked Sendable {
	let metadata: TorrentMetadata
	let legacyPieceHashes: Data?
	let layout: StorageLayout
	let state: StorageDirectory
	var payload: StorageDirectory
	var record: StorageCheckpoint
	var merkle: MerkleCatalog
	let coordinator: StorageCoordinator
	let owner = UUID()
	let event: @Sendable (StorageEvent) -> Void
	let lease: StorageLease
	var writeProfile: StorageWriteProfile?
	#if BUTTER_STORAGE_REPLAY_CAPTURE
	var capturedWriteJobs: [[Int]] = []
	#endif
	var diagnosticVerificationDepth = 0
	var closed = false
	var hasJournal = false
	var pendingFlush: Set<Int> = []
	let checkpointPolicy: StorageCheckpointPolicy
	let readPolicy: StorageReadPolicy
	let checkpointClock: any StorageCheckpointClock
	var committedVerified: Data
	var pendingVerified: Data
	var recoveryChecked: Data
	var verificationPending: Data
	var fileGenerations: [UInt64]
	var integrityGeneration: UInt64 = 0
	var pendingVerifiedBytes: Int64 = 0
	var pendingSince: TimeInterval?
	private var scratchBuffer = UnsafeMutableRawBufferPointer(start: nil, count: 0)
	private var merkleLeaves: [UInt8] = []
	var pieceAssembly = StoragePieceAssemblyCache()
	var openWriteFiles: [Int: (fd: Int32, stamp: FileStamp)] = [:]
	var openWriteOrder: [Int] = []
	let checkpointFailures = StorageCheckpointFailures()
	var checkpointError: (any Error)? {
		get { checkpointFailures.error }
		set { checkpointFailures.set(newValue) }
	}
	init(metadata: TorrentMetadata, layout: StorageLayout, destination: URL, stateDirectory: URL, selected: [Bool]?, coordinator: StorageCoordinator, anchoredState: StorageDirectory? = nil,
		checkpointPolicy: StorageCheckpointPolicy = .immediate, verificationPolicy: StorageVerificationPolicy = .eager, readPolicy: StorageReadPolicy = .strict, checkpointClock: any StorageCheckpointClock = ContinuousStorageCheckpointClock(), event: @escaping @Sendable (StorageEvent) -> Void, check: () throws -> Void) throws {
		self.readPolicy = readPolicy; self.metadata = metadata; self.legacyPieceHashes = metadata.document.root["info"]?["pieces"]?.bytes; self.layout = layout; self.coordinator = coordinator; self.event = event
		try checkpointPolicy.validate(); self.checkpointPolicy = checkpointPolicy; self.checkpointClock = checkpointClock
		committedVerified = Data(repeating: 0, count: (layout.pieceCount + 7) / 8); pendingVerified = committedVerified; recoveryChecked = committedVerified
		verificationPending = committedVerified; fileGenerations = Array(repeating: 0, count: layout.files.count)
		merkle = try MerkleCatalog(metadata: metadata)
		state = try anchoredState ?? StorageDirectory(stateDirectory)
		lease = try StorageLease(directory: state)
		do {
			let identity = Data(SHA256.hash(data: metadata.originalInfo))
			if try state.inspect("checkpoint.plist") != nil {
				record = try PropertyListDecoder().decode(StorageCheckpoint.self, from: state.read("checkpoint.plist", maximum: 16_777_216))
				try record.validate(layout: layout, identity: identity)
				committedVerified = record.verified
			} else {
				let selection = selected ?? layout.files.map { !$0.pad }
				guard selection.count == layout.files.count else { throw StorageFailure.invalid("selection count") }
				record = StorageCheckpoint(metadataHash: identity, destination: destination.standardizedFileURL.resolvingSymlinksInPath().path,
					paths: layout.files.map(\.path), selected: selection.enumerated().map { $0.element && !layout.files[$0.offset].pad },
					spilled: selection.enumerated().map { !$0.element && !layout.files[$0.offset].pad }, stamps: Array(repeating: nil, count: layout.files.count),
					verified: Data(repeating: 0, count: (layout.pieceCount + 7) / 8))
				try record.validate(layout: layout, identity: identity)
			}
			payload = try StorageDirectory(URL(fileURLWithPath: record.destination))
			try StorageLayout.validateIsolation(destination: payload.url, paths: record.paths, state: state.url)
			if try state.inspect("metadata.torrent") != nil {
				let stored = try TorrentMetadata(state.read("metadata.torrent", maximum: 33_554_432))
				guard stored.originalInfo == metadata.originalInfo else { throw StorageFailure.invalid("saved metadata identity") }
			} else { try state.atomic(metadata.document.original, path: "metadata.torrent") }
		} catch { throw error }
		do {
			try claim()
			try restoreHashes()
			// Reopened files may contain externally written bytes awaiting durability.
			pendingFlush = Set(layout.files.indices.filter { !layout.files[$0].pad })
			hasJournal = try state.inspect("operation.plist") != nil
			if !hasJournal {
				try prepareEmptyFiles()
				// Stamps are hints: coarse filesystems can conceal same-size edits.
				let cached = (0..<layout.pieceCount).filter { record.contains($0) }
				verificationPending = record.verified
				try invalidateChangedFiles()
				// Every restored advertisement needs its authenticated hashes, including
				// claims outside a completed selected subset.
				var trusted = false
				if verificationPolicy == .trustCompleted {
					if merkle.index.enabled { for piece in cached where merkle.expected(piece) == nil { record.set(piece, false) } }
					trusted = try layout.files.indices.allSatisfy { index in
						guard record.selected[index], !layout.files[index].pad else { return true }
						return try layout.pieces(touchingFile: index).allSatisfy { record.contains($0) && (!merkle.index.enabled || merkle.expected($0) != nil) }
					}
				}
				if trusted { verificationPending.resetBytes(in: 0..<verificationPending.count) }
				else { record.verified.resetBytes(in: 0..<record.verified.count) }
				// Uncheckpointed bytes are candidates too, including unchanged file stamps.
				for index in layout.files.indices where !trusted && !layout.files[index].pad && (record.stamps[index]?.size ?? 0) > 0 {
					for piece in try layout.pieces(touchingFile: index) { verificationPending[piece / 8] |= UInt8(128 >> (piece % 8)) }
				}
				for piece in verificationPolicy == .eager ? cached : [] {
					try check()
					let before = try observe(piece: piece)
					do { record.set(piece, try checkedPiece(piece, before: before, check: check).valid) }
					catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) { }
					catch StorageFailure.invalid("short payload read") { }
					catch StorageFailure.missingHashes { }
					finishVerificationAttempt(piece)
				}
				try save()
			}
		} catch { coordinator.release(owner); throw error }
	}
	deinit { closeOpenWriteFiles(); releaseScratch(); coordinator.release(owner) }
	func acquireWriteFile(_ index: Int, directory: StorageDirectory, path: String, batchStamp: FileStamp?, initialStamp: FileStamp? = nil, profile: StorageWriteProfile?) throws -> (fd: Int32, stamp: FileStamp, verifiedStamp: FileStamp?) {
		if let cached = openWriteFiles[index] {
			if batchStamp == nil, let initialStamp, initialStamp == cached.stamp {
				profile?.count("descriptorHits")
				StorageDiagnostics.count(.writeDescriptorCacheHits)
				return (cached.fd, cached.stamp, initialStamp)
			}
			if let verified = try directory.verifyWritable(path, expected: cached.stamp, exactStamp: batchStamp == nil) {
				profile?.count("descriptorHits")
				StorageDiagnostics.count(.writeDescriptorCacheHits)
				return (cached.fd, cached.stamp, verified)
			}
			if batchStamp != nil { throw StorageFailure.invalid("payload replaced during write batch") }
			closeOpenWriteFile(index, profile: profile)
		} else if batchStamp != nil {
			throw StorageFailure.invalid("payload replaced during write batch")
		}
		if openWriteFiles.count == 32 {
			let oldest = openWriteOrder.removeFirst()
			if let entry = openWriteFiles.removeValue(forKey: oldest) {
				profile?.enter(.cleanup)
				close(entry.fd)
				profile?.count("descriptorCloses")
				profile?.enter(.descriptorAcquisition)
			}
		}
		let (openedFile, openedStamp) = try directory.openFileWithStamp(path, write: true)
		openWriteFiles[index] = (openedFile, openedStamp)
		openWriteOrder.append(index)
		return (openedFile, openedStamp, nil)
	}
	func closeOpenWriteFile(_ index: Int, profile: StorageWriteProfile? = nil) {
		guard let entry = openWriteFiles.removeValue(forKey: index) else { return }
		openWriteOrder.removeAll { $0 == index }
		profile?.enter(.cleanup)
		close(entry.fd)
		profile?.count("descriptorCloses")
	}
	func closeOpenWriteFiles(profile: StorageWriteProfile? = nil) {
		guard !openWriteFiles.isEmpty else { return }
		profile?.enter(.cleanup)
		for entry in openWriteFiles.values {
			close(entry.fd)
			profile?.count("descriptorCloses")
		}
		openWriteFiles.removeAll(keepingCapacity: true)
		openWriteOrder.removeAll(keepingCapacity: true)
		pieceAssembly.clear()
	}
	func scratch(minimumBytes: Int) -> UnsafeMutableRawBufferPointer {
		guard minimumBytes > 0 else { return UnsafeMutableRawBufferPointer(start: nil, count: 0) }
		if scratchBuffer.count < minimumBytes {
			if scratchBuffer.baseAddress != nil { scratchBuffer.deallocate() }
			let target = max(minimumBytes, min(1_048_576, scratchBuffer.count * 2))
			scratchBuffer = UnsafeMutableRawBufferPointer.allocate(byteCount: target, alignment: 16)
		}
		return UnsafeMutableRawBufferPointer(start: scratchBuffer.baseAddress, count: minimumBytes)
	}
	func releaseScratch() {
		if scratchBuffer.baseAddress != nil {
			scratchBuffer.deallocate()
			scratchBuffer = UnsafeMutableRawBufferPointer(start: nil, count: 0)
		}
		merkleLeaves.removeAll(keepingCapacity: false)
		pieceAssembly.releaseAll()
	}
	func claim(extra: [URL] = []) throws {
		let paths = record.paths.indices.filter { !layout.files[$0].pad }.map { location($0).0.url.appendingPathComponent(location($0).1) }
		try coordinator.claim(owner, paths: [state.url] + paths + extra)
	}
	func ready(allowCheckpointRetry: Bool = false) throws {
		guard !closed else { throw StorageFailure.closed }
		guard !hasJournal else { throw StorageFailure.recoveryRequired("a filesystem operation is pending") }
		if !allowCheckpointRetry, let checkpointError { throw checkpointError }
	}
	func prepareEmptyFiles() throws {
		for index in layout.files.indices where layout.files[index].size == 0 && record.selected[index] {
			if try payload.inspect(record.paths[index]) == nil {
				let file = try payload.openFile(record.paths[index], write: true); close(file); pendingFlush.insert(index)
			}
		}
	}
	func location(_ index: Int) -> (StorageDirectory, String) {
		record.spilled[index] ? (state, "unwanted/\(index)") : (payload, record.paths[index])
	}
	func stamps(scanProfile: StorageWriteProfile? = nil, origin: String = "outside") throws -> [FileStamp?] {
		let scan = StorageStampScan()
		return try record.paths.indices.map { index in
			if layout.files[index].pad { return nil }
			scanProfile?.count("scan.\(origin).filesVisited")
			let (directory, path) = location(index); return try scan.inspect(path, in: directory)
		}
	}
	@discardableResult func invalidateChangedFiles(external: Bool = true, origin: String = "checkpoint") throws -> [FileStamp?] {
		let profile = writeProfile ?? StorageWriteProfile.make()
		let origin = writeProfile == nil ? "outside" : origin
		let previous = profile?.enter(.fullScan)
		let before = (cpu: profile?.values["phase.fullScan.cpuNs"] ?? 0, elapsed: profile?.values["phase.fullScan.elapsedNs"] ?? 0)
		profile?.count("scan.\(origin).calls")
		defer {
			profile?.enter(previous)
			if let profile {
				profile.valuesForScan(origin, suffix: "cpuNs", before: before)
				profile.valuesForScan(origin, suffix: "elapsedNs", before: before)
			}
			if writeProfile == nil { profile?.finishScan() }
		}
		let current = try stamps(scanProfile: profile, origin: origin)
		let changed = Set(current.indices.filter { current[$0] != record.stamps[$0] })
		profile?.count("scan.\(origin).filesChanged", changed.count)
		guard !changed.isEmpty else { return current }
		for index in changed where !layout.files[index].pad { try reconcileFile(index, stamp: current[index], external: external) }
		return current
	}
	func save() throws {
		let synchronous = StorageSynchronousProfile.make(diagnosticVerificationDepth > 0 ? .checkpointInVerification : .checkpointOther)
		defer { synchronous?.finish() }
		let previous = writeProfile?.enter(.progressInvalidation)
		defer { writeProfile?.enter(previous) }
		do {
			// Flush payload before publishing any progress record.
			var syncedParents: Set<String> = []
			for index in pendingFlush.sorted() {
				let (directory, path) = location(index)
				if let inspected = try directory.inspect(path) {
					if let cached = openWriteFiles[index], inspected.sameFile(cached.stamp) {
						try directory.sync(cached.fd)
					} else {
						let file = try directory.openFile(path); defer { close(file) }
						try directory.sync(file)
					}
					let parentKey: String
					if let slash = path.lastIndex(of: "/") {
						parentKey = "\(directory.fd):\(path[..<slash])"
					} else {
						parentKey = "\(directory.fd):"
					}
					if syncedParents.insert(parentKey).inserted {
						try directory.parent(path) { parent, _ in try directory.sync(parent) }
					}
					event(.payloadFlushed(index))
				}
			}
			try invalidateChangedFiles(); record.generation &+= 1
			try state.atomic(record.encoded(), path: "checkpoint.plist")
			committedVerified = record.verified; pendingFlush.removeAll()
			pendingVerified.resetBytes(in: 0..<pendingVerified.count); pendingVerifiedBytes = 0; pendingSince = nil; checkpointError = nil
			event(.progressCheckpointDurable)
		} catch { if case .batched = checkpointPolicy { checkpointError = error }; throw error }
	}
	func requireFlush(piece: Int) throws {
		let length = try layout.length(of: piece)
		for offset in stride(from: 0, to: length, by: 1_048_576) {
			for segment in try layout.segments(piece: piece, offset: offset, count: min(1_048_576, length - offset)) where !segment.padding {
				pendingFlush.insert(segment.file)
			}
		}
	}
	func snapshot() throws -> StorageSnapshot {
		guard !closed else { throw StorageFailure.closed }
		if let checkpointError { throw checkpointError }
		if !hasJournal { try invalidateChangedFiles() }
		return StorageSnapshot(hasExistingPayload: record.stamps.contains { ($0?.size ?? 0) > 0 }, destination: payload.url, paths: record.paths, selected: record.selected,
			priorities: record.filePriorities(count: layout.files.count),
			integrityGeneration: integrityGeneration, pendingVerificationCount: verificationPending.reduce(0) { $0 + $1.nonzeroBitCount }, uncheckedPieces: uncheckedPieces,
			verifiedPieces: hasJournal ? [] : Set((0..<layout.pieceCount).filter { record.contains($0) }), downloaded: record.downloaded, uploaded: record.uploaded,
			corruptBytes: record.corruptBytes ?? 0, redundantBytes: record.redundantBytes ?? 0,
			trashReceipts: record.receipts.map { URL(fileURLWithPath: $0) }, needsRecovery: hasJournal)
	}
	func read(piece: Int, offset: Int, count: Int, verifiedOnly: Bool, overlay: [Int: (StorageDirectory, String)] = [:], check: () throws -> Void) throws -> Data {
		try ready()
		_ = try layout.length(of: piece)
		let before: [StorageFileObservation]?
		if verifiedOnly { before = try observe(piece: piece); guard record.contains(piece) else { throw StorageFailure.invalid("piece has not been verified") } }
		else { before = nil }
		let segments = try layout.segments(piece: piece, offset: offset, count: count)
		if let before {
			do {
				if readPolicy == .trustedVerified { return try trustedBytes(piece, offset: offset, count: count, before: before, check: check) }
				let checked = try checkedPiece(piece, range: offset..<(offset + count), before: before, check: check)
				guard checked.valid else { throw StorageFailure.invalid("verified payload failed its hash") }
				return checked.bytes
			} catch {
				if !(error is CancellationError) { invalidateReadPiece(piece) }
				throw error
			}
		}
		let raw = count > 0 ? malloc(count) : nil
		if count > 0, raw == nil { throw diskError("Cannot allocate read buffer", code: ENOMEM) }
		var result = raw.map { Data(bytesNoCopy: $0, count: count, deallocator: .free) } ?? Data()
		try result.withUnsafeMutableBytes { buffer in
			var cursor = 0
			for segment in segments {
				try check()
				if segment.padding {
					if segment.count > 0 { memset(buffer.baseAddress!.advanced(by: cursor), 0, segment.count) }
					cursor += segment.count
					continue
				}
				let (directory, path) = overlay[segment.file] ?? location(segment.file), file = try directory.openFile(path)
				defer { close(file) }
				var done = 0
				while done < segment.count {
					try check()
					let chunk = min(262144, segment.count - done)
					let slice = UnsafeMutableRawBufferPointer(start: buffer.baseAddress!.advanced(by: cursor + done), count: chunk)
					let readCount = try StorageDirectory.read(file, offset: segment.offset + Int64(done), into: slice)
					guard readCount > 0 else { throw StorageFailure.invalid("short payload read") }
					done += readCount
				}
				cursor += segment.count
			}
		}
		return result
	}
	func write(piece: Int, offset: Int, data: Data, check: () throws -> Void) throws {
		try writeOperations([StorageWrite(piece: piece, offset: offset, data: data)], maximumBytes: 1_048_576, maximumCount: 1, check: check)
	}

	func verify(piece: Int, writtenScratchRange: Range<Int>? = nil, freshlyWritten: Bool = false, profileKind: StorageSynchronousProfile.Kind = .verification, check: () throws -> Void) throws -> Bool {
		let profile = beginVerificationProfile(profileKind); defer { finishVerificationProfile(profile) }
		try ready()
		let length = try layout.length(of: piece)
		let generationBefore = integrityGeneration
		let willSave = try willSaveBeforeVerification(of: piece)
		let valid: Bool
		let wasVerified: Bool
		if freshlyWritten, !willSave,
			let range = writtenScratchRange,
			range.count == length,
			range.upperBound <= scratchBuffer.count,
			let base = scratchBuffer.baseAddress {
			wasVerified = record.contains(piece); record.set(piece, false)
			pieceAssembly.discard(piece: piece)
			let expected = merkle.expected(piece)
			if merkle.index.enabled && expected == nil { throw StorageFailure.missingHashes }
			try check()
			let result = try digestPieceBuffer(piece, bytes: UnsafeRawBufferPointer(start: base.advanced(by: range.lowerBound), count: range.count))
			let after = try observe(piece: piece)
			guard integrityGeneration == generationBefore, after.allSatisfy({ $0.stamp != nil }) else {
				throw StorageFailure.invalid("payload changed during verification")
			}
			valid = result.legacyValid && result.root == expected
		} else if freshlyWritten, !willSave,
			let assembled = pieceAssembly.takeComplete(piece: piece, expectedLength: length) {
			defer { pieceAssembly.recycle(assembled) }
			wasVerified = record.contains(piece); record.set(piece, false)
			let expected = merkle.expected(piece)
			if merkle.index.enabled && expected == nil { throw StorageFailure.missingHashes }
			try check()
			let result = try digestPieceBuffer(piece, bytes: UnsafeRawBufferPointer(start: assembled.baseAddress, count: length))
			let after = try observe(piece: piece)
			guard integrityGeneration == generationBefore, after.allSatisfy({ $0.stamp != nil }) else {
				throw StorageFailure.invalid("payload changed during verification")
			}
			valid = result.legacyValid && result.root == expected
		} else {
			let before = try observe(piece: piece)
			try prepareVerification(of: piece)
			wasVerified = record.contains(piece); record.set(piece, false)
			if let range = writtenScratchRange,
				integrityGeneration == generationBefore,
				before.allSatisfy({ $0.stamp != nil }),
				range.count == length,
				range.upperBound <= scratchBuffer.count,
				let base = scratchBuffer.baseAddress {
				pieceAssembly.discard(piece: piece)
				let expected = merkle.expected(piece)
				if merkle.index.enabled && expected == nil { throw StorageFailure.missingHashes }
				try check()
				let result = try digestPieceBuffer(piece, bytes: UnsafeRawBufferPointer(start: base.advanced(by: range.lowerBound), count: range.count))
				guard try observe(piece: piece) == before else { throw StorageFailure.invalid("payload changed during verification") }
				valid = result.legacyValid && result.root == expected
			} else if integrityGeneration == generationBefore,
				before.allSatisfy({ $0.stamp != nil }),
				let assembled = pieceAssembly.takeComplete(piece: piece, expectedLength: length) {
				defer { pieceAssembly.recycle(assembled) }
				let expected = merkle.expected(piece)
				if merkle.index.enabled && expected == nil { throw StorageFailure.missingHashes }
				try check()
				let result = try digestPieceBuffer(piece, bytes: UnsafeRawBufferPointer(start: assembled.baseAddress, count: length))
				guard try observe(piece: piece) == before else { throw StorageFailure.invalid("payload changed during verification") }
				valid = result.legacyValid && result.root == expected
			} else {
				pieceAssembly.discard(piece: piece)
				valid = try checkedPiece(piece, before: before, check: check).valid
			}
		}
		if valid { try requireFlush(piece: piece) }
		record.set(piece, valid)
		finishVerificationAttempt(piece)
		if case .immediate = checkpointPolicy {
			do { try save() } catch { record.set(piece, false); throw error }
		} else if valid && !wasVerified { try newlyVerified(piece) }
		return record.contains(piece)
	}
	func verifiedPiece(_ piece: Int, check: () throws -> Void) throws -> Data {
		try ready(); let length = try layout.length(of: piece), before = try observe(piece: piece)
		guard record.contains(piece) else { throw StorageFailure.invalid("piece has not been verified") }
		do {
			if readPolicy == .trustedVerified { return try trustedBytes(piece, offset: 0, count: length, before: before, check: check) }
			let result = try checkedPiece(piece, range: 0..<length, before: before, check: check)
			guard result.valid else { throw StorageFailure.invalid("verified payload failed its hash") }; return result.bytes
		} catch {
			if !(error is CancellationError) { invalidateReadPiece(piece) }
			throw error
		}
	}
	private func invalidateReadPiece(_ piece: Int) {
		record.set(piece, false)
		let mask = UInt8(128 >> (piece % 8))
		recoveryChecked[piece / 8] &= ~mask
		verificationPending[piece / 8] |= mask
	}
	private func observationsMatchContent(_ lhs: [StorageFileObservation], _ rhs: [StorageFileObservation]) -> Bool {
		guard lhs.count == rhs.count else { return false }
		return zip(lhs, rhs).allSatisfy { $0.index == $1.index && $0.generation == $1.generation && $0.stamp.sameContent($1.stamp) }
	}
	private func readRange(piece: Int, offset: Int, count: Int, overlay: [Int: (StorageDirectory, String)] = [:], check: () throws -> Void) throws -> Data {
		let size = try layout.length(of: piece)
		guard offset >= 0, count > 0, offset <= size, count <= size - offset else { throw StorageFailure.invalid("piece block range") }
		let raw = malloc(count)
		guard let raw else { throw diskError("Cannot allocate read buffer", code: ENOMEM) }
		var result = Data(bytesNoCopy: raw, count: count, deallocator: .free)
		try result.withUnsafeMutableBytes { buffer in
			var cursor = 0
			var openFileIndex = -1
			var openDescriptor: Int32 = -1
			defer { if openDescriptor >= 0 { close(openDescriptor) } }
			for chunkOffset in stride(from: 0, to: count, by: 1_048_576) {
				let chunkCount = min(1_048_576, count - chunkOffset)
				let segments = try layout.segments(piece: piece, offset: offset + chunkOffset, count: chunkCount)
				for segment in segments {
					try check()
					if segment.padding {
						if segment.count > 0 { memset(buffer.baseAddress!.advanced(by: cursor), 0, segment.count) }
						cursor += segment.count
						continue
					}
					if openFileIndex != segment.file {
						if openDescriptor >= 0 { close(openDescriptor); openDescriptor = -1; openFileIndex = -1 }
						let (directory, path) = overlay[segment.file] ?? location(segment.file)
						openDescriptor = try directory.openFile(path)
						openFileIndex = segment.file
					}
					var done = 0
					while done < segment.count {
						try check()
						let chunk = min(262144, segment.count - done)
						let slice = UnsafeMutableRawBufferPointer(start: buffer.baseAddress!.advanced(by: cursor + done), count: chunk)
						let readCount = try StorageDirectory.read(openDescriptor, offset: segment.offset + Int64(done), into: slice)
						guard readCount > 0 else { throw StorageFailure.invalid("short payload read") }
						done += readCount
					}
					cursor += segment.count
				}
			}
		}
		return result
	}
	private func trustedBytes(_ piece: Int, offset: Int, count: Int, before: [StorageFileObservation], check: () throws -> Void) throws -> Data {
		let bytes = try readRange(piece: piece, offset: offset, count: count, check: check)
		guard observationsMatchContent(try observe(piece: piece), before) else { throw StorageFailure.invalid("payload changed during read") }
		return bytes
	}
	private func checkedPiece(_ piece: Int, range: Range<Int>? = nil, before: [StorageFileObservation], check: () throws -> Void) throws -> (valid: Bool, bytes: Data) {
		let expected = merkle.expected(piece)
		if merkle.index.enabled && expected == nil { throw StorageFailure.missingHashes }
		// The invalidation scan is also the verification baseline. Keep it across
		// checkpoint work so replacements in that interval cannot escape detection.
		let reusable: [Int: Int32]
		if openWriteFiles.isEmpty {
			reusable = [:]
		} else {
			var matched: [Int: Int32] = [:]
			for observation in before {
				if let stamp = observation.stamp, let entry = openWriteFiles[observation.index], stamp.sameFile(entry.stamp) {
					matched[observation.index] = entry.fd
				}
			}
			reusable = matched
		}
		let result = try digestPiece(piece, range: range, openFiles: reusable, check: check)
		guard try observe(piece: piece) == before else { throw StorageFailure.invalid("payload changed during verification") }
		return (result.legacyValid && result.root == expected, result.bytes)
	}
	private func digestPieceBuffer(_ piece: Int, bytes: UnsafeRawBufferPointer) throws -> (legacyValid: Bool, root: Data?) {
		let hashes = legacyPieceHashes
		let mapping = merkle.index.pieces[piece]
		StorageDiagnostics.count(.bytesHashed, bytes.count)
		let legacyValid: Bool
		if let hashes {
			StorageDiagnostics.count(.sha1Bytes, bytes.count)
			var hash = Insecure.SHA1()
			hash.update(bufferPointer: bytes)
			let digest = hash.finalize()
			legacyValid = digest.withUnsafeBytes { computed in
				hashes.withUnsafeBytes { expected in
					memcmp(computed.baseAddress!, expected.baseAddress!.advanced(by: piece * 20), 20) == 0
				}
			}
		} else {
			legacyValid = true
		}
		let root: Data?
		if let mapping, let file = merkle.index.files[mapping.root] {
			merkleLeaves.removeAll(keepingCapacity: true)
			let targetBytes = (1 << file.base) * 32
			if merkleLeaves.capacity < targetBytes { merkleLeaves.reserveCapacity(targetBytes) }
			var leafCount = 0
			let limit = min(bytes.count, mapping.length)
			for block in stride(from: 0, to: limit, by: 16384) {
				let end = min(block + 16384, mapping.length)
				let slice = UnsafeRawBufferPointer(rebasing: bytes[block..<end])
				let digest = SHA256.hash(data: slice)
				digest.withUnsafeBytes { merkleLeaves.append(contentsOf: $0) }
				leafCount += 1
				StorageDiagnostics.count(.sha256Bytes, end - block)
			}
			root = try MerkleMath.root(flatLeaves: &merkleLeaves, leafCount: leafCount, paddedCount: 1 << file.base)
		} else {
			root = nil
		}
		event(.pieceHashed(piece))
		return (legacyValid, root)
	}
	func digestPiece(_ piece: Int, range: Range<Int>? = nil, overlay: [Int: (StorageDirectory, String)] = [:], openFiles: [Int: Int32] = [:], check: () throws -> Void) throws -> (legacyValid: Bool, root: Data?, bytes: Data) {
		let length = try layout.length(of: piece)
		let hashes = legacyPieceHashes
		let mapping = merkle.index.pieces[piece]
		var hash: Insecure.SHA1? = hashes == nil ? nil : Insecure.SHA1()
		var offset = 0, result = Data(), leafCount = 0
		if let range { result.reserveCapacity(range.count) }
		if let mapping, let file = merkle.index.files[mapping.root] {
			merkleLeaves.removeAll(keepingCapacity: true)
			let targetBytes = (1 << file.base) * 32
			if merkleLeaves.capacity < targetBytes { merkleLeaves.reserveCapacity(targetBytes) }
		}
		let chunkCapacity = min(1_048_576, max(1, length))
		let scratch = self.scratch(minimumBytes: chunkCapacity)
		var openIndex = -1
		var openDescriptor: Int32 = -1
		var ownsOpenDescriptor = false
		defer { if ownsOpenDescriptor && openDescriptor >= 0 { close(openDescriptor) } }
		while offset < length {
			try check()
			let count = min(chunkCapacity, length - offset)
			var written = 0
			for segment in try layout.segments(piece: piece, offset: offset, count: count) {
				if segment.padding {
					memset(scratch.baseAddress!.advanced(by: written), 0, segment.count)
					written += segment.count
					continue
				}
				if openIndex != segment.file {
					if ownsOpenDescriptor && openDescriptor >= 0 { close(openDescriptor) }
					openDescriptor = -1; ownsOpenDescriptor = false
					if overlay[segment.file] == nil, let reused = openFiles[segment.file] {
						openDescriptor = reused
					} else {
						let (directory, path) = overlay[segment.file] ?? location(segment.file)
						openDescriptor = try directory.openFile(path)
						ownsOpenDescriptor = true
					}
					openIndex = segment.file
				}
				let slice = UnsafeMutableRawBufferPointer(rebasing: scratch[written..<(written + segment.count)])
				let readCount = try StorageDirectory.read(openDescriptor, offset: segment.offset, into: slice)
				guard readCount == segment.count else { throw StorageFailure.invalid("short payload read") }
				written += segment.count
			}
			let chunk = UnsafeRawBufferPointer(start: scratch.baseAddress, count: count)
			StorageDiagnostics.count(.bytesHashed, count)
			if hash != nil { StorageDiagnostics.count(.sha1Bytes, count) }
			hash?.update(bufferPointer: chunk)
			if let mapping {
				let limit = min(offset + count, mapping.length)
				for block in stride(from: offset, to: limit, by: 16384) {
					let end = min(block + 16384, mapping.length)
					let slice = UnsafeRawBufferPointer(rebasing: chunk[(block - offset)..<(end - offset)])
					let digest = SHA256.hash(data: slice)
					digest.withUnsafeBytes { merkleLeaves.append(contentsOf: $0) }
					leafCount += 1
					StorageDiagnostics.count(.sha256Bytes, end - block)
				}
			}
			if let range {
				let lower = max(offset, range.lowerBound), upper = min(offset + count, range.upperBound)
				if lower < upper {
					result.append(scratch.baseAddress!.advanced(by: lower - offset).assumingMemoryBound(to: UInt8.self), count: upper - lower)
				}
			}
			offset += count
		}
		let valid: Bool
		if let hashes, let hash {
			let digest = hash.finalize()
			valid = digest.withUnsafeBytes { computed in
				hashes.withUnsafeBytes { expected in
					memcmp(computed.baseAddress!, expected.baseAddress!.advanced(by: piece * 20), 20) == 0
				}
			}
		} else { valid = hashes == nil }
		var root: Data?
		if let mapping, let file = merkle.index.files[mapping.root] {
			root = try MerkleMath.root(flatLeaves: &merkleLeaves, leafCount: leafCount, paddedCount: 1 << file.base)
		}
		event(.pieceHashed(piece))
		return (valid, root, result)
	}
}
