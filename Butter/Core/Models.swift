import Foundation

enum TransferPriority: Int, Codable, CaseIterable, Identifiable {
	case low, normal, high
	var id: Int { rawValue }
	var label: String { ["Low", "Normal", "High"][rawValue] }
}
struct FavouriteTracker: Codable, Identifiable, Equatable {
	var id = UUID()
	var name = ""
	var url = ""
	static func valid(_ text: String) -> Bool {
		guard let url = URL(string: text), let scheme = url.scheme?.lowercased(), ["http", "https", "udp", "ws", "wss"].contains(scheme), let host = url.host, !host.isEmpty else { return false }
		if let port = url.port, !(1...65535).contains(port) { return false }
		return !text.contains(where: \.isWhitespace)
	}
}
struct TorrentGroup: Codable, Identifiable, Equatable {
	var id = UUID()
	var name = "New Group"
	var colour = "blue"
	var priority: TransferPriority = .normal
	var trackerHosts = ""
	var minimumMiB: Double = 0
	var maximumMiB: Double = 0
	var keywords = ""
	func matches(_ transfer: TransferSnapshot) -> Bool {
		guard transfer.metadata else { return false }
		let hosts = Self.words(trackerHosts)
		if !hosts.isEmpty && !transfer.trackers.contains(where: { tracker in
			guard let host = URL(string: tracker.url)?.host?.lowercased() else { return false }
			return hosts.contains { host == $0 || host.hasSuffix("." + $0) }
		}) { return false }
		let size = Double(transfer.total) / 1_048_576
		if size < minimumMiB || (maximumMiB > 0 && size > maximumMiB) { return false }
		let terms = Self.words(keywords)
		let names = ([transfer.name] + transfer.files.map(\.original)).joined(separator: "\n").lowercased()
		return terms.isEmpty || terms.contains { names.contains($0) }
	}
	static func words(_ text: String) -> [String] { text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty } }
}
struct Preferences: Codable, Equatable {
	var appearance = "System"
	var notifications = false
	var quitMode = "Active Transfers"
	var statusItems: Set<String> = ["Torrents", "Peers", "Download speed", "Upload speed"]
	var watchFolder = ""
	var deleteOriginal = false
	var incompleteFolder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!.path
	var finalFolder = ""
	var ratioLimit: Double = 0
	var autoRemove = false
	var startOnAdd = true
	var activeDownloads = 3
	var activeSeeds = 5
	// Missing in older saved state. Both nil and zero mean unlimited.
	var downloadLimit: Int?
	var uploadLimit: Int?
	var idleMinutes = 0
	var utp = true
	// Missing in older saved state. Nil means automatic UPnP/NAT-PMP port mapping is enabled.
	var upnp: Bool?
	var port = 6881
	var peers = 200
	var torrentPeers = 80
	var pex = true
	var dht = true
	var lsd = true
	var groups: [TorrentGroup] = []
	var trackers: [FavouriteTracker] = []
	var blocklists: [BlocklistSource] = []
	var upnpEnabled: Bool {
		get { upnp ?? true }
		set { upnp = newValue }
	}
}
struct TransferRecord: Codable, Identifiable {
	var id: String = UUID().uuidString
	var source: String
	var destination: String
	var added = Date()
	var name: String? = nil
	var wanted = true
	var force = false
	var priority: TransferPriority? = nil
	var creation = false
	var moved = false
	var moveFailed = false
	var completionHandled = false
}
struct TransferFile: Codable, Identifiable {
	var index: Int
	var path: String
	var original: String
	var size: Int64
	var done: Int64
	var selected: Bool
	var pad: Bool
	var priority: TransferPriority = .normal
	var id: Int { index }
}
struct TrackerSnapshot: Codable, Hashable { var url: String; var message: String }
struct PeerSnapshot: Codable, Hashable { var address: String; var client: String; var down: Int; var up: Int; var utp: Bool }
struct TransferSnapshot: Codable, Identifiable {
	var id: String
	var name: String
	var path: String
	var state: String
	var error: String
	var metadata: Bool
	var `private`: Bool
	var complete: Bool
	var progress: Double
	var wanted: Int64
	var done: Int64
	var total: Int64
	var down: Int
	var up: Int
	var downloaded: Int64
	var uploaded: Int64
	var demand: Bool
	var hashes: [String]
	var pieces: [UInt8]
	var files: [TransferFile]
	var trackers: [TrackerSnapshot]
	var peers: [PeerSnapshot]
	var localRootFolder: String? {
		let payload = files.filter { !$0.pad }
		guard let first = payload.first, first.original.utf8.contains(47),
			let slash = first.path.utf8.firstIndex(of: 47) else { return nil }
		let prefix = first.path.utf8[...slash]
		guard payload.allSatisfy({ $0.path.utf8.starts(with: prefix) }) else { return nil }
		return String(decoding: prefix.dropLast(), as: UTF8.self)
	}
	var formatLabel: String? {
		guard metadata else { return nil }
		switch (hashes.contains { $0.count == 40 }, hashes.contains { $0.count == 64 }) {
		case (true, true): return "Hybrid"
		case (true, false): return "v1"
		case (false, true): return "v2"
		case (false, false): return nil
		}
	}
	var ratio: Double { Double(uploaded) / Double(max(1, downloaded > 0 ? downloaded : wanted)) }
	var eta: String { down > 0 && !complete ? Duration.seconds(Double(max(0, wanted - done)) / Double(down)).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2)) : "—" }
	var verifiedProgress: Double { wanted > 0 ? Double(done) / Double(wanted) : 0 }
	static func unavailable(_ record: TransferRecord, error: String) -> Self {
		Self(id: record.id, name: record.name ?? (record.source.hasPrefix("magnet:") ? "Unavailable transfer" : URL(fileURLWithPath: record.source).lastPathComponent), path: record.destination, state: "Unavailable", error: error, metadata: false, private: false, complete: false, progress: 0, wanted: 0, done: 0, total: 0, down: 0, up: 0, downloaded: 0, uploaded: 0, demand: false, hashes: [], pieces: [], files: [], trackers: [], peers: [])
	}
}
struct StatusIssue: Identifiable, Equatable, Sendable {
	var id: String
	var title: String
	var detail: String
	var transferID: String?
	var dismissible: Bool
}
struct EngineEvent: Codable { var kind: String; var id: String; var path: String?; var existingID: String? }
struct EngineSnapshot: Codable {
	var transfers: [TransferSnapshot]
	var events: [EngineEvent]
	var port: Int
	var udp: Bool
	var networkError: String
	var creationProgress: Double
}
struct SavedState: Codable {
	var preferences = Preferences()
	var transfers: [TransferRecord] = []
	var watchedImports: Set<String> = []
	var cleanShutdown = false
	private enum CodingKeys: String, CodingKey { case preferences, transfers, watchedImports, cleanShutdown }
	init(preferences: Preferences = Preferences(), transfers: [TransferRecord] = [], watchedImports: Set<String> = [], cleanShutdown: Bool = false) {
		self.preferences = preferences; self.transfers = transfers; self.watchedImports = watchedImports; self.cleanShutdown = cleanShutdown
	}
	init(from decoder: any Decoder) throws {
		let values = try decoder.container(keyedBy: CodingKeys.self)
		preferences = try values.decode(Preferences.self, forKey: .preferences)
		transfers = try values.decode([TransferRecord].self, forKey: .transfers)
		watchedImports = try values.decodeIfPresent(Set<String>.self, forKey: .watchedImports) ?? []
		cleanShutdown = try values.decodeIfPresent(Bool.self, forKey: .cleanShutdown) ?? false
	}
}
struct MetadataPreview: Codable {
	struct File: Codable, Identifiable {
		var index: Int; var path: String; var size: Int64; var pad: Bool
		var id: Int { index }
	}
	var name: String; var `private`: Bool; var files: [File]; var hashes: [String]
}
func bytes(_ value: Int64) -> String { ByteCountFormatter.string(fromByteCount: value, countStyle: .file) }
func speed(_ value: Int) -> String { "\(bytes(Int64(value)))/s" }

enum TransferGrouping {
	static func group(for torrent: TransferSnapshot, groups: [TorrentGroup]) -> TorrentGroup? { groups.first { $0.matches(torrent) } }
	static func priority(_ explicit: TransferPriority?, torrent: TransferSnapshot, groups: [TorrentGroup]) -> TransferPriority { explicit ?? group(for: torrent, groups: groups)?.priority ?? .normal }
}

enum QuitPolicy {
	static func shouldConfirm(mode: String, transfers: [TransferSnapshot], wanted: Set<String>) -> Bool {
		let active = transfers.filter { wanted.contains($0.id) && $0.state != "Paused" }
		return mode == "Always" || (mode == "Active Transfers" && !active.isEmpty) || (mode == "Active Downloads" && active.contains { !$0.complete })
	}
}
