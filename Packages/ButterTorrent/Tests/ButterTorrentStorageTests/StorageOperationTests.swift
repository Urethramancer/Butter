import Foundation
import Testing
import ButterTorrentMetadata
@testable import ButterTorrentStorage

@Suite struct StorageOperationTests {
	@Test func restartRehashesCachedPiecesEvenWhenFileStampsMatch() async throws {
		try await storageFixture { root in
			let (metadata, _) = try storageMetadata(root), destination = root.appendingPathComponent("data"), stateURL = root.appendingPathComponent("state")
			let storage = try await TorrentStorage.open(metadata: metadata, destination: destination, stateDirectory: stateURL)
			try await storage.importFiles(from: root)
			for piece in 0..<storage.layout.pieceCount { #expect(try await storage.verify(piece: piece)) }
			try await storage.shutdown()
			let payload = try StorageDirectory(destination), state = try StorageDirectory(stateURL)
			let file = try FileHandle(forWritingTo: destination.appendingPathComponent("source/a"))
			try file.write(contentsOf: Data([255])); try file.close()
			var checkpoint = try PropertyListDecoder().decode(StorageCheckpoint.self, from: state.read("checkpoint.plist", maximum: 16_777_216))
			// Simulate an edit hidden by a coarse filesystem's unchanged stamp.
			checkpoint.stamps[0] = try payload.inspect("source/a")
			try state.atomic(checkpoint.encoded(), path: "checkpoint.plist")
			let restored = try await TorrentStorage.open(metadata: metadata, destination: destination, stateDirectory: stateURL)
			#expect(try await restored.snapshot().verifiedPieces == [1, 2])
			await #expect(throws: StorageFailure.self) { try await restored.read(piece: 0, offset: 0, count: 1) }
			try await restored.shutdown()
		}
	}
	@Test func externalChangeAfterPublicationCannotInheritVerifiedProgress() async throws {
		try await storageFixture { root in
			let (metadata, _) = try storageMetadata(root), destination = root.appendingPathComponent("data")
			let renamed = destination.appendingPathComponent("renamed/a")
			let storage = try await TorrentStorage.open(metadata: metadata, destination: destination, stateDirectory: root.appendingPathComponent("state"), event: { event in
				if event == .entryDurable(0), let handle = try? FileHandle(forWritingTo: renamed) {
					try? handle.write(contentsOf: Data([9])); try? handle.close()
				}
			})
			try await storage.importFiles(from: root)
			for piece in 0..<storage.layout.pieceCount { #expect(try await storage.verify(piece: piece)) }
			try await storage.rename([0: "renamed/a"])
			#expect(try Data(contentsOf: renamed).first == 9)
			#expect(try await storage.snapshot().verifiedPieces == [2])
			await #expect(throws: StorageFailure.self) { try await storage.read(piece: 0, offset: 0, count: 1) }
			try await storage.shutdown()
		}
	}
	@Test func missingFilesStillReserveRenameTargetsAndEmptySelectionsCreateFiles() async throws {
		try await storageFixture { root in
			let (metadata, _) = try storageMetadata(root), destination = root.appendingPathComponent("download")
			let first = try await TorrentStorage.open(metadata: metadata, destination: destination, stateDirectory: root.appendingPathComponent("state1"))
			func single(_ name: String, size: Int64) throws -> TorrentMetadata {
				let fields: [Data: BencodeValue] = [Data("name".utf8): .bytes(Data(name.utf8)), Data("length".utf8): .integer(size),
					Data("piece length".utf8): .integer(16384), Data("pieces".utf8): .bytes(Data(repeating: 42, count: size == 0 ? 0 : 20))]
				return try TorrentMetadata(BencodeValue.dictionary([Data("info".utf8): .dictionary(fields)]).encoded())
			}
			let other = try await TorrentStorage.open(metadata: single("reserved", size: 1), destination: destination, stateDirectory: root.appendingPathComponent("state2"))
			await #expect(throws: StorageFailure.self) { try await first.rename([0: "reserved"]) }
			let snapshot = try await first.snapshot()
			#expect(snapshot.paths[0] == metadata.inspection.files[0].path && !snapshot.needsRecovery)
			try await other.shutdown(); try await first.shutdown()
			let empty = try await TorrentStorage.open(metadata: single("empty", size: 0), destination: destination, stateDirectory: root.appendingPathComponent("empty-state"), selected: [false])
			#expect(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("empty").path))
			try await empty.select([true])
			#expect(try Data(contentsOf: destination.appendingPathComponent("empty")).isEmpty)
			try await empty.shutdown()
		}
	}
	@Test func importRenameMoveSelectAndTrash() async throws {
		try await storageFixture { root in
			let (metadata, bytes) = try storageMetadata(root)
			let selected = metadata.inspection.files.map { !$0.pad && $0.path.hasSuffix("/a") }
			let storage = try await TorrentStorage.open(metadata: metadata, destination: root.appendingPathComponent("download"), stateDirectory: root.appendingPathComponent("state"), selected: selected)
			try await storage.importFiles(from: root)
			#expect(try Data(contentsOf: root.appendingPathComponent("source/a")) == bytes)
			for piece in 0..<storage.layout.pieceCount { #expect(try await storage.verify(piece: piece)) }
			try await storage.select(metadata.inspection.files.map { !$0.pad })
			#expect(try Data(contentsOf: root.appendingPathComponent("download/source/b")) == Data([1, 2, 3]))
			try await storage.rename([0: "renamed/a"])
			#expect(try await storage.snapshot().paths[0] == "renamed/a")
			let neighbour = root.appendingPathComponent("download/source/keep.txt")
			try Data("keep".utf8).write(to: neighbour)
			try await storage.move(to: root.appendingPathComponent("moved"))
			#expect(try Data(contentsOf: root.appendingPathComponent("moved/renamed/a")) == bytes)
			#expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("download/renamed").path))
			#expect(try Data(contentsOf: neighbour) == Data("keep".utf8))
			#expect(try await storage.snapshot().verifiedPieces.count == storage.layout.pieceCount)
			let trash = root.appendingPathComponent("Trash"), receipts = try await storage.trash(directory: trash)
			#expect(receipts.count == 2)
			#expect(try receipts.map { try Data(contentsOf: $0) }.contains(bytes))
			#expect(try await storage.snapshot().verifiedPieces.isEmpty)
			#expect(try await storage.snapshot().trashReceipts == receipts)
			try await storage.shutdown()
			let restored = try await TorrentStorage.open(metadata: metadata, destination: root, stateDirectory: root.appendingPathComponent("state"))
			#expect(try await restored.snapshot().trashReceipts == receipts)
			try await restored.shutdown()
		}
	}
	@Test func collisionAndSharedTransferPreflightLeavesSourcesUntouched() async throws {
		try await storageFixture { root in
			let (metadata, bytes) = try storageMetadata(root), destination = root.appendingPathComponent("download")
			let first = try await TorrentStorage.open(metadata: metadata, destination: destination, stateDirectory: root.appendingPathComponent("state1"))
			await #expect(throws: StorageFailure.self) { try await TorrentStorage.open(metadata: metadata, destination: destination, stateDirectory: root.appendingPathComponent("state2")) }
			try await first.importFiles(from: root)
			try Data([42]).write(to: destination.appendingPathComponent("collision"))
			await #expect(throws: StorageFailure.self) { try await first.rename([0: "renamed", 2: "collision"]) }
			#expect(try Data(contentsOf: destination.appendingPathComponent("source/a")) == bytes)
			#expect(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("renamed").path))
			#expect(try await first.snapshot().needsRecovery == false)
			try await first.shutdown()
		}
	}
	@Test func verifiedProgressRejectsExternalChangesBeforeCheckpointAndInvalidRanges() async throws {
		try await storageFixture { root in
			let (metadata, _) = try storageMetadata(root), destination = root.appendingPathComponent("download"), state = root.appendingPathComponent("state")
			let storage = try await TorrentStorage.open(metadata: metadata, destination: destination, stateDirectory: state)
			try await storage.importFiles(from: root)
			#expect(try await storage.verify(piece: 0))
			let file = try FileHandle(forWritingTo: destination.appendingPathComponent("source/a"))
			try file.write(contentsOf: Data([9])); try file.close()
			try await storage.checkpoint(downloaded: 1, uploaded: 0)
			#expect(try await storage.snapshot().verifiedPieces.isEmpty)
			await #expect(throws: StorageFailure.self) { try await storage.read(piece: -1, offset: 0, count: 1) }
			await #expect(throws: StorageFailure.self) { try await storage.write(piece: 1, offset: 10000, data: Data(repeating: 1, count: 10000)) }
			await #expect(throws: StorageFailure.self) { try await storage.write(piece: 1, offset: 4000, data: Data([1])) }
			#expect(try await storage.verify(piece: 0) == false)
			try await storage.shutdown()
			let directory = try StorageDirectory(state)
			let checkpoint = try PropertyListDecoder().decode(StorageCheckpoint.self, from: directory.read("checkpoint.plist", maximum: 16_777_216))
			for (version, corrupt, redundant): (Int, Int64, Int64) in [(99, 0, 0), (1, -1, 0), (1, 0, -1), (1, 1, 1), (1, .max, .max)] {
				var invalid = checkpoint; invalid.version = version; invalid.corruptBytes = corrupt; invalid.redundantBytes = redundant
				try directory.atomic(invalid.encoded(), path: "checkpoint.plist")
				await #expect(throws: StorageFailure.self) { try await TorrentStorage.open(metadata: metadata, destination: destination, stateDirectory: state) }
			}
		}
	}
	@Test func renamePrunesDirectoryContainingOnlyDSStore() async throws {
		try await storageFixture { root in
			let (metadata, bytes) = try storageMetadata(root), destination = root.appendingPathComponent("download")
			let storage = try await TorrentStorage.open(metadata: metadata, destination: destination, stateDirectory: root.appendingPathComponent("state"))
			try await storage.importFiles(from: root)
			let dsStore = destination.appendingPathComponent("source/.DS_Store")
			try Data([0, 0, 0, 1]).write(to: dsStore)
			try await storage.rename([0: "renamed/a", 2: "renamed/b"])
			#expect(try Data(contentsOf: destination.appendingPathComponent("renamed/a")) == bytes)
			#expect(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("source").path))
			try await storage.shutdown()
		}
	}
	@Test func metadataOnlyXattrChangeDoesNotInvalidateVerifiedPieces() async throws {
		try await storageFixture { root in
			let (metadata, _) = try storageMetadata(root), destination = root.appendingPathComponent("download")
			let storage = try await TorrentStorage.open(metadata: metadata, destination: destination, stateDirectory: root.appendingPathComponent("state"))
			try await storage.importFiles(from: root)
			for piece in 0..<storage.layout.pieceCount { #expect(try await storage.verify(piece: piece)) }
			let before = try await storage.snapshot()
			#expect(before.verifiedPieces.count == storage.layout.pieceCount)
			let target = destination.appendingPathComponent("source/a").path
			let value: [UInt8] = [1, 2, 3, 4]
			#expect(setxattr(target, "com.apple.FinderInfo.test", value, value.count, 0, 0) == 0)
			let after = try await storage.snapshot()
			#expect(after.verifiedPieces == before.verifiedPieces)
			#expect(after.integrityGeneration == before.integrityGeneration)
			try await storage.shutdown()
		}
	}
	@Test func filePrioritiesPersistAcrossReopenAndValidateCount() async throws {
		try await storageFixture { root in
			let (metadata, _) = try storageMetadata(root)
			let destination = root.appendingPathComponent("data"), state = root.appendingPathComponent("state")
			let storage = try await TorrentStorage.open(metadata: metadata, destination: destination, stateDirectory: state)
			let count = storage.layout.files.count
			#expect(try await storage.snapshot().priorities == Array(repeating: .normal, count: count))
			await #expect(throws: StorageFailure.invalid("priority count")) { try await storage.setPriorities([.high]) }
			var updated = Array(repeating: StorageFilePriority.normal, count: count)
			updated[0] = .high
			if let lastNonPad = storage.layout.files.lastIndex(where: { !$0.pad }), lastNonPad > 0 { updated[lastNonPad] = .low }
			try await storage.setPriorities(updated)
			let expected = updated.enumerated().map { storage.layout.files[$0.offset].pad ? StorageFilePriority.normal : $0.element }
			#expect(try await storage.snapshot().priorities == expected)
			try await storage.shutdown()
			let reopened = try await TorrentStorage.open(metadata: metadata, destination: destination, stateDirectory: state)
			#expect(try await reopened.snapshot().priorities == expected)
			try await reopened.shutdown()
		}
	}
	@Test func cancelledOrMetadataOnlyTrustedReadPreservesVerifiedPiece() async throws {
		try await storageFixture { root in
			let (metadata, bytes) = try storageMetadata(root)
			let state = try StorageState(metadata: metadata, layout: StorageLayout(metadata: metadata), destination: root.appendingPathComponent("data"), stateDirectory: root.appendingPathComponent("state"), selected: nil, coordinator: StorageCoordinator(), readPolicy: .trustedVerified, event: { _ in }, check: {})
			try state.write(piece: 0, offset: 0, data: bytes.prefix(16384), check: {})
			#expect(try state.verify(piece: 0, check: {}))
			let generation = state.integrityGeneration
			// A cancelled upload read must not clear the verified bit.
			#expect(throws: CancellationError.self) {
				_ = try state.verifiedPiece(0, check: { throw CancellationError() })
			}
			#expect(state.record.contains(0))
			#expect(try state.snapshot().verifiedPieces == [0])
			// A metadata-only xattr change during a trusted upload read must succeed and keep the verified bit.
			let file = root.appendingPathComponent("data/source/a")
			var touched = false
			let read = try state.verifiedPiece(0, check: {
				if !touched {
					touched = true
					let value = Data("finder-tag".utf8)
					_ = value.withUnsafeBytes { setxattr(file.path, "com.apple.quarantine.test", $0.baseAddress, $0.count, 0, 0) }
				}
			})
			#expect(touched)
			#expect(read == bytes.prefix(16384))
			#expect(state.record.contains(0))
			#expect(state.integrityGeneration == generation)
		}
	}
	@Test func trustedVerifiedReadSupportsPiecesLargerThanOneMiB() async throws {
		try await storageFixture { root in
			let pieceLength = 2_097_152
			let payload = Data((0..<pieceLength).map { UInt8(($0 * 31 + $0 / 131) % 251) })
			let hash = TorrentHasher.hash(payload).sha1
			let info: [Data: BencodeValue] = [
				Data("name".utf8): .bytes(Data("large.bin".utf8)),
				Data("length".utf8): .integer(Int64(pieceLength)),
				Data("piece length".utf8): .integer(Int64(pieceLength)),
				Data("pieces".utf8): .bytes(hash)
			]
			let metadata = try TorrentMetadata(BencodeValue.dictionary([Data("info".utf8): .dictionary(info)]).encoded())
			let storage = try await TorrentStorage.open(metadata: metadata, destination: root.appendingPathComponent("data"), stateDirectory: root.appendingPathComponent("state"), readPolicy: .trustedVerified)
			for offset in stride(from: 0, to: pieceLength, by: 1_048_576) {
				try await storage.write(piece: 0, offset: offset, data: payload[offset..<(offset + 1_048_576)])
			}
			#expect(try await storage.verify(piece: 0))
			let read = try await storage.readVerifiedPiece(0)
			#expect(read == payload)
			#expect(try await storage.snapshot().verifiedPieces == [0])
			try await storage.shutdown()
		}
	}
}
