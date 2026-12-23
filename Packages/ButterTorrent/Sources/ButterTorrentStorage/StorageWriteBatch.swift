import Foundation
import Darwin

/// StorageWrite describes one bounded write to a torrent piece.
public struct StorageWrite: Sendable {
	public let piece: Int
	public let offset: Int
	public let data: Data
	public init(piece: Int, offset: Int, data: Data) { self.piece = piece; self.offset = offset; self.data = data }
}

extension TorrentStorage {
	/// Writes at most sixteen blocks and 256 KiB in one admitted disk job.
	public func writeBatch(_ writes: [StorageWrite]) async throws {
		try await performWriteBatch(writes, bufferBudget: nil) { _, _, _ in () }
	}
	/// Writes received blocks using contiguous file ranges within a shared 1 MiB buffer budget.
	public func writeDownloadBatch(_ writes: [StorageWrite], bufferBudget: DownloadWriteBufferBudget) async throws {
		try await performWriteBatch(writes, bufferBudget: bufferBudget) { _, _, _ in () }
	}
	/// Writes a batch and verifies one completed piece in the same disk job.
	/// Write failures throw; verification failures are returned after successful writes.
	public func writeAndVerifyBatch(_ writes: [StorageWrite], piece: Int, bufferBudget: DownloadWriteBufferBudget? = nil) async throws -> Result<Bool, Error> {
		let result = try await performWriteBatch(writes, bufferBudget: bufferBudget, verifiedPiece: piece) { state, cancellation, scratchRange in
			let verified = Result { try state.verify(piece: piece, writtenScratchRange: scratchRange, freshlyWritten: true, profileKind: .verificationInWrite, check: cancellation.check) }
			return (verified, state.checkpointDeadline)
		}
		armCheckpointTimer(result.1); return result.0
	}
	private func performWriteBatch<Output: Sendable>(_ writes: [StorageWrite], bufferBudget: DownloadWriteBufferBudget?, verifiedPiece: Int? = nil, afterWrite: @escaping @Sendable (StorageState, DiskCancellation, Range<Int>?) throws -> Output) async throws -> Output {
		let maximumBytes = bufferBudget == nil ? 262144 : 1_048_576, maximumCount = bufferBudget == nil ? 16 : 64
		try StorageState.validateWrites(writes, maximumBytes: maximumBytes, maximumCount: maximumCount)
		let size = bufferBudget == nil ? 0 : writes.reduce(0) { $0 + $1.data.count }
		let reserved = writes.count > 1 && bufferBudget?.reserve(size) == true
		defer { if reserved { bufferBudget?.release(size) } }
		return try await worker.run(write: true) { [state] cancellation in
			let scratchRange = try state.writeOperationsForVerification(writes, maximumBytes: maximumBytes, maximumCount: maximumCount, coalescing: reserved, budgetFallback: bufferBudget != nil && writes.count > 1 && !reserved, verifiedPiece: verifiedPiece, check: cancellation.check)
			return try afterWrite(state, cancellation, scratchRange)
		}
	}
}

