import Foundation
import Darwin

extension StorageState {
	private struct WriteRange {
		let file: Int
		let offset: Int64
		var bytes: Range<Int>
	}
	// Validation and durable invalidation have completed before allocating this buffer.
	@discardableResult func writeContiguousRanges(_ writes: [StorageWrite], segments: [[StorageLayout.Segment]], verifiedPiece: Int? = nil, initialSingleFile: Int = -1, initialSingleStamp: FileStamp? = nil, initialStamps: [Int: FileStamp?] = [:], check: () throws -> Void) throws -> Range<Int>? {
		let profile = writeProfile
		profile?.enter(.packing)
		let sorted = writes.indices.sorted {
			writes[$0].piece == writes[$1].piece ? writes[$0].offset < writes[$1].offset : writes[$0].piece < writes[$1].piece
		}
		let overlaps = zip(sorted, sorted.dropFirst()).contains { first, second in
			writes[first].piece == writes[second].piece && writes[first].offset + writes[first].data.count > writes[second].offset
		}
		// Preserve last-write-wins semantics for callers supplying overlapping bytes.
		if overlaps { profile?.count("overlapJobs") }
		let indices = overlaps ? Array(writes.indices) : sorted
		let totalBytes = writes.reduce(0) { $0 + $1.data.count }
		let target = self.scratch(minimumBytes: totalBytes)
		var ranges: [WriteRange] = [], cursor = 0
		var pieceStartCursor = -1, pieceCovered = 0, pieceContiguous = !overlaps && verifiedPiece != nil
		for index in indices {
			let write = writes[index], parts = segments[index]
			try check()
			if pieceContiguous, write.piece == verifiedPiece {
				if pieceStartCursor < 0 {
					if write.offset == 0 { pieceStartCursor = cursor; pieceCovered = write.data.count }
					else { pieceContiguous = false }
				} else if write.offset == pieceCovered {
					pieceCovered += write.data.count
				} else {
					pieceContiguous = false
				}
			}
			if !write.data.isEmpty {
				write.data.withUnsafeBytes { source in
					target.baseAddress!.advanced(by: cursor).copyMemory(from: source.baseAddress!, byteCount: source.count)
				}
			}
			for segment in parts {
				if !segment.padding {
					if let last = ranges.last, last.file == segment.file, last.offset + Int64(last.bytes.count) == segment.offset, last.bytes.upperBound == cursor {
						ranges[ranges.count - 1].bytes = last.bytes.lowerBound..<(cursor + segment.count)
					} else { ranges.append(WriteRange(file: segment.file, offset: segment.offset, bytes: cursor..<(cursor + segment.count))) }
				}
				cursor += segment.count
			}
		}
		StorageDiagnostics.count(.contiguousWriteRanges, ranges.count)
		profile?.count("contiguousRanges", ranges.count)
		for range in ranges { profile?.histogram("contiguousBytes", range.bytes.count) }
		var firstBatchFile = -1, firstBatchStamp: FileStamp?
		var extraBatchStamps: [Int: FileStamp] = [:]
		var activeFile: (index: Int, directory: StorageDirectory, fd: Int32, touched: Bool)?
		do {
			for range in ranges {
				profile?.enter(.prewriteChecks)
				try check()
				profile?.enter(.descriptorAcquisition)
				profile?.count("descriptorAcquisitions")
				let (directory, path) = location(range.file)
				let existingBatchStamp = range.file == firstBatchFile ? firstBatchStamp : extraBatchStamps[range.file]
				let initialStamp = range.file == initialSingleFile ? initialSingleStamp : (initialStamps[range.file] ?? nil)
				let (file, openedStamp, verifiedStamp) = try acquireWriteFile(range.file, directory: directory, path: path, batchStamp: existingBatchStamp, initialStamp: initialStamp, profile: profile)
				activeFile = (range.file, directory, file, record.stamps[range.file] == nil)
				if existingBatchStamp == nil {
					if firstBatchFile < 0 { firstBatchFile = range.file; firstBatchStamp = openedStamp }
					else { extraBatchStamps[range.file] = openedStamp }
				}
				var freshStamp: FileStamp? = openedStamp
				var initialVerified: FileStamp? = verifiedStamp
				var firstWriteChunk = true
				pendingFlush.insert(range.file)
				let slice = UnsafeRawBufferPointer(start: target.baseAddress?.advanced(by: range.bytes.lowerBound), count: range.bytes.count)
				try StorageDirectory.write(slice, to: file, offset: range.offset, maximumChunk: 1_048_576, profile: profile) {
					// Reuse the stamp just verified by acquireWriteFile on the initial attempt;
					// refresh path, identity, link and permission observations on every retry.
					let current: FileStamp
					if let verified = initialVerified {
						initialVerified = nil; freshStamp = nil; current = verified
					} else {
						try check()
						let opened: FileStamp
						if let initial = freshStamp { opened = initial; freshStamp = nil }
						else { opened = try directory.stamp(file) }
						guard let inspected = try directory.inspect(path), inspected.sameFile(opened) else { throw StorageFailure.invalid("payload replaced during write batch") }
						current = inspected
					}
					if firstWriteChunk {
						firstWriteChunk = false
						if !current.sameContent(record.stamps[range.file]) {
							profile?.count(record.stamps[range.file] == nil ? "coalescedMismatchAbsent" : "coalescedMismatchRecorded")
							try invalidateChangedFiles(external: record.stamps[range.file] != nil, origin: "coalesced")
						}
						activeFile?.touched = true
					}
				}
				profile?.enter(.postwriteStamping)
				let finalStamp = try directory.stamp(file)
				record.stamps[range.file] = finalStamp
				openWriteFiles[range.file] = (file, finalStamp)
				activeFile = nil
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
		let completeScratchRange: Range<Int>?
		if pieceContiguous, let verifiedPiece, pieceStartCursor >= 0,
			pieceCovered == (try layout.length(of: verifiedPiece)) {
			completeScratchRange = pieceStartCursor..<(pieceStartCursor + pieceCovered)
		} else {
			completeScratchRange = nil
		}
		for index in indices {
			let write = writes[index]
			if completeScratchRange != nil, write.piece == verifiedPiece { continue }
			if let pieceLength = try? layout.length(of: write.piece) {
				pieceAssembly.record(piece: write.piece, pieceLength: pieceLength, offset: write.offset, data: write.data)
			}
		}
		return completeScratchRange
	}
}
