import SwiftUI
import Combine
import AppKit
import OSLog
import UserNotifications
import UniformTypeIdentifiers

struct RenamePathTarget: Equatable {
	var torrentID: String
	var path: String
}

struct AddRequest: Identifiable {
	var id = UUID()
	var source: String
	var preview: MetadataPreview?
	var destination: String
	var start: Bool
	var tracker = ""
	var selected: Set<Int> = []
}
@MainActor final class TransferStore: ObservableObject {
	@Published var preferences = Preferences()
	@Published var records: [TransferRecord] = []
	@Published var transfers: [TransferSnapshot] = []
	@Published var selection: Set<String> = [] { didSet { selectionRevision &+= 1 } }
	private var selectionRevision: UInt64 = 0
	@Published var addRequest: AddRequest?
	@Published private(set) var issues: [StatusIssue] = []
	@Published var showStatusTray = false
	@Published var networkError = ""
	var error: String? { issues.first?.detail }
	private var operationalIssues: [String: StatusIssue] = [:]
	private var operationalOrder: [String] = []
	@Published var portStatus = "Not checked"
	@Published var boundPort = 0
	@Published var udpBound = false
	@Published var ready = false
	@Published var creating = false
	@Published var creationProgress = 0.0
	@Published var showCreator = false
	@Published var showMagnet = false
	@Published var showInspector = true
	@Published var renamingTransferID: String?
	@Published var renamingPath: RenamePathTarget?
	@Published var pendingRemoval: Set<String> = []
	private let root: URL
	let engine: any EngineOperations
	let allowsSystemIntegration: Bool
	private let automaticPolling: Bool
	private let now: () -> Date
	private let storage: any StatePersisting
	private let watcher = FolderWatcher()
	private var scheduler = TransferScheduler()
	private var decisions: [String: ScheduleDecision] = [:]
	private var watchedImports = Set<String>()
	private var failedWatch: [String: Date] = [:]
	private var pendingAdds: [String] = []
	private var preparingAdd = false
	private var polling: Task<Void, Never>?
	private var lastSave = Date.distantPast
	private var moving = Set<String>()
	private var renaming = Set<String>()
	private var repairing = Set<String>()
	private var refreshing = false
	private var starting = false
	private var loadedState = false
	private var shuttingDown = false
	private let shutdownTimeout: TimeInterval
	private var shutdownTask: Task<Void, Never>?
	private var shutdownResult: Bool?
	private var shutdownExpired = false
	private var cleanMarkerMayBeSet = false
	private var activeOperations = 0
	private var saving: Task<Bool, Never>?
	private var notified = Set<String>()
	private var observedErrors: [String: String] = [:]
	private var restoreFailures: [String: String] = [:]
	private var removing = Set<String>()
	private let logger = Logger(subsystem: "net.grimdork.Butter", category: "errors")
	init(root: URL? = nil, engine: (any EngineOperations)? = nil, storage: (any StatePersisting)? = nil, automaticPolling: Bool = true, allowsSystemIntegration: Bool = true, now: @escaping () -> Date = Date.init, shutdownTimeout: TimeInterval = 20) {
		precondition(shutdownTimeout.isFinite && shutdownTimeout > 0)
		self.shutdownTimeout = shutdownTimeout
		self.root = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!.appendingPathComponent("Butter", isDirectory: true)
		self.storage = storage ?? StateStorage(root: self.root)
		self.engine = engine ?? SwiftEngineClient(storage: self.root.appendingPathComponent("Engine", isDirectory: true))
		self.automaticPolling = automaticPolling
		self.allowsSystemIntegration = allowsSystemIntegration
		self.now = now
	}
	private static func isCorruptSavedState(_ error: Error) -> Bool {
		if error is DecodingError { return true }
		let nsError = error as NSError
		return nsError.domain == "Butter.Storage" && (nsError.code == 2 || nsError.code == 3)
	}
	func start() async {
		guard !ready && !starting && !shuttingDown else { return }
		starting = true; defer { starting = false }
		do {
			let saved: SavedState
			do {
				saved = try await storage.load()
			} catch where Self.isCorruptSavedState(error) {
				let backup = await storage.backupCorruptState()
				saved = SavedState()
				let suffix = backup.map { " A backup was saved to \($0.lastPathComponent)." } ?? ""
				reportMessage("Saved preferences were invalid and reset to defaults.\(suffix)", key: "state-load", title: "Saved State", dismissible: true)
			}
			preferences = saved.preferences; records = saved.transfers; watchedImports = saved.watchedImports
			var launchState = saved; launchState.cleanShutdown = false
			try await storage.save(launchState)
			loadedState = true
			_ = try await engine.perform("restorePolicy", ["cleanShutdown": saved.cleanShutdown])
			try await applyBandwidthLimits()
			if !allowsSystemIntegration {
				preferences.incompleteFolder = root.appendingPathComponent("Downloads").path
				preferences.port = 0
			}
			await applyNetwork()
			for record in records { await restore(record) }
			ready = true
			if !shuttingDown { startPolling() }
			await nextAdd()
		} catch { report(error, key: "state-load", title: "Saved State", dismissible: false) }
	}
	func report(_ error: Error, key: String = "operation", title: String = "Operation", transferID: String? = nil, dismissible: Bool = true) {
		reportMessage(error.localizedDescription, key: key, title: title, transferID: transferID, dismissible: dismissible)
	}
	func reportMessage(_ message: String, key: String, title: String, transferID: String? = nil, dismissible: Bool = true) {
		let issue = StatusIssue(id: key, title: title, detail: message, transferID: transferID, dismissible: dismissible)
		let changed = operationalIssues[key] != issue
		operationalIssues[key] = issue
		if !operationalOrder.contains(key) { operationalOrder.append(key) }
		if changed { logger.error("Operation failed; an actionable issue is visible in the status tray.") }
		rebuildIssues()
	}
	func clearIssue(_ key: String) {
		guard operationalIssues.removeValue(forKey: key) != nil else { return }
		operationalOrder.removeAll { $0 == key }
		rebuildIssues()
	}
	func dismissIssue(_ id: String) {
		guard operationalIssues[id]?.dismissible == true else { return }
		clearIssue(id)
	}
	private func clearIssues(forTransfer id: String) {
		let keys = operationalOrder.filter { operationalIssues[$0]?.transferID == id }
		guard !keys.isEmpty else { return }
		for key in keys { operationalIssues.removeValue(forKey: key) }
		operationalOrder.removeAll { keys.contains($0) }
		rebuildIssues()
	}
	private func rebuildIssues() {
		var result: [StatusIssue] = []
		var seen: Set<String> = []
		if !networkError.isEmpty {
			result.append(StatusIssue(id: "network", title: "Network", detail: networkError, transferID: nil, dismissible: false))
			seen.insert("network")
		}
		for torrent in transfers where !torrent.error.isEmpty {
			let key = "transfer:\(torrent.id)"
			result.append(StatusIssue(id: key, title: title(torrent), detail: torrent.error, transferID: torrent.id, dismissible: false))
			seen.insert(key)
		}
		for record in records where record.moveFailed {
			let transferKey = "transfer:\(record.id)"
			let moveKey = "move:\(record.id)"
			guard !seen.contains(transferKey), operationalIssues[moveKey] == nil else { continue }
			let name = record.name ?? (record.source.hasPrefix("magnet:") ? "Transfer" : URL(fileURLWithPath: record.source).lastPathComponent)
			result.append(StatusIssue(id: moveKey, title: name, detail: "Could not move completed data to destination.", transferID: record.id, dismissible: false))
			seen.insert(moveKey)
		}
		for key in operationalOrder {
			if let issue = operationalIssues[key], !seen.contains(key) {
				result.append(issue)
				seen.insert(key)
			}
		}
		if issues != result { issues = result }
	}
	private func transferLabel(_ id: String) -> String {
		if let torrent = transfers.first(where: { $0.id == id }) { return title(torrent) }
		if let record = record(id) { return record.name ?? (record.source.hasPrefix("magnet:") ? "Transfer" : URL(fileURLWithPath: record.source).lastPathComponent) }
		return "Transfer"
	}
	private func restore(_ record: TransferRecord) async {
		do {
			let result = try JSONSerialization.jsonObject(with: await engine.perform("add", ["id": record.id, "source": record.source, "destination": record.destination, "restore": true])) as? [String: Any]
			if result?["duplicate"] as? Bool == true, let existing = result?["id"] as? String, existing != record.id {
				records.removeAll { $0.id == record.id }; selection = [existing]
			}
			restoreFailures[record.id] = nil
		} catch { restoreFailures[record.id] = error.localizedDescription; logger.error("Transfer restoration failed; details are visible on the transfer."); rebuildIssues() }
	}
	private func startPolling() {
		guard automaticPolling && polling == nil else { return }
		polling = Task { [weak self] in
			while !Task.isCancelled {
				await self?.refresh()
				try? await Task.sleep(for: .seconds(1))
			}
		}
	}
	@discardableResult func persist(cleanShutdown: Bool = false) async -> Bool {
		guard loadedState else {
			reportMessage("Saved state could not be loaded. Restore or repair state.json before saving changes.", key: "state-load", title: "Saved State", dismissible: false)
			return false
		}
		if cleanShutdown { cleanMarkerMayBeSet = true }
		let state = SavedState(preferences: preferences, transfers: records, watchedImports: watchedImports, cleanShutdown: cleanShutdown)
		let previous = saving
		let task = Task {
			_ = await previous?.value
			do { try await storage.save(state); clearIssue("save-state"); return true }
			catch { report(error, key: "save-state", title: "Saved State", dismissible: false); return false }
		}
		saving = task
		let success = await task.value
		if success && !cleanShutdown { cleanMarkerMayBeSet = false }
		return success
	}
	func group(for torrent: TransferSnapshot) -> TorrentGroup? { TransferGrouping.group(for: torrent, groups: preferences.groups) }
	func selectFromList(_ ids: Set<String>) {
		// AppKit can report selection during a SwiftUI update. Publish on the next
		// main-queue turn, retaining only the latest request and live record IDs.
		selectionRevision &+= 1
		let revision = selectionRevision
		DispatchQueue.main.async { [weak self] in
			guard let self, self.selectionRevision == revision else { return }
			self.selection = ids.intersection(Set(self.records.map(\.id)))
		}
	}
	func priority(for torrent: TransferSnapshot) -> TransferPriority { TransferGrouping.priority(record(torrent.id)?.priority, torrent: torrent, groups: preferences.groups) }
	func record(_ id: String) -> TransferRecord? { records.first { $0.id == id } }
	func title(_ torrent: TransferSnapshot) -> String { record(torrent.id)?.name ?? torrent.name }
	func state(_ torrent: TransferSnapshot) -> String {
		if !torrent.error.isEmpty { return "Error — \(torrent.error)" }
		if torrent.state == "Paused", record(torrent.id)?.wanted == true { return "Queued" }
		return torrent.state
	}
	func refresh() async {
		guard !refreshing && !shuttingDown else { return }; refreshing = true; defer { refreshing = false }
		do {
			let snapshot = try await engine.snapshot()
			clearIssue("engine-refresh")
			for transfer in snapshot.transfers where !transfer.error.isEmpty && observedErrors[transfer.id] != transfer.error { logger.error("An engine operation failed; details are visible on the transfer."); observedErrors[transfer.id] = transfer.error }
			transfers = snapshot.transfers.filter { record($0.id) != nil }; networkError = snapshot.networkError; boundPort = snapshot.port; udpBound = snapshot.udp
			transfers += records.compactMap { record in restoreFailures[record.id].map { TransferSnapshot.unavailable(record, error: $0) } }
			// Auto-pause any transfer reporting an active error (such as disk full or I/O failure) so it stops retrying.
			var autoPaused = false
			for torrent in transfers where !torrent.error.isEmpty && restoreFailures[torrent.id] == nil {
				if let index = records.firstIndex(where: { $0.id == torrent.id }), records[index].wanted {
					records[index].wanted = false; records[index].force = false
					decisions[torrent.id] = nil
					autoPaused = true
					_ = try? await engine.perform("pause", ["id": torrent.id])
				}
			}
			for torrent in transfers where !moving.contains(torrent.id) {
				if let index = records.firstIndex(where: { $0.id == torrent.id }) { records[index].destination = torrent.path }
			}
			for event in snapshot.events {
				if event.kind == "duplicate", let existing = event.existingID {
					records.removeAll { $0.id == event.id }; selection = [existing]; decisions[existing] = nil; decisions[event.id] = nil; clearIssues(forTransfer: event.id); await persist(); continue
				}
				guard let index = records.firstIndex(where: { $0.id == event.id }) else { continue }
				if event.kind == "moved" { records[index].destination = event.path ?? records[index].destination; records[index].moved = true; records[index].moveFailed = false; moving.remove(event.id); clearIssue("move:\(event.id)"); await persist() }
				if event.kind == "moveFailed" { records[index].moveFailed = true; moving.remove(event.id); await persist() }
			}
			if autoPaused { _ = await persist() }
			for torrent in transfers { await processCompletion(torrent) }
			var observations = transfers.filter { restoreFailures[$0.id] == nil }.map { torrent in
				let r = record(torrent.id)
				return TransferObservation(id: torrent.id, order: records.firstIndex { $0.id == torrent.id } ?? 0, priority: priority(for: torrent), wanted: r?.wanted ?? false, force: r?.force ?? false, complete: torrent.complete, blocked: !torrent.error.isEmpty || moving.contains(torrent.id) || repairing.contains(torrent.id) || torrent.state == "Repairing" || torrent.state == "Moving" || torrent.state == "Renaming", downloadRate: torrent.down, uploadRate: torrent.up, downloadDemand: !torrent.complete && !torrent.peers.isEmpty, uploadDemand: torrent.demand)
			}
			// Idle clocks count only admitted, running seeds, never queue time.
			let idleObservations = observations.map { observation in var o = observation; o.blocked = o.blocked || decisions[o.id]?.running != true; return o }
			let stopped = scheduler.stoppedSeeds(idleObservations, idleMinutes: preferences.idleMinutes)
			for id in stopped { if let index = records.firstIndex(where: { $0.id == id }) { records[index].wanted = false; records[index].force = false } }
			for i in observations.indices where stopped.contains(observations[i].id) { observations[i].wanted = false }
			let activeStorageOps = Set(transfers.filter { renaming.contains($0.id) || moving.contains($0.id) || $0.state == "Renaming" || $0.state == "Moving" }.map(\.id))
			let next = scheduler.schedule(observations, downloads: preferences.activeDownloads, seeds: preferences.activeSeeds)
			var updatedDecisions = next
			for (id, decision) in next where decisions[id] != decision {
				if activeStorageOps.contains(id) {
					updatedDecisions[id] = decisions[id]
					continue
				}
				do {
					_ = try await engine.perform("run", ["id": id, "running": decision.running, "downloadLimit": decision.downloadLimit, "uploadLimit": decision.uploadLimit])
					clearIssue("run:\(id)")
				} catch {
					if decision.running, let index = records.firstIndex(where: { $0.id == id }) {
						records[index].wanted = false; records[index].force = false
					}
					updatedDecisions[id] = .init(running: false, downloadLimit: 0, uploadLimit: 0)
					report(error, key: "run:\(id)", title: transferLabel(id), transferID: id)
				}
			}
			decisions = updatedDecisions
			if Date().timeIntervalSince(lastSave) > 15 {
				_ = await persist(); lastSave = Date()
				for torrent in transfers where restoreFailures[torrent.id] == nil && torrent.error.isEmpty {
					do { _ = try await engine.perform("save", ["id": torrent.id]); clearIssue("engine-save:\(torrent.id)") }
					catch { report(error, key: "engine-save:\(torrent.id)", title: title(torrent), transferID: torrent.id, dismissible: false) }
				}
			}
			await scanWatchFolder()
			rebuildIssues()
		} catch { report(error, key: "engine-refresh", title: "Engine", dismissible: false) }
	}
	private func processCompletion(_ torrent: TransferSnapshot) async {
		guard let record = record(torrent.id), !renaming.contains(torrent.id), torrent.complete && torrent.metadata && torrent.error.isEmpty else { return }
		if !notified.contains(torrent.id) && !record.completionHandled { notified.insert(torrent.id); notify(torrent) }
		let requiresMove = !record.creation && !preferences.finalFolder.isEmpty && URL(fileURLWithPath: torrent.path).standardizedFileURL.path != URL(fileURLWithPath: preferences.finalFolder).standardizedFileURL.path
		if requiresMove && !record.moved && !record.moveFailed && !moving.contains(torrent.id) {
			moving.insert(torrent.id)
			do { _ = try await engine.perform("move", ["id": torrent.id, "destination": preferences.finalFolder]); clearIssue("move:\(torrent.id)") }
			catch { moving.remove(torrent.id); if let i = records.firstIndex(where: { $0.id == torrent.id }) { records[i].moveFailed = true }; report(error, key: "move:\(torrent.id)", title: title(torrent), transferID: torrent.id) }
		}
		guard let index = records.firstIndex(where: { $0.id == torrent.id }) else { return }
		if !requiresMove || records[index].moved {
			if preferences.autoRemove && !records[index].creation { await remove([torrent.id], trash: false); return }
			records[index].completionHandled = true
		}
		if TransferStoppingPolicy.reachedRatio(torrent, limit: preferences.ratioLimit) { records[index].wanted = false; records[index].force = false }
	}
	func applyNetwork() async {
		do {
			_ = try await engine.perform("settings", networkSettings())
			let allRanges = preferences.blocklists.flatMap(\.ranges)
			let payload = await Task.detached {
				Blocklist.merge(allRanges).map { ["first": $0.first, "last": $0.last] }
			}.value
			_ = try await engine.perform("blocklist", ["ranges": payload])
			clearIssue("network-apply")
		} catch { report(error, key: "network-apply", title: "Network", dismissible: false) }
	}
	func networkSettings(port: Int? = nil) -> [String: Any] {
		["utp": preferences.utp, "port": port ?? preferences.port, "peers": max(1, preferences.peers), "torrentPeers": max(1, preferences.torrentPeers), "mapping": allowsSystemIntegration && preferences.upnpEnabled, "dht": allowsSystemIntegration && preferences.dht, "pex": allowsSystemIntegration && preferences.pex, "lsd": allowsSystemIntegration && preferences.lsd]
	}
	func checkPort() async {
		portStatus = allowsSystemIntegration ? await PortChecker().check(boundPort) : "Unknown — isolated test configuration"
	}
	func settingsChanged(from old: Preferences) async {
		if old.downloadLimit != preferences.downloadLimit || old.uploadLimit != preferences.uploadLimit {
			do { try await applyBandwidthLimits(); clearIssue("bandwidth") } catch { report(error, key: "bandwidth", title: "Bandwidth", dismissible: false) }
		}
		await persist()
		if old.utp != preferences.utp || old.upnpEnabled != preferences.upnpEnabled || old.port != preferences.port || old.peers != preferences.peers || old.torrentPeers != preferences.torrentPeers || old.dht != preferences.dht || old.pex != preferences.pex || old.lsd != preferences.lsd || old.blocklists != preferences.blocklists { await applyNetwork() }
		if allowsSystemIntegration && preferences.notifications && !old.notifications {
			do { _ = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) } catch { report(error) }
		}
		decisions = [:]
	}
	private func applyBandwidthLimits() async throws {
		while true {
			let download = preferences.downloadLimit ?? 0, upload = preferences.uploadLimit ?? 0
			_ = try await engine.perform("bandwidth", ["downloadLimit": download, "uploadLimit": upload])
			if download == (preferences.downloadLimit ?? 0), upload == (preferences.uploadLimit ?? 0) { return }
		}
	}
	func chooseTorrent() {
		let panel = NSOpenPanel(); panel.allowedContentTypes = [UTType(filenameExtension: "torrent") ?? .data]; panel.allowsMultipleSelection = true
		panel.begin { result in if result == .OK { Task { @MainActor in for url in panel.urls { await self.open(url.absoluteString) } } } }
	}
	func open(_ value: String) async {
		let source = value.hasPrefix("magnet:") ? value : (URL(string: value)?.isFileURL == true ? URL(string: value)!.path : value)
		pendingAdds.append(source); await nextAdd()
	}
	private func nextAdd() async {
		guard ready && !preparingAdd && addRequest == nil && !showMagnet && !showCreator && !pendingAdds.isEmpty else { return }
		preparingAdd = true; defer { preparingAdd = false }
		while !pendingAdds.isEmpty {
			let source = pendingAdds.removeFirst()
			do {
				var preview: MetadataPreview?
				if !source.hasPrefix("magnet:") { preview = try JSONDecoder().decode(MetadataPreview.self, from: await engine.perform("inspect", ["source": source])) }
				addRequest = AddRequest(source: source, preview: preview, destination: preferences.incompleteFolder, start: preferences.startOnAdd, selected: Set(preview?.files.filter { !$0.pad }.map(\.index) ?? [])); return
			} catch { report(error) }
		}
	}
	func dismissAdd() { addRequest = nil; Task { await nextAdd() } }
	func presentPendingAdd() async { await nextAdd() }
	func add(_ request: AddRequest, creation: Bool = false, id: String = UUID().uuidString) async -> Bool {
		guard loadedState && !shuttingDown else { return false }
		activeOperations += 1; defer { activeOperations -= 1 }
		do {
			var payload: [String: Any] = ["id": id, "source": request.source, "destination": request.destination, "tracker": request.tracker]
			if let preview = request.preview { payload["selected"] = preview.files.map { request.selected.contains($0.index) ? 1 : 0 } }
			let result = try JSONSerialization.jsonObject(with: await engine.perform("add", payload)) as? [String: Any]
			let addedID = result?["id"] as? String ?? id
			selection = [addedID]
			if result?["duplicate"] as? Bool == true { return false }
			let storedSource = request.source.hasPrefix("magnet:") ? request.source : root.appendingPathComponent("Engine/\(id).torrent").path
			records.append(TransferRecord(id: id, source: storedSource, destination: request.destination, wanted: request.start, creation: creation))
			guard await persist() else {
				// Roll back only this import; retain the previous valid saved generation.
				do { _ = try await engine.perform("remove", ["id": id]); records.removeAll { $0.id == id }; selection.remove(id) }
				catch { report(error) }
				return false
			}; decisions[id] = nil; return true
		} catch { report(error); return false }
	}
	func setRunning(_ ids: Set<String>, running: Bool, force: Bool = false) async {
		guard !shuttingDown else { return }
		for i in records.indices where ids.contains(records[i].id) { records[i].wanted = running; records[i].force = force; decisions[records[i].id] = nil }
		if !running { for id in ids { await command("pause", id: id) } }
		else { for id in ids { await command("retry", id: id) } }
		await persist()
	}
	func setPriority(_ value: TransferPriority?, ids: Set<String>) async {
		guard !shuttingDown else { return }
		for i in records.indices where ids.contains(records[i].id) { records[i].priority = value }
		decisions = [:]; await persist()
	}
	func command(_ command: String, id: String, extra: [String: Any] = [:]) async {
		guard !shuttingDown else { return }
		activeOperations += 1; defer { activeOperations -= 1 }
		if command == "retry", restoreFailures[id] != nil, let record = record(id) { await restore(record); return }
		do { var p = extra; p["id"] = id; _ = try await engine.perform(command, p); decisions[id] = nil; clearIssue("run:\(id)"); clearIssue("cmd:\(id)") } catch { report(error, key: "cmd:\(id)", title: transferLabel(id), transferID: id) }
	}
	func remove(_ ids: Set<String>, trash: Bool) async {
		guard !shuttingDown else { return }
		pendingRemoval.subtract(ids)
		activeOperations += 1; defer { activeOperations -= 1 }
		for id in ids {
			guard !removing.contains(id), let original = record(id) else { continue }
			removing.insert(id); defer { removing.remove(id) }
			do {
				if restoreFailures[id] == nil || trash {
					if trash {
						_ = try await engine.perform("remove", ["id": id, "trash": true, "retainState": true])
					} else {
						do { _ = try await engine.perform("remove", ["id": id, "trash": false, "retainState": true]) }
						catch { report(error, key: "remove:\(id)", title: transferLabel(id), dismissible: true) }
					}
				}
				let index = records.firstIndex { $0.id == id } ?? records.count
				restoreFailures[id] = nil; records.removeAll { $0.id == id }; transfers.removeAll { $0.id == id }; selection.remove(id); decisions[id] = nil; clearIssues(forTransfer: id)
				if await persist() {
					_ = try? await engine.perform("forget", ["id": id])
				} else {
					var retained = original; retained.wanted = false; retained.force = false
					records.insert(retained, at: min(index, records.count))
					restoreFailures[id] = "Removal could not be saved. Metadata was retained. Start to restore this transfer, or retry removal after checking disk access."
				}
			}
			catch { report(error, key: "remove:\(id)", title: transferLabel(id), transferID: id) }
		}
	}
	func confirmRemoval(_ ids: Set<String>) {
		let valid = Set(ids.filter { record($0) != nil })
		guard !valid.isEmpty else { return }
		pendingRemoval = valid
	}
	func cancelRemoval() {
		pendingRemoval = []
	}
	func commitRemoval() {
		let ids = pendingRemoval
		pendingRemoval = []
		guard !ids.isEmpty else { return }
		Task { await remove(ids, trash: true) }
	}
	nonisolated static func revealTarget(for torrent: TransferSnapshot, exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> URL {
		let destination = URL(fileURLWithPath: torrent.path)
		if let folder = torrent.localRootFolder {
			let candidate = destination.appendingPathComponent(folder)
			if exists(candidate.path) { return candidate }
		}
		let payload = torrent.files.filter { !$0.pad }
		if payload.count == 1, let file = payload.first {
			let candidate = destination.appendingPathComponent(file.path)
			if exists(candidate.path) { return candidate }
		}
		return destination
	}
	func reveal(_ torrent: TransferSnapshot) {
		let target = Self.revealTarget(for: torrent)
		if target.standardizedFileURL.path == URL(fileURLWithPath: torrent.path).standardizedFileURL.path {
			NSWorkspace.shared.open(target)
		} else {
			NSWorkspace.shared.activateFileViewerSelecting([target])
		}
	}
	func copyMagnet(_ id: String) async {
		do { let value = try JSONSerialization.jsonObject(with: await engine.perform("magnet", ["id": id])) as? [String: String]; NSPasteboard.general.clearContents(); NSPasteboard.general.setString(value?["magnet"] ?? "", forType: .string) } catch { report(error) }
	}
	func export(_ torrent: TransferSnapshot) {
		let panel = NSSavePanel(); panel.nameFieldStringValue = title(torrent) + ".torrent"
		panel.begin { response in guard response == .OK, let url = panel.url else { return }; Task { @MainActor in
			do { let data = try await self.engine.perform("export", ["id": torrent.id]); try await Task.detached { try data.write(to: url, options: .atomic) }.value } catch { self.report(error) }
		} }
	}
	func renameTorrent(_ torrent: TransferSnapshot) {
		guard !shuttingDown, !renaming.contains(torrent.id) else { return }
		renamingPath = nil
		renamingTransferID = torrent.id
	}
	func cancelRenameTransfer() {
		renamingTransferID = nil
	}
	func commitRenameTransfer(_ id: String, to value: String) {
		renamingTransferID = nil
		guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
		if let torrent = transfers.first(where: { $0.id == id }), title(torrent) == value { return }
		Task { await renameTransfer(id, to: value) }
	}
	func renameTransfer(_ id: String, to title: String) async {
		guard !shuttingDown, !title.isEmpty, renaming.insert(id).inserted else { return }
		activeOperations += 1
		defer { activeOperations -= 1; renaming.remove(id) }
		var name = title
		do {
			if let torrent = transfers.first(where: { $0.id == id }), let folder = torrent.localRootFolder {
				name = try localName(title)
				if folder != name { try await renameLocalPath(folder, to: name, torrent: torrent) }
			}
			guard let index = records.firstIndex(where: { $0.id == id }) else { return }
			records[index].name = name
			clearIssue("rename:\(id)")
			await persist()
		} catch { report(error, key: "rename:\(id)", title: transferLabel(id), transferID: id) }
	}
	func renamePath(_ path: String, torrent: TransferSnapshot) {
		guard !shuttingDown, !renaming.contains(torrent.id) else { return }
		renamingTransferID = nil
		renamingPath = RenamePathTarget(torrentID: torrent.id, path: path)
	}
	func cancelRenamePath() {
		renamingPath = nil
	}
	func commitRenamePath(_ target: RenamePathTarget, to value: String) {
		renamingPath = nil
		let originalName = (target.path as NSString).lastPathComponent
		guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, value != originalName else { return }
		Task {
			guard !shuttingDown, renaming.insert(target.torrentID).inserted else { return }
			activeOperations += 1
			defer { activeOperations -= 1; renaming.remove(target.torrentID) }
			do {
				guard let torrent = transfers.first(where: { $0.id == target.torrentID }) else { return }
				try await renameLocalPath(target.path, to: localName(value), torrent: torrent)
				clearIssue("rename:\(target.torrentID)")
			} catch { report(error, key: "rename:\(target.torrentID)", title: transferLabel(target.torrentID), transferID: target.torrentID) }
		}
	}
	private func localName(_ value: String) throws -> String {
		let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !name.isEmpty, name != ".", name != "..", name.utf8.count <= 255,
			!name.utf8.contains(where: { $0 == 0 || $0 == 47 || $0 == 58 }) else {
			throw CocoaError(.fileWriteInvalidFileName, userInfo: [NSLocalizedDescriptionKey: "Choose a single safe file or folder name."])
		}
		return name
	}
	private func renameLocalPath(_ path: String, to name: String, torrent: TransferSnapshot) async throws {
		let parent = (path as NSString).deletingLastPathComponent
		let replacement = parent.isEmpty ? name : parent + "/" + name
		let prefix = (path + "/").utf8
		let current = transfers.first { $0.id == torrent.id } ?? torrent
		var paths: [Int: String] = [:]
		for file in current.files where !file.pad {
			if file.path == path { paths[file.index] = replacement }
			else if file.path.utf8.starts(with: prefix) {
				paths[file.index] = replacement + "/" + String(decoding: file.path.utf8.dropFirst(prefix.count), as: UTF8.self)
			}
		}
		guard !paths.isEmpty else { throw CocoaError(.fileNoSuchFile) }
		let changes = paths.map { ["index": $0.key, "path": $0.value] as [String: Any] }
		_ = try await engine.perform("rename", ["id": torrent.id, "changes": changes])
		decisions[torrent.id] = nil
		if let index = transfers.firstIndex(where: { $0.id == torrent.id }) {
			var updated = transfers[index]
			for file in updated.files.indices {
				if let path = paths[updated.files[file].index] { updated.files[file].path = path }
			}
			transfers[index] = updated
		}
	}
	func repairFile(_ index: Int, torrent: TransferSnapshot) {
		chooseRepair(torrent, index: index)
	}
	func repairFolder(_ torrent: TransferSnapshot) { chooseRepair(torrent, index: nil) }
	private func chooseRepair(_ torrent: TransferSnapshot, index: Int?) {
		let panel = NSOpenPanel(); panel.title = index == nil ? "Repair from Folder" : "Repair from local file"
		panel.canChooseFiles = index != nil; panel.canChooseDirectories = index == nil; panel.allowsMultipleSelection = false
		panel.begin { response in
			guard response == .OK, let url = panel.url else { return }
			Task { @MainActor in
				if let index { await self.performRepair("repairFile", torrent: torrent, extra: ["index": index, "source": url.path]) }
				else { await self.performRepair("repairFolder", torrent: torrent, extra: ["folder": url.path]) }
			}
		}
	}
	private func performRepair(_ command: String, torrent: TransferSnapshot, extra: [String: Any]) async {
		guard !shuttingDown, repairing.insert(torrent.id).inserted else { return }
		activeOperations += 1
		defer { activeOperations -= 1; repairing.remove(torrent.id) }
		do {
			var payload = extra; payload["id"] = torrent.id
			let result = try JSONDecoder().decode(RepairSummary.self, from: await engine.perform(command, payload))
			decisions[torrent.id] = nil
			let alert = NSAlert(); alert.messageText = "Repair complete"
			alert.informativeText = "Repaired files: \(result.repairedFiles)\nVerified pieces: \(result.verifiedPieces)\nPieces still pending: \(result.pendingPieces)"
			alert.runModal()
		} catch { report(error) }
	}
	private struct RepairSummary: Decodable { let repairedFiles: Int; let verifiedPieces: Int; let pendingPieces: Int }
	func retryMove(_ torrent: TransferSnapshot) async {
		guard !preferences.finalFolder.isEmpty else { reportMessage("Choose a completed-download destination in Transfers settings.", key: "move:\(torrent.id)", title: title(torrent), transferID: torrent.id); return }
		moving.insert(torrent.id)
		do { _ = try await engine.perform("move", ["id": torrent.id, "destination": preferences.finalFolder]); clearIssue("move:\(torrent.id)") } catch { moving.remove(torrent.id); report(error, key: "move:\(torrent.id)", title: title(torrent), transferID: torrent.id) }
	}
	func chooseMoveDestination(_ ids: Set<String>) {
		guard !shuttingDown else { return }
		let valid = Set(ids.filter { record($0) != nil && restoreFailures[$0] == nil && !moving.contains($0) })
		guard !valid.isEmpty else { return }
		let panel = NSOpenPanel()
		panel.title = valid.count == 1 ? "Move Torrent Data" : "Move \(valid.count) Transfers"
		panel.prompt = "Move"
		panel.canChooseFiles = false
		panel.canChooseDirectories = true
		panel.canCreateDirectories = true
		panel.allowsMultipleSelection = false
		let paths = Set(valid.compactMap { id in transfers.first(where: { $0.id == id })?.path ?? record(id)?.destination }.filter { !$0.isEmpty })
		if paths.count == 1, let current = paths.first {
			panel.directoryURL = URL(fileURLWithPath: current)
		}
		panel.begin { response in
			guard response == .OK, let url = panel.url else { return }
			Task { @MainActor in await self.move(valid, to: url) }
		}
	}
	func move(_ ids: Set<String>, to destination: URL) async {
		guard !shuttingDown else { return }
		let target = destination.standardizedFileURL.path
		activeOperations += 1; defer { activeOperations -= 1 }
		for id in ids.sorted() {
			guard record(id) != nil, restoreFailures[id] == nil, !moving.contains(id) else { continue }
			moving.insert(id); defer { moving.remove(id) }
			do {
				_ = try await engine.perform("move", ["id": id, "destination": target])
				decisions[id] = nil
				if let index = records.firstIndex(where: { $0.id == id }) {
					records[index].destination = target
					records[index].moved = true
					records[index].moveFailed = false
				}
				if let index = transfers.firstIndex(where: { $0.id == id }) {
					transfers[index].path = target
				}
				clearIssue("move:\(id)")
				await persist()
			} catch { report(error, key: "move:\(id)", title: transferLabel(id), transferID: id) }
		}
	}
	func create(source: String, trackers: [String], isPrivate: Bool, start: Bool) async -> Bool {
		guard !shuttingDown && !creating else { return false }
		activeOperations += 1; defer { activeOperations -= 1 }
		creating = true; creationProgress = 0
		let progressTask = Task { while !Task.isCancelled { creationProgress = engine.creationProgress; try? await Task.sleep(for: .milliseconds(200)) } }
		defer { progressTask.cancel(); creating = false }
		do {
			let id = UUID().uuidString
			let result = try JSONSerialization.jsonObject(with: await engine.perform("create", ["id": id, "source": source, "trackers": trackers, "private": isPrivate])) as? [String: String]
			guard let file = result?["source"], let destination = result?["destination"] else { return false }
			return await add(AddRequest(source: file, destination: destination, start: start), creation: true, id: id)
		} catch { report(error); return false }
	}
	private func scanWatchFolder() async {
		do {
			failedWatch = failedWatch.filter { now().timeIntervalSince($0.value) < 30 }
			let files = try await watcher.scan(preferences.watchFolder, imported: watchedImports.union(failedWatch.keys), now: now())
			for file in files {
				// Import exactly the observed bytes, even if another process replaces the original.
				let staged = root.appendingPathComponent("watched-\(UUID().uuidString).torrent")
				try file.contents.write(to: staged, options: .atomic)
				defer { try? FileManager.default.removeItem(at: staged) }
				let imported = await add(AddRequest(source: staged.path, destination: preferences.incompleteFolder, start: preferences.startOnAdd))
				if imported {
					watchedImports.insert(file.signature)
					if await persist(), preferences.deleteOriginal { do { try await watcher.removeImported(file) } catch { report(error) } }
				} else { failedWatch[file.signature] = now() }
			}
		} catch { if networkError != error.localizedDescription { networkError = "Watched folder unavailable: \(error.localizedDescription)" } }
	}
	private func notify(_ torrent: TransferSnapshot) {
		guard allowsSystemIntegration && preferences.notifications else { return }
		let content = UNMutableNotificationContent(); content.title = "Download completed"; content.body = title(torrent)
		Task { do { try await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: torrent.id, content: content, trigger: nil)) } catch { report(error) } }
	}
	func shutdown() async -> Bool {
		if shuttingDown, shutdownTask == nil, cleanMarkerMayBeSet {
			guard await persist() else { return false }
			shuttingDown = false
		}
		guard !shuttingDown else { return false }
		shuttingDown = true; shutdownResult = nil; shutdownExpired = false
		let deadline = ProcessInfo.processInfo.systemUptime + shutdownTimeout
		shutdownTask = Task {
			let result = await self.finishShutdown()
			if self.shutdownExpired {
				if self.cleanMarkerMayBeSet, !(await self.persist()) { self.shutdownTask = nil; return }
				self.shuttingDown = false; self.decisions = [:]; self.startPolling()
			}
			self.shutdownResult = result
			self.shutdownTask = nil
		}
		while shutdownResult == nil {
			if Task.isCancelled || ProcessInfo.processInfo.systemUptime >= deadline {
				shutdownExpired = true
				reportMessage("An operation is still finishing. Butter will remain open. Wait for it to complete before quitting.", key: "shutdown", title: "Quit")
				return false
			}
			try? await Task.sleep(for: .milliseconds(20))
		}
		var result = shutdownResult!
		if Task.isCancelled { result = false; _ = await persist() }
		if !result, cleanMarkerMayBeSet, !(await persist()) { return false }
		if !result { shuttingDown = false; decisions = [:]; startPolling() }
		return result
	}
	private func finishShutdown() async -> Bool {
		if creating {
			let engine = engine
			await Task.detached { engine.cancelCreation() }.value
		}
		let finishing = polling; finishing?.cancel(); polling = nil
		await finishing?.value
		while starting || refreshing || activeOperations > 0 {
			try? await Task.sleep(for: .milliseconds(20))
		}
		guard await persist() else { return false }
		do {
			let response = try JSONSerialization.jsonObject(with: await engine.perform("shutdown")) as? [String: Any]
			guard !shutdownExpired else { return false }
			let eligible = response?["cleanShutdownEligible"] as? Bool == true && restoreFailures.isEmpty
			guard await persist(cleanShutdown: eligible) else { return false }
			if shutdownExpired { _ = await persist(); return false }
			return true
		} catch { report(error); return false }
	}
}