extension StorageState {
	private func invalidateWriteTargets(_ segments: [[StorageLayout.Segment]]) throws -> (singleFile: Int, singleStamp: FileStamp?, stamps: [Int: FileStamp?]) {
		var singleTarget = -1
		var multipleTargets = false
		var targets: Set<Int> = []
		for parts in segments {
			for segment in parts where !segment.padding {
				if !multipleTargets {
					if singleTarget < 0 { singleTarget = segment.file }
					else if singleTarget != segment.file {
						multipleTargets = true
						targets.insert(singleTarget)
						targets.insert(segment.file)
					}
				} else {
					targets.insert(segment.file)
				}
			}
		}
		if !multipleTargets {
			guard singleTarget >= 0 else { writeProfile?.count("targetFiles", 0); return (-1, nil, [:]) }
			writeProfile?.count("targetFiles", 1)
			let (directory, path) = location(singleTarget)
			let stamp = try directory.inspect(path)
			try reconcileFile(singleTarget, stamp: stamp)
			return (singleTarget, stamp, [:])
		}
		writeProfile?.count("targetFiles", targets.count)
		let scan = StorageStampScan()
		// Inspect every target before changing progress. Other files are checked by
		// verification, snapshots, checkpoints and filesystem-operation barriers.
		var stamps: [Int: FileStamp?] = [:]
		stamps.reserveCapacity(targets.count)
		let current = try targets.sorted().map { index -> (Int, FileStamp?) in
			let (directory, path) = location(index)
			let stamp = try scan.inspect(path, in: directory)
			stamps[index] = stamp
			return (index, stamp)
		}
		for (index, stamp) in current { try reconcileFile(index, stamp: stamp) }
		return (-1, nil, stamps)
	}
	static func validateWrites(_ writes: [StorageWrite], maximumBytes: Int, maximumCount: Int) throws {
		guard !writes.isEmpty, writes.count <= maximumCount else { throw StorageFailure.limit("write batch blocks") }
		var total = 0
		for write in writes {
			guard !write.data.isEmpty, write.data.count <= maximumBytes - total else { throw StorageFailure.limit("write batch bytes") }
			total += write.data.count
		}
	}
	func writeOperations(_ writes: [StorageWrite], maximumBytes: Int, maximumCount: Int, coalescing: Bool = false, budgetFallback: Bool = false, diagnosticRecorder: StorageWriteProfile? = StorageWriteProfile.make(), check: () throws -> Void) throws {
		_ = try writeOperationsForVerification(writes, maximumBytes: maximumBytes, maximumCount: maximumCount, coalescing: coalescing, budgetFallback: budgetFallback, verifiedPiece: nil, diagnosticRecorder: diagnosticRecorder, check: check)
	}
	func writeOperationsForVerification(_ writes: [StorageWrite], maximumBytes: Int, maximumCount: Int, coalescing: Bool = false, budgetFallback: Bool = false, verifiedPiece: Int? = nil, diagnosticRecorder: StorageWriteProfile? = StorageWriteProfile.make(), check: () throws -> Void) throws -> Range<Int>? {
		#if BUTTER_STORAGE_REPLAY_CAPTURE
		guard layout.pieceLength == 262144, writes.allSatisfy({ $0.offset.isMultiple(of: 16384) && $0.data.count == 16384 }) else {
			throw StorageFailure.invalid("unexpected replay block geometry")
		}
		capturedWriteJobs.append(writes.map { $0.piece * 16 + $0.offset / 16384 })
		#endif
		let profile = diagnosticRecorder; writeProfile = profile
		var outcome = "failed"
		defer { profile?.finish(outcome: outcome); writeProfile = nil }
		profile?.count(coalescing ? "coalescedJobs" : "ordinaryJobs")
		profile?.count("receivedBlocks", writes.count)
		profile?.histogram("blocksPerJob", writes.count)
		if let profile { let bytes = writes.reduce(0) { $0 + $1.data.count }; profile.histogram("bytesPerJob", bytes); profile.count("logicalBytes", bytes) }
		if budgetFallback { profile?.count("bufferBudgetFallback") }
		profile?.enter(.setup)
		func checked() throws {
			do { try check() } catch { if error is CancellationError { outcome = "cancelled" }; throw error }
		}
		try ready(); try checked(); try Self.validateWrites(writes, maximumBytes: maximumBytes, maximumCount: maximumCount)
		// Validate every range and padding byte before any write or durable invalidation.
		let segments = try writes.map { try layout.segments(piece: $0.piece, offset: $0.offset, count: $0.data.count) }
		for (write, parts) in zip(writes, segments) {
			var cursor = write.data.startIndex
			for segment in parts {
				if segment.padding, write.data[cursor..<(cursor + segment.count)].contains(where: { $0 != 0 }) { throw StorageFailure.invalid("nonzero padding") }
				cursor += segment.count
			}
		}
		StorageDiagnostics.count(.writeBatches); StorageDiagnostics.count(.writeBlocks, writes.count)
		profile?.enter(.targetInspection)
		let inspectedTargets = try invalidateWriteTargets(segments)
		profile?.enter(.progressInvalidation)
		var savedDuringInvalidation = false
		let firstPiece = writes[0].piece
		if writes.allSatisfy({ $0.piece == firstPiece }) {
			let wasCommitted = committedContains(firstPiece)
			record.set(firstPiece, false); recoveryChecked[firstPiece / 8] &= ~UInt8(128 >> (firstPiece % 8))
			if wasCommitted {
				// Leave invalidated bits false after failure: save may detect an external edit.
				try save(); savedDuringInvalidation = true
			}
			try forgetPendingVerification(firstPiece)
		} else {
			let pieces = Set(writes.map(\.piece))
			let invalidated = pieces.filter(committedContains)
			for piece in pieces { record.set(piece, false); recoveryChecked[piece / 8] &= ~UInt8(128 >> (piece % 8)) }
			if !invalidated.isEmpty {
				// Leave invalidated bits false after failure: save may detect an external edit.
				try save(); savedDuringInvalidation = true
			}
			for piece in pieces { try forgetPendingVerification(piece) }
		}
		let initialSingleFile = savedDuringInvalidation ? -1 : inspectedTargets.singleFile
		let initialSingleStamp = savedDuringInvalidation ? nil : inspectedTargets.singleStamp
		let initialStamps = savedDuringInvalidation ? [:] : inspectedTargets.stamps
		if coalescing {
			let scratchRange = try writeContiguousRanges(writes, segments: segments, verifiedPiece: verifiedPiece, initialSingleFile: initialSingleFile, initialSingleStamp: initialSingleStamp, initialStamps: initialStamps, check: checked); outcome = "succeeded"; return scratchRange
		}
		var batchStamps: [Int: FileStamp] = [:]
		var activeFile: (index: Int, directory: StorageDirectory, fd: Int32, touched: Bool)?
		do {
			for index in writes.indices {
				profile?.enter(.prewriteChecks)
				if index > 0 { try checked() }
				let write = writes[index], parts = segments[index]
				var cursor = write.data.startIndex
				for segment in parts {
					defer { cursor += segment.count }
					if segment.padding { continue }
					profile?.enter(.descriptorAcquisition)
					profile?.count("descriptorAcquisitions")
					let (directory, path) = location(segment.file)
					let initialStamp = segment.file == initialSingleFile ? initialSingleStamp : (initialStamps[segment.file] ?? nil)
					let (file, openedStamp, verifiedStamp) = try acquireWriteFile(segment.file, directory: directory, path: path, batchStamp: batchStamps[segment.file], initialStamp: initialStamp, profile: profile)
					activeFile = (segment.file, directory, file, record.stamps[segment.file] == nil)
					if batchStamps[segment.file] == nil { batchStamps[segment.file] = openedStamp }
					profile?.enter(.prewriteChecks)
					// Re-check even the first open: replacement can occur after the initial scan.
					let current: FileStamp
					if let verifiedStamp {
						current = verifiedStamp
					} else {
						guard let inspected = try directory.inspect(path), inspected.sameFile(openedStamp) else { throw StorageFailure.invalid("payload replaced during write batch") }
						current = inspected
					}
					if !current.sameContent(record.stamps[segment.file]) {
						profile?.count(record.stamps[segment.file] == nil ? "ordinaryMismatchAbsent" : "ordinaryMismatchRecorded")
						try invalidateChangedFiles(external: record.stamps[segment.file] != nil, origin: "ordinary")
					}
					pendingFlush.insert(segment.file)
					activeFile?.touched = true
					try StorageDirectory.write(write.data[cursor..<(cursor + segment.count)], to: file, offset: segment.offset, profile: profile, check: checked)
					profile?.enter(.postwriteStamping)
					let finalStamp = try directory.stamp(file)
					record.stamps[segment.file] = finalStamp
					openWriteFiles[segment.file] = (file, finalStamp)
					activeFile = nil
				}
				if let pieceLength = try? layout.length(of: write.piece) {
					pieceAssembly.record(piece: write.piece, pieceLength: pieceLength, offset: write.offset, data: write.data)
				}
			}
		} catch {
			if error is CancellationError, let active = activeFile, active.touched,
				let current = try? active.directory.stamp(active.fd) {
				record.stamps[active.index] = current
			}
			closeOpenWriteFiles(profile: profile)
			pieceAssembly.clear()
			throw error
		}
		outcome = "succeeded"
		return nil
	}
}
