import Foundation
import Darwin

extension TorrentStorage {
	public func recover(acceptMatchingCopies: Bool = false) async throws {
		await drainCheckpointTimer()
		try await worker.run(bulk: true) { [state] cancellation in try state.recover(acceptMatchingCopies: acceptMatchingCopies, check: cancellation.check) }
	}
	public func rename(_ changes: [Int: String]) async throws {
		try await flush()
		try await worker.run(bulk: true) { [state] cancellation in
			try state.ready(); state.closeOpenWriteFiles(); var after = state.record
			for (index, path) in changes {
				guard state.layout.files.indices.contains(index), !state.layout.files[index].pad else { throw StorageFailure.invalid("rename index") }
				_ = try StorageLayout.components(path); after.paths[index] = path
			}
			try StorageLayout.validatePaths(after.paths.indices.filter { !state.layout.files[$0].pad }.map { after.paths[$0] })
			var entries: [StorageJournal.Entry] = []
			for index in changes.keys.sorted() where !after.spilled[index] && after.paths[index] != state.record.paths[index] {
				if let entry = try state.entry(index, source: state.payload, path: state.record.paths[index], target: state.payload, destination: after.paths[index], move: true, check: cancellation.check) { entries.append(entry) }
			}
			try state.perform(after: after, entries: entries, check: cancellation.check)
		}
	}
	public func move(to destination: URL) async throws {
		try await flush()
		try await worker.run(bulk: true) { [state] cancellation in
			try state.ready(); state.closeOpenWriteFiles(); let target = try StorageDirectory(destination)
			if target.url == state.payload.url { return }
			var after = state.record; after.destination = target.url.path
			var entries: [StorageJournal.Entry] = []
			for index in after.paths.indices where !state.layout.files[index].pad && !after.spilled[index] {
				if let entry = try state.entry(index, source: state.payload, path: after.paths[index], target: target, destination: after.paths[index], move: true, check: cancellation.check) { entries.append(entry) }
			}
			try state.perform(after: after, entries: entries, check: cancellation.check)
		}
	}
	public func select(_ selected: [Bool]) async throws {
		try await flush()
		try await worker.run(bulk: true) { [state] cancellation in
			try state.ready(); state.closeOpenWriteFiles()
			guard selected.count == state.layout.files.count else { throw StorageFailure.invalid("selection count") }
			var after = state.record, entries: [StorageJournal.Entry] = []
			for index in selected.indices {
				after.selected[index] = selected[index] && !state.layout.files[index].pad
				if after.selected[index] && after.spilled[index] {
					let (source, path) = state.location(index)
					if let entry = try state.entry(index, source: source, path: path, target: state.payload, destination: after.paths[index], move: true, check: cancellation.check) { entries.append(entry) }
					after.spilled[index] = false
				}
			}
			try state.perform(after: after, entries: entries, check: cancellation.check)
		}
	}
	public func setPriorities(_ priorities: [StorageFilePriority]) async throws {
		try await worker.run { [state] cancellation in
			try state.ready(); try cancellation.check()
			guard priorities.count == state.layout.files.count else { throw StorageFailure.invalid("priority count") }
			let values = priorities.enumerated().map { state.layout.files[$0.offset].pad ? StorageFilePriority.normal.rawValue : $0.element.rawValue }
			state.record.priorities = values.allSatisfy({ $0 == StorageFilePriority.normal.rawValue }) ? nil : values
			try state.save()
		}
	}
	/// Copies existing files without removing the import source or trusting their hashes.
	public func importFiles(from directory: URL) async throws {
		try await flush()
		try await worker.run(bulk: true) { [state] cancellation in
			try state.ready(); let source = try StorageDirectory(directory, create: false)
			var entries: [StorageJournal.Entry] = []
			for index in state.record.paths.indices where !state.layout.files[index].pad {
				let (target, path) = state.location(index)
				if state.layout.files[index].size == 0, let existing = try target.inspect(path) {
					guard existing.size == 0 else { throw StorageFailure.collision(path) }
					if let original = try source.inspect(state.record.paths[index]), original.size != 0 { throw StorageFailure.invalid("import file length") }
					continue
				}
				if let entry = try state.entry(index, source: source, path: state.record.paths[index], target: target, destination: path, move: false, check: cancellation.check) {
					guard entry.original.size == state.layout.files[index].size else { throw StorageFailure.invalid("import file length") }; entries.append(entry)
				}
			}
			try state.perform(after: state.record, entries: entries, check: cancellation.check)
		}
	}
	/// Uses the system Trash by default; fixtures may supply a disposable Trash directory.
	public func trash(directory: URL? = nil) async throws -> [URL] {
		guard let directory else {
			#if os(macOS)
			await drainCheckpointTimer()
			return try await worker.run(bulk: true) { [state] cancellation in
				try state.trashInSystem(check: cancellation.check)
			}
			#else
			throw StorageFailure.invalid("supply a Trash directory on this platform")
			#endif
		}
		try await flush()
		return try await worker.run(bulk: true) { [state] cancellation in
			try state.ready(); state.closeOpenWriteFiles()
			let target = try StorageDirectory(directory)
			var entries: [StorageJournal.Entry] = [], after = state.record
			after.verified = Data(repeating: 0, count: after.verified.count)
			for index in after.paths.indices where !state.layout.files[index].pad {
				let (source, path) = state.location(index)
				let receipt = state.trashName(index)
				if let entry = try state.entry(index, source: source, path: path, target: target, destination: receipt, move: true, check: cancellation.check) {
					entries.append(entry); after.receipts.append(target.url.appendingPathComponent(receipt).path)
				}
			}
			guard after.receipts.count <= 50_000 else { throw StorageFailure.limit("Trash receipts") }
			try state.perform(after: after, entries: entries, check: cancellation.check)
			return entries.map { target.url.appendingPathComponent($0.destination) }
		}
	}
}

extension StorageState {
	func trashName(_ index: Int) -> String {
		let basename = URL(fileURLWithPath: record.paths[index]).lastPathComponent
		return UUID().uuidString + "-" + String(decoding: basename.utf8.prefix(160), as: UTF8.self)
	}
	func entry(_ index: Int, source: StorageDirectory, path: String, target: StorageDirectory, destination: String, move: Bool, check: () throws -> Void) throws -> StorageJournal.Entry? {
		try check()
		// Check every destination before journalling or touching a source.
		guard try target.inspect(destination) == nil else { throw StorageFailure.collision(destination) }
		guard let original = try source.inspect(path) else { return nil }
		var volume = stat()
		guard fstat(target.fd, &volume) == 0 else { throw diskError("Cannot inspect target volume") }
		let parent = (destination as NSString).deletingLastPathComponent
		let temporary = (parent.isEmpty ? "" : parent + "/") + ".butter-copy-" + UUID().uuidString
		let copy = !move || original.device != volume.st_dev
		let digest = copy ? try source.digest(path, check: check) : Data(repeating: 0, count: 32)
		return StorageJournal.Entry(index: index, sourceRoot: source.url.path, source: path, destinationRoot: target.url.path, destination: destination,
			sourceDirectory: try source.identity(), targetDirectory: try target.identity(),
			original: original, digest: digest, copy: copy, removeSource: move,
			temporary: temporary, fastRename: copy ? nil : true)
	}
}
