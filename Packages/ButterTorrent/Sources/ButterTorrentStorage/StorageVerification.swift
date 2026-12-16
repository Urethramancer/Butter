import Foundation

/// StorageVerificationPolicy controls checking historical checkpoint claims on open.
public enum StorageVerificationPolicy: Sendable, Equatable { case eager, deferred, trustCompleted }

/// StorageReadPolicy keeps strict stored-byte authentication as the package default.
public enum StorageReadPolicy: Sendable { case strict, trustedVerified }

struct StorageFileObservation: Equatable {
	let index: Int
	let stamp: FileStamp?
	var generation: UInt64 = 0
}

extension StorageState {
	func observe(piece: Int) throws -> [StorageFileObservation] {
		let range = try layout.files(touchingPiece: piece)
		var singleFile = -1
		var multiple = false
		for index in range {
			guard !layout.files[index].pad, layout.files[index].size > 0 else { continue }
			if singleFile < 0 { singleFile = index } else { multiple = true; break }
		}
		if !multiple {
			guard singleFile >= 0 else { return [] }
			let (directory, path) = location(singleFile)
			let stamp = try directory.inspect(path)
			try reconcileFile(singleFile, stamp: stamp)
			return [StorageFileObservation(index: singleFile, stamp: stamp, generation: fileGenerations[singleFile])]
		}
		let scan = StorageStampScan()
		var observations: [StorageFileObservation] = []
		observations.reserveCapacity(range.count)
		for index in range {
			guard !layout.files[index].pad, layout.files[index].size > 0 else { continue }
			let (directory, path) = location(index)
			observations.append(StorageFileObservation(index: index, stamp: try scan.inspect(path, in: directory)))
		}
		for i in observations.indices {
			try reconcileFile(observations[i].index, stamp: observations[i].stamp)
			observations[i].generation = fileGenerations[observations[i].index]
		}
		return observations
	}
	func reconcileFile(_ index: Int, stamp: FileStamp?, external: Bool = true) throws {
		guard stamp != record.stamps[index] else { return }
		if stamp.sameContent(record.stamps[index]) {
			// Metadata-only changes (e.g. st_ctime from Spotlight, Finder xattrs, or chmod)
			// leave payload bytes intact. Drop any cached write descriptor so permissions are
			// rechecked on the next write, but preserve verified pieces and integrity generation.
			if openWriteFiles[index] != nil { closeOpenWriteFile(index) }
			record.stamps[index] = stamp
			return
		}
		if let cached = openWriteFiles[index], stamp.map({ !$0.sameFile(cached.stamp) }) ?? true {
			closeOpenWriteFile(index)
		}
		fileGenerations[index] &+= 1
		if external {
			integrityGeneration &+= 1
			pieceAssembly.clear()
		}
		for piece in try layout.pieces(touchingFile: index) {
			if record.contains(piece) { StorageDiagnostics.count(.verificationInvalidations) }
			record.set(piece, false)
			let mask = UInt8(128 >> (piece % 8))
			recoveryChecked[piece / 8] &= ~mask
			if external { verificationPending[piece / 8] |= mask }
			try forgetPendingVerification(piece)
		}
		record.stamps[index] = stamp
	}
	func finishVerificationAttempt(_ piece: Int, pending: Bool = false) {
		let mask = UInt8(128 >> (piece % 8))
		recoveryChecked[piece / 8] |= mask
		if pending { verificationPending[piece / 8] |= mask } else { verificationPending[piece / 8] &= ~mask }
	}
	var uncheckedPieces: Data {
		var result = verificationPending
		for index in result.indices { result[index] &= ~recoveryChecked[index] }
		return result
	}
}
