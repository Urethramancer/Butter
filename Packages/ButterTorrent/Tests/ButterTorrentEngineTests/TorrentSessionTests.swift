import Foundation
import Darwin
import Testing
import ButterTorrentMetadata
import ButterTorrentNetworking
@testable import ButterTorrentStorage
@testable import ButterTorrentEngine

extension NativeSessionTests { @Suite struct TorrentSessionTests {
	@Test(arguments: [false, true], [false, true]) func removalWorksWithoutListingTrash(_ running: Bool, _ partial: Bool) async throws {
		try await withSession { fixture, session, _, source in
			let fm = FileManager.default
			let destination = fixture.root.appendingPathComponent(partial ? "partial" : "source")
			if partial {
				try fm.createDirectory(at: destination.appendingPathComponent("bundle"), withIntermediateDirectories: true)
				try Data(fixture.bytes.prefix(300)).write(to: destination.appendingPathComponent("bundle/a"))
			}
			let neighbour = destination.appendingPathComponent("unrelated.txt"), sentinel = Data("preserve unrelated files".utf8)
			try sentinel.write(to: neighbour)
			_ = try await session.add(id: "transfer", source: source, destination: destination)
			if running {
				try await session.run(id: "transfer", running: true)
				try await eventually { try await session.snapshot().transfers.first?.state.running == true }
			}
			let files = fixture.metadata.inspection.files.map { destination.appendingPathComponent($0.path) }
			let expected = try files.filter { fm.fileExists(atPath: $0.path) }.map { try Data(contentsOf: $0) }
			let trash = fixture.root.appendingPathComponent("Trash")
			try fm.createDirectory(at: trash, withIntermediateDirectories: true)
			let existing = trash.appendingPathComponent("unrelated.txt"); try sentinel.write(to: existing)
			#expect(chmod(trash.path, 0o300) == 0)
			defer { chmod(trash.path, 0o700) }
			let receipts = try await session.remove(id: "transfer", trash: true, trashDirectory: trash)
			#expect(receipts.count == expected.count)
			#expect(try Set(receipts.map { try Data(contentsOf: $0) }) == Set(expected))
			let remaining = files.filter { fm.fileExists(atPath: $0.path) }.map(\.lastPathComponent)
			#expect(remaining.isEmpty, "Managed files left behind: \(remaining)")
			#expect(try Data(contentsOf: neighbour) == sentinel)
			#expect(try Data(contentsOf: existing) == sentinel)
			#expect(try await session.snapshot().transfers.isEmpty)
		}
	}
	@Test(arguments: [2, 3]) func sparseDownloadsAcquireHashesAndRestoreNativeCounters(_ version: Int) async throws {
		let fixture = try V2Fixture(version: version), library = fixture.root.appendingPathComponent("library"), source = fixture.root.appendingPathComponent("input.torrent")
		let sparse = try TorrentMetadata(infoBytes: fixture.metadata.originalInfo, expected: fixture.metadata.hashes)
		try sparse.document.original.write(to: source)
		let clock = EngineClock(), session = TorrentSession(storage: library, configuration: plainTransferConfiguration(), clock: clock)
		do {
			_ = try await session.add(id: "transfer", source: source, destination: fixture.root.appendingPathComponent("download"))
			try await session.save(id: "transfer")
			#expect(try await session.snapshot().transfers[0].state.storage.verifiedPieces.isEmpty)
			await #expect(throws: MetadataError.invalid("piece layers are incomplete")) { try await session.export(id: "transfer") }
			let seed = try await fixture.engine("seed", seed: true), (endpoint, accepting) = try await fixture.provider(seed)
			try await session.run(id: "transfer", running: true)
			let firstExport = Task { try await session.export(id: "transfer") }, secondExport = Task { try await session.export(id: "transfer") }
			try await waitForExportTimer(clock); try await waitForExportTimer(clock)
			_ = try await session.connect(id: "transfer", to: endpoint); try await accepting.value
			try await eventually { try await session.snapshot().transfers[0].state.transfer?.complete == true }
			let first = try await exportValue(firstExport), second = try await exportValue(secondExport)
			#expect(first == second)
			#expect(try TorrentMetadata(first).pieceLayers == fixture.metadata.pieceLayers)
			let active = try await session.snapshot()
			#expect(active.transfers[0].state.transfer?.peers.contains { $0.endpoint == endpoint && $0.client == ClientIdentity.default.extendedClientName && $0.transport == .tcp } == true)
			try await session.pause(id: "transfer")
			let snapshot = try await session.snapshot(), downloaded = snapshot.transfers[0].state.storage.downloaded
			#expect(downloaded > 0)
			#expect(try TorrentMetadata(await session.export(id: "transfer")).pieceLayers == fixture.metadata.pieceLayers)
			_ = try await session.remove(id: "transfer", retainState: true)
			_ = try await session.add(id: "transfer", source: source, destination: fixture.root.appendingPathComponent("download"), restore: true)
			#expect(try await session.snapshot().transfers[0].state.storage.downloaded == downloaded)
			_ = try await session.remove(id: "transfer")
		} catch { try? await cleanup(session); await fixture.close(); throw error }; await fixture.close()
	}
	@Test func waitingExportsSettleOnCancellationTimeoutRemovalAndShutdown() async throws {
		let fixture = try V2Fixture(version: 2), clock = EngineClock()
		let source = fixture.root.appendingPathComponent("sparse.torrent"), destination = fixture.root.appendingPathComponent("download")
		let session = TorrentSession(storage: fixture.root.appendingPathComponent("library"), configuration: plainTransferConfiguration(), clock: clock)
		do {
			let sparse = try TorrentMetadata(infoBytes: fixture.metadata.originalInfo, expected: fixture.metadata.hashes)
			try sparse.document.original.write(to: source)
			_ = try await session.add(id: "transfer", source: source, destination: destination)
			try await session.run(id: "transfer", running: true)
			let cancelled = Task { try await session.export(id: "transfer") }, timedOut = Task { try await session.export(id: "transfer") }
			try await waitForExportTimer(clock); try await waitForExportTimer(clock)
			cancelled.cancel()
			await #expect(throws: CancellationError.self) { try await exportValue(cancelled) }
			clock.advance(15)
			await #expect(throws: SessionExportFailure.timedOut) { try await exportValue(timedOut) }
			let removed = Task { try await session.export(id: "transfer") }
			try await waitForExportTimer(clock)
			_ = try await session.remove(id: "transfer")
			await #expect(throws: SessionExportFailure.stopped) { try await exportValue(removed) }
			_ = try await session.add(id: "transfer", source: source, destination: destination)
			try await session.run(id: "transfer", running: true)
			let stopped = Task { try await session.export(id: "transfer") }
			try await waitForExportTimer(clock)
			try await session.shutdown()
			await #expect(throws: SessionExportFailure.stopped) { try await exportValue(stopped) }
			try await session.close()
		} catch { try? await session.close(); await fixture.close(); throw error }
		await fixture.close()
	}
	private func waitForExportTimer(_ clock: EngineClock) async throws {
		try await engineDeadline { while try await clock.nextSleep() != 15 {} }
	}
	private func exportValue(_ task: Task<Data, Error>) async throws -> Data {
		try await engineDeadline {
			try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
		}
	}
	@Test func anotherSessionCannotForgetLiveCheckpointState() async throws {
		try await withSession { fixture, session, library, source in
			_ = try await session.add(id: "transfer", source: source, destination: fixture.root.appendingPathComponent("source"))
			let other = TorrentSession(storage: library)
			await #expect(throws: StorageFailure.self) { try await other.forget(id: "transfer") }
			#expect(try await session.snapshot().transfers.count == 1)
			_ = try await session.remove(id: "transfer", retainState: true)
			try await other.forget(id: "transfer")
			#expect(!FileManager.default.fileExists(atPath: library.appendingPathComponent("transfer.torrent").path))
		}
	}
	@Test func concurrentImportsPublishOneOwnerAndFailedImportsReleaseTheirState() async throws {
		try await withSession { fixture, session, library, source in
			let blocked = fixture.root.appendingPathComponent("blocked"); try Data([1]).write(to: blocked)
			await #expect(throws: (any Error).self) { try await session.add(id: "failed", source: source, destination: blocked) }
			#expect(try FileManager.default.contentsOfDirectory(atPath: library.path).allSatisfy { !$0.hasPrefix(".native-") })
			let destination = fixture.root.appendingPathComponent("source")
			let results = try await withThrowingTaskGroup(of: SessionImport.self) { group in
				for index in 0..<16 { group.addTask { try await session.add(id: "transfer-\(index)", source: source, destination: destination) } }
				var results: [SessionImport] = []; for try await result in group { results.append(result) }; return results
			}
			#expect(results.filter { !$0.duplicate }.count == 1 && Set(results.map(\.id)).count == 1)
			#expect(try await session.snapshot().transfers.count == 1)
			try FileManager.default.removeItem(at: source)
			let exported = try await session.export(id: results[0].id)
			#expect(try TorrentMetadata(exported).originalInfo == fixture.metadata.originalInfo)
		}
	}
	@Test func retainedStateRestoresPathsSelectionTrackersAndIgnoresTheOriginalSource() async throws {
		try await withSession { fixture, session, library, source in
			_ = try await session.add(id: "transfer", source: source, destination: fixture.root.appendingPathComponent("source"))
			try await session.changeStorage(id: "transfer", change: .rename([0: "bundle/renamed"]))
			try await session.changeStorage(id: "transfer", change: .select([true, false, true, true]))
			try await session.appendTracker(id: "transfer", tracker: "http://127.0.0.1:8000/announce")
			try await session.shutdown(); _ = try await session.remove(id: "transfer", retainState: true)
			try FileManager.default.removeItem(at: source)
			let restored = TorrentSession(storage: library, configuration: plainTransferConfiguration())
			do {
				_ = try await restored.add(id: "transfer", source: source, destination: fixture.root.appendingPathComponent("wrong"), restore: true)
				let snapshot = try #require(await restored.snapshot().transfers.first)
				#expect(!snapshot.state.running && snapshot.state.storage.paths[0] == "bundle/renamed")
				#expect(snapshot.state.storage.selected == [true, false, true, true] && snapshot.state.storage.verifiedPieces.isEmpty)
				#expect(snapshot.state.storage.pendingVerificationCount == 3)
				#expect(snapshot.metadata.trackerTiers == [["http://127.0.0.1:8000/announce"]])
				#expect(snapshot.state.storage.destination == fixture.root.appendingPathComponent("source"))
				#expect(try TorrentMetadata(await restored.export(id: "transfer")).originalInfo == fixture.metadata.originalInfo)
				try await restored.recheck(id: "transfer")
				#expect(try await restored.snapshot().transfers[0].state.storage.verifiedPieces.count == 3)
				_ = try await restored.remove(id: "transfer")
			} catch { _ = try? await restored.remove(id: "transfer", retainState: true); throw error }
		}
	}
	@Test func unknownStateFilesPreventDiscardAndLegacyResumeFilesAreRetained() async throws {
		try await withSession { fixture, session, library, source in
			_ = try await session.add(id: "transfer", source: source, destination: fixture.root.appendingPathComponent("source"))
			let names = try FileManager.default.contentsOfDirectory(atPath: library.path)
			let state = library.appendingPathComponent(try #require(names.first { $0.hasPrefix(".native-") }))
			let unknown = state.appendingPathComponent("review.txt"), legacy = library.appendingPathComponent("transfer.resume")
			let sentinel = Data("retain these bytes".utf8); try sentinel.write(to: unknown); try sentinel.write(to: legacy)
			await #expect(throws: StorageFailure.self) { try await session.remove(id: "transfer") }
			#expect(try Data(contentsOf: unknown) == sentinel && Data(contentsOf: legacy) == sentinel)
			let failed = try #require(await session.snapshot().transfers.first); #expect(!failed.error.isEmpty && !failed.state.running)
			await #expect(throws: StorageFailure.self) { try await session.forget(id: "transfer") }
			try await session.retry(id: "transfer")
			let retried = try #require(await session.snapshot().transfers.first); #expect(retried.error.isEmpty && !retried.state.running)
			#expect(try Data(contentsOf: unknown) == sentinel)
			try FileManager.default.removeItem(at: unknown); _ = try await session.remove(id: "transfer")
			#expect(!FileManager.default.fileExists(atPath: state.path))
			#expect(try Data(contentsOf: legacy) == sentinel)
		}
	}
	@Test func restoredStateRefusesASymlinkedCheckpointRoot() async throws {
		try await withSession { fixture, session, library, source in
			_ = try await session.add(id: "transfer", source: source, destination: fixture.root.appendingPathComponent("source"))
			_ = try await session.remove(id: "transfer", retainState: true)
			let names = try FileManager.default.contentsOfDirectory(atPath: library.path)
			let state = library.appendingPathComponent(try #require(names.first { $0.hasPrefix(".native-") })), retained = fixture.root.appendingPathComponent("retained-state")
			try FileManager.default.moveItem(at: state, to: retained); try FileManager.default.createSymbolicLink(at: state, withDestinationURL: retained)
			let before = try Data(contentsOf: retained.appendingPathComponent("checkpoint.plist"))
			await #expect(throws: (any Error).self) { try await session.add(id: "transfer", source: source, destination: fixture.root.appendingPathComponent("source"), restore: true) }
			#expect(try Data(contentsOf: retained.appendingPathComponent("checkpoint.plist")) == before)
			try FileManager.default.removeItem(at: state); try FileManager.default.moveItem(at: retained, to: state)
			_ = try await session.add(id: "transfer", source: source, destination: fixture.root.appendingPathComponent("source"), restore: true)
		}
	}
	@Test func transfersRotateDistinctPeerIDsWithConfiguredIdentity() async throws {
		let first = try V2Fixture(version: 2), second = try V2Fixture(version: 3)
		let library = first.root.appendingPathComponent("library")
		let sourceA = first.root.appendingPathComponent("a.torrent"), sourceB = second.root.appendingPathComponent("b.torrent")
		try first.metadata.document.original.write(to: sourceA)
		try second.metadata.document.original.write(to: sourceB)
		var configuration = plainTransferConfiguration()
		configuration.identity = ClientIdentity(version: "0.20.2")
		let session = TorrentSession(storage: library, configuration: configuration)
		let peer = try await first.engine("peerA", seed: true), other = try await second.engine("peerB", seed: true)
		let (endpointA, acceptA) = try await first.provider(peer), (endpointB, acceptB) = try await second.provider(other)
		do {
			_ = try await session.add(id: "a", source: sourceA, destination: first.root.appendingPathComponent("dl-a"))
			_ = try await session.add(id: "b", source: sourceB, destination: second.root.appendingPathComponent("dl-b"))
			try await session.run(id: "a", running: true); try await session.run(id: "b", running: true)
			_ = try await session.connect(id: "a", to: endpointA); try await acceptA.value
			_ = try await session.connect(id: "b", to: endpointB); try await acceptB.value
			try await eventually {
				let a = await peer.snapshot().peers.first, b = await other.snapshot().peers.first
				return a?.peerID != nil && !(a?.client.isEmpty ?? true) && b?.peerID != nil && !(b?.client.isEmpty ?? true)
			}
			let seenA = try #require(await peer.snapshot().peers.first)
			let seenB = try #require(await other.snapshot().peers.first)
			#expect(seenA.peerID != seenB.peerID)
			#expect(seenA.peerID?.prefix(8) == Data("-Bu0K20-".utf8))
			#expect(seenB.peerID?.prefix(8) == Data("-Bu0K20-".utf8))
			#expect(seenA.client == "Butter 0.20.2" && seenB.client == "Butter 0.20.2")
			try await cleanup(session); await first.close(); await second.close()
		} catch { try? await cleanup(session); await first.close(); await second.close(); throw error }
	}
	@Test func pendingJournalAllowsRemoveAndRecheckRecovery() async throws {
		try await withSession { fixture, session, library, source in
			let destination = fixture.root.appendingPathComponent("source")
			_ = try await session.add(id: "transfer", source: source, destination: destination)
			try await session.save(id: "transfer")
			_ = try await session.remove(id: "transfer", retainState: true)
			let names = try FileManager.default.contentsOfDirectory(atPath: library.path)
			let state = library.appendingPathComponent(try #require(names.first { $0.hasPrefix(".native-") }))
			let checkpoint = try PropertyListDecoder().decode(StorageCheckpoint.self, from: Data(contentsOf: state.appendingPathComponent("checkpoint.plist")))
			let journal = StorageJournal(before: checkpoint, after: checkpoint, entries: [])
			try journal.encoded().write(to: state.appendingPathComponent("operation.plist"))

			let reopened = TorrentSession(storage: library, configuration: plainTransferConfiguration())
			do {
				_ = try await reopened.add(id: "transfer", source: source, destination: destination, restore: true)
				let pending = try #require(await reopened.snapshot().transfers.first)
				#expect(pending.state.storage.needsRecovery)
				// Verify Local Data recovers a pending journal before validating pieces.
				try await reopened.recheck(id: "transfer")
				let recovered = try #require(await reopened.snapshot().transfers.first)
				#expect(!recovered.state.storage.needsRecovery && recovered.error.isEmpty)

				// Plain Remove (trash: false) must always succeed even when a journal is pending.
				try await reopened.close()
				try journal.encoded().write(to: state.appendingPathComponent("operation.plist"))
				let removing = TorrentSession(storage: library, configuration: plainTransferConfiguration())
				_ = try await removing.add(id: "transfer", source: source, destination: destination, restore: true)
				#expect(try #require(await removing.snapshot().transfers.first).state.storage.needsRecovery)
				_ = try await removing.remove(id: "transfer", trash: false)
				#expect(try await removing.snapshot().transfers.isEmpty)
				#expect(FileManager.default.fileExists(atPath: destination.appendingPathComponent("bundle/a").path))
				try await removing.close()
			} catch { try? await reopened.close(); throw error }
		}
	}
	private func withSession(_ body: (TransferFixture, TorrentSession, URL, URL) async throws -> Void) async throws {
		let fixture = try TransferFixture(), library = fixture.root.appendingPathComponent("library"), source = fixture.root.appendingPathComponent("input.torrent")
		try fixture.metadata.document.original.write(to: source)
		let session = TorrentSession(storage: library, configuration: plainTransferConfiguration())
		do { try await body(fixture, session, library, source); try await cleanup(session); await fixture.clean() }
		catch { try? await cleanup(session); await fixture.clean(); throw error }
	}
	private func cleanup(_ session: TorrentSession) async throws {
		try await session.shutdown()
		for entry in try await session.snapshot().transfers { _ = try await session.remove(id: entry.id, retainState: true) }
	}
}
}
