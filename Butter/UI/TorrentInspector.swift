import SwiftUI
import AppKit

struct TorrentInspector: View {
	@EnvironmentObject private var store: TransferStore
	var torrent: TransferSnapshot
	@State private var tab = "Info"
	@State private var search = ""
	@State private var favourite = ""
	var body: some View {
		VStack(spacing: 14) {
			HStack(alignment: .top) {
				ZStack { Circle().stroke(.quaternary, lineWidth: 5); Circle().trim(from: 0, to: torrent.verifiedProgress).stroke(torrent.complete ? .green : .accentColor, style: StrokeStyle(lineWidth: 5, lineCap: .round)).rotationEffect(.degrees(-90)); Image(systemName: torrent.complete ? "checkmark" : "arrow.down").font(.title2) }.frame(width: 48, height: 48).accessibilityElement(children: .ignore).accessibilityLabel("\(Int(torrent.verifiedProgress * 100)) per cent verified")
				VStack(alignment: .leading, spacing: 4) { Text(store.title(torrent)).font(.headline).textSelection(.enabled); Text("\(bytes(torrent.done)) / \(bytes(torrent.wanted)) selected").font(.caption).foregroundStyle(.secondary); Text(store.state(torrent)).font(.caption).foregroundStyle(torrent.error.isEmpty ? Color.secondary : .red) }
				Spacer(minLength: 0)
			}.padding(.horizontal)
			HStack {
				Button { Task { await store.setRunning([torrent.id], running: !(store.record(torrent.id)?.wanted ?? false)) } } label: { Label(store.record(torrent.id)?.wanted == true ? "Pause" : "Start", systemImage: store.record(torrent.id)?.wanted == true ? "pause.fill" : "play.fill") }.help(store.record(torrent.id)?.wanted == true ? "Pause this transfer." : "Start this transfer using the queue limits.")
				Button("Force Start") { Task { await store.setRunning([torrent.id], running: true, force: true) } }.help("Start this transfer beyond the active-transfer limits.")
				Button { store.reveal(torrent) } label: { Image(systemName: "folder") }.controlHelp("Reveal in Finder")
			}
			Picker("Inspector section", selection: $tab) { ForEach(["Info", "Trackers", "Peers", "Files"], id: \.self) { Text($0) } }.pickerStyle(.segmented).labelsHidden().padding(.horizontal)
			Divider()
			if tab == "Info" { info }
			if tab == "Trackers" { trackers }
			if tab == "Peers" { peers }
			if tab == "Files" { files }
		}.padding(.top, 16).inspectorColumnWidth(min: 310, ideal: 360, max: 520)
	}
	private var info: some View {
		Form {
			Section("Transfer") {
				LabeledContent("Total size", value: bytes(torrent.total))
				LabeledContent("Download", value: speed(torrent.down))
				LabeledContent("Upload", value: speed(torrent.up))
				LabeledContent("Remaining", value: torrent.eta)
				LabeledContent("Ratio", value: String(format: "%.2f", torrent.ratio))
				LabeledContent("Priority", value: store.priority(for: torrent).label + (store.record(torrent.id)?.priority == nil ? " (group)" : ""))
				if let added = store.record(torrent.id)?.added { LabeledContent("Added", value: added.formatted(date: .abbreviated, time: .shortened)) }
			}
			Section("Location") { Text(torrent.path).font(.caption).textSelection(.enabled); Button("Reveal in Finder") { store.reveal(torrent) }.help("Show this transfer’s files in Finder."); Button("Move Data…") { store.chooseMoveDestination([torrent.id]) }.help("Move this transfer’s data to another folder or drive."); if store.record(torrent.id)?.moveFailed == true { Button("Retry Completion Move") { Task { await store.retryMove(torrent) } }.help("Retry moving data to the completed-download destination.") } }
			Section("Identity") { ForEach(torrent.hashes, id: \.self) { Text($0).font(.system(.caption, design: .monospaced)).textSelection(.enabled) }; LabeledContent("Private", value: torrent.private ? "Yes" : "No"); Button("Copy Magnet Link") { Task { await store.copyMagnet(torrent.id) } }.disabled(!torrent.metadata).help("Copy this torrent’s magnet link to the clipboard."); Button("Export Torrent…") { store.export(torrent) }.disabled(!torrent.metadata).help("Save a torrent file with its original swarm identity.") }
		}.formStyle(.grouped)
	}
	private var trackers: some View {
		VStack {
			List(torrent.trackers, id: \.url) { tracker in VStack(alignment: .leading, spacing: 5) { Text(tracker.url).font(.caption).textSelection(.enabled); if !tracker.message.isEmpty { Text(tracker.message).font(.caption).foregroundStyle(.orange) } } }
			if torrent.private { Text("Private torrents keep their original trackers.").font(.caption).foregroundStyle(.secondary).padding() }
			else {
				HStack { Picker("Favourite", selection: $favourite) { Text("Choose tracker").tag(""); ForEach(store.preferences.trackers) { Text($0.name).tag($0.url) } }; Button("Append") { Task { await store.command("tracker", id: torrent.id, extra: ["tracker": favourite]); favourite = "" } }.disabled(favourite.isEmpty || !torrent.metadata).help("Append the chosen favourite without replacing existing trackers.") }.padding()
			}
		}
	}
	private var peers: some View {
		List(torrent.peers, id: \.self) { peer in VStack(alignment: .leading, spacing: 4) { HStack { Text(peer.address).monospaced(); Spacer(); Text(peer.utp ? "µTP" : "TCP").foregroundStyle(.secondary) }; Text(peer.client).foregroundStyle(.secondary); Text("↓ \(speed(peer.down))    ↑ \(speed(peer.up))").monospacedDigit() }.font(.caption)
			.accessibilityElement(children: .ignore)
			.accessibilityLabel("\(peer.client.isEmpty ? "Peer" : peer.client), \(peer.address)")
			.accessibilityValue("\(peer.utp ? "µTP" : "TCP"). Download \(speed(peer.down)), upload \(speed(peer.up)).")
		}.overlay { if torrent.peers.isEmpty { ContentUnavailableView("No connected peers", systemImage: "person.2") } }
	}
	private var files: some View {
		VStack {
			TextField("Search current or original names", text: $search).textFieldStyle(.roundedBorder).padding(.horizontal).accessibilityLabel("Search files").help("Filter files by their current or original names.")
			if torrent.metadata {
				ScrollView {
					FileTree(
						state: FileTreeState(torrent: torrent, search: search, renamingPath: store.renamingPath),
						store: store
					)
					.equatable()
					.padding(.horizontal)
				}
			} else { ContentUnavailableView("Resolving metadata", systemImage: "hourglass", description: Text("File selection becomes available when metadata arrives.")) }
		}.padding(.bottom)
	}
}
struct FileNode: Identifiable {
	var path: String
	var original: String
	var files: [TransferFile]
	var children: [FileNode]
	var id: String { path }
	var isFolder: Bool { !children.isEmpty }
	var title: String { (path as NSString).lastPathComponent }
	var selection: NSControl.StateValue {
		var selected = 0
		for file in files where file.selected { selected += 1 }
		return selected == files.count ? .on : selected == 0 ? .off : .mixed
	}
	var priority: TransferPriority? {
		guard let first = files.first?.priority else { return .normal }
		return files.allSatisfy({ $0.priority == first }) ? first : nil
	}
	func matches(_ search: String) -> Bool { search.isEmpty || files.contains { $0.path.localizedCaseInsensitiveContains(search) || $0.original.localizedCaseInsensitiveContains(search) } }
	private final class Builder {
		let name: String
		let path: String
		let original: String
		var files: [TransferFile] = []
		var children: [String: Builder] = [:]
		init(name: String, path: String, original: String) {
			self.name = name; self.path = path; self.original = original
		}
		func build() -> FileNode {
			let sorted = children.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.map { $0.build() }
			return FileNode(path: path, original: original, files: files, children: sorted)
		}
	}
	static func tree(_ files: [TransferFile]) -> [FileNode] {
		var roots: [String: Builder] = [:]
		for file in files {
			let parts = file.path.split(separator: "/")
			guard !parts.isEmpty else { continue }
			var originalParts: [Substring]?
			var current: Builder?
			var path = ""
			for depth in parts.indices {
				let name = String(parts[depth])
				path = depth == 0 ? name : path + "/" + name
				let next: Builder
				if let parent = current {
					if let existing = parent.children[name] {
						next = existing
					} else {
						let orig = originalParts ?? file.original.split(separator: "/")
						originalParts = orig
						let created = Builder(name: name, path: path, original: orig.prefix(depth + 1).joined(separator: "/"))
						parent.children[name] = created
						next = created
					}
				} else if let existing = roots[name] {
					next = existing
				} else {
					let orig = originalParts ?? file.original.split(separator: "/")
					originalParts = orig
					let created = Builder(name: name, path: path, original: orig.prefix(depth + 1).joined(separator: "/"))
					roots[name] = created
					next = created
				}
				next.files.append(file)
				current = next
			}
		}
		return roots.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.map { $0.build() }
	}
}
private struct FileTreeItem: Equatable {
	var index: Int
	var path: String
	var original: String
	var size: Int64
	var selected: Bool
	var priority: TransferPriority
	init(_ file: TransferFile) {
		index = file.index; path = file.path; original = file.original
		size = file.size; selected = file.selected; priority = file.priority
	}
	var transferFile: TransferFile {
		TransferFile(index: index, path: path, original: original, size: size, done: 0, selected: selected, pad: false, priority: priority)
	}
}
private struct FileTreeState: Equatable {
	var torrentID: String
	var items: [FileTreeItem]
	var search: String
	var renamingPath: RenamePathTarget?
	init(torrent: TransferSnapshot, search: String, renamingPath: RenamePathTarget?) {
		torrentID = torrent.id
		items = torrent.files.compactMap { $0.pad ? nil : FileTreeItem($0) }
		self.search = search
		self.renamingPath = renamingPath?.torrentID == torrent.id ? renamingPath : nil
	}
}
private struct FileTree: View, Equatable {
	var state: FileTreeState
	var store: TransferStore
	@State private var collapsed = Set<String>()
	static func == (lhs: Self, rhs: Self) -> Bool { lhs.state == rhs.state }
	var body: some View {
		let store = store
		let torrentID = state.torrentID
		let renaming = state.renamingPath
		let actions = FileRowActions(
			toggleExpanded: { id in
				if collapsed.contains(id) { collapsed.remove(id) } else { collapsed.insert(id) }
			},
			setSelected: { indices, value in
				guard let current = store.transfers.first(where: { $0.id == torrentID }) else { return }
				let selected = current.files.map { indices.contains($0.index) ? (value ? 1 : 0) : ($0.selected ? 1 : 0) }
				Task { await store.command("select", id: torrentID, extra: ["selected": selected]) }
			},
			setPriority: { indices, priority in
				guard let current = store.transfers.first(where: { $0.id == torrentID }) else { return }
				let priorities = current.files.map { indices.contains($0.index) ? priority.rawValue : $0.priority.rawValue }
				Task { await store.command("priorities", id: torrentID, extra: ["priorities": priorities]) }
			},
			recheck: { indices in
				Task { await store.command("recheck", id: torrentID, extra: ["files": indices]) }
			},
			rename: { path in
				guard let current = store.transfers.first(where: { $0.id == torrentID }) else { return }
				store.renamePath(path, torrent: current)
			},
			commitRename: { target, value in store.commitRenamePath(target, to: value) },
			cancelRename: { store.cancelRenamePath() },
			repair: { index in
				guard let current = store.transfers.first(where: { $0.id == torrentID }) else { return }
				store.repairFile(index, torrent: current)
			}
		)
		LazyVStack(alignment: .leading, spacing: 4) {
			ForEach(FileTreeEntry.visible(FileNode.tree(state.items.map(\.transferFile)), search: state.search, collapsed: collapsed)) { entry in
				let target = RenamePathTarget(torrentID: torrentID, path: entry.node.path)
				FileNodeRow(
					state: FileRowState(
						torrentID: torrentID,
						node: entry.node,
						expanded: !collapsed.contains(entry.id),
						isRenaming: renaming == target
					),
					actions: actions
				)
				.equatable()
				.padding(.leading, CGFloat(entry.depth) * 16)
				.padding(.top, 3).padding(.bottom, CGFloat(entry.bottom))
			}
		}
	}
}
struct FileTreeEntry: Identifiable {
	var node: FileNode
	var depth: Int
	var bottom = 3
	var id: String { node.id }
	static func visible(_ nodes: [FileNode], search: String, collapsed: Set<String>, depth: Int = 0) -> [Self] {
		var rows: [Self] = []
		for node in nodes where node.matches(search) {
			rows.append(Self(node: node, depth: depth))
			if node.isFolder, !collapsed.contains(node.id) {
				let children = visible(node.children, search: search, collapsed: collapsed, depth: depth + 1)
				if !children.isEmpty {
					// Preserve the original nested stacks' outer padding at subtree ends.
					rows[rows.count - 1].bottom = 0; rows.append(contentsOf: children)
					rows[rows.count - 1].bottom += 3
				}
			}
		}
		return rows
	}
}
private struct FileRowState: Equatable {
	var torrentID: String
	var path: String
	var original: String
	var title: String
	var isFolder: Bool
	var selection: NSControl.StateValue
	var priority: TransferPriority?
	var totalSize: Int64
	var fileIndices: [Int]
	var repairFileIndex: Int?
	var expanded: Bool
	var isRenaming: Bool
	init(torrentID: String, node: FileNode, expanded: Bool, isRenaming: Bool) {
		self.torrentID = torrentID
		path = node.path
		original = node.original
		title = node.title
		isFolder = node.isFolder
		selection = node.selection
		priority = node.priority
		totalSize = node.files.reduce(0) { $0 + $1.size }
		fileIndices = node.files.map(\.index)
		repairFileIndex = !node.isFolder ? node.files.first.flatMap { $0.pad ? nil : $0.index } : nil
		self.expanded = expanded
		self.isRenaming = isRenaming
	}
}
private struct FileRowActions {
	var toggleExpanded: (String) -> Void
	var setSelected: (Set<Int>, Bool) -> Void
	var setPriority: (Set<Int>, TransferPriority) -> Void
	var recheck: ([Int]) -> Void
	var rename: (String) -> Void
	var commitRename: (RenamePathTarget, String) -> Void
	var cancelRename: () -> Void
	var repair: (Int) -> Void
}
private struct FileNodeRow: View, Equatable {
	var state: FileRowState
	var actions: FileRowActions
	static func == (lhs: Self, rhs: Self) -> Bool { lhs.state == rhs.state }
	var body: some View {
		VStack(alignment: .leading, spacing: 4) {
			HStack(spacing: 5) {
				if state.isFolder {
					Button { actions.toggleExpanded(state.path) } label: { Image(systemName: state.expanded ? "chevron.down" : "chevron.right").font(.caption2) }
						.buttonStyle(.plain).frame(width: 12)
						.controlHelp("\(state.expanded ? "Collapse" : "Expand") folder \(state.path)")
						.accessibilityValue(state.expanded ? "Expanded" : "Collapsed")
				} else { Spacer().frame(width: 12) }
				MixedCheckbox(state: state.selection, label: "Download \(state.path)", identifier: "Download \(state.title)") { value in
					actions.setSelected(Set(state.fileIndices), value)
				}.frame(width: 18, height: 18)
				Image(systemName: state.isFolder ? "folder" : "doc").foregroundStyle(.secondary).accessibilityHidden(true)
				VStack(alignment: .leading, spacing: 2) {
					let target = RenamePathTarget(torrentID: state.torrentID, path: state.path)
					if state.isRenaming {
						InlineRenameField(
							initialText: state.title,
							identifier: "local-name",
							label: "Local \(state.isFolder ? "folder" : "file") name",
							font: .systemFont(ofSize: NSFont.systemFontSize),
							onCommit: { actions.commitRename(target, $0) },
							onCancel: { actions.cancelRename() }
						)
					} else {
						Text(state.title).lineLimit(1)
					}
					if state.original != state.path { Text("Original: \((state.original as NSString).lastPathComponent)").font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
					FileProgressDetail(torrentID: state.torrentID, fileIndices: state.fileIndices, totalSize: state.totalSize, selected: state.selection != .off)
				}
				Spacer(minLength: 4)
				if state.priority == .high {
					Image(systemName: "arrow.up.circle.fill").font(.caption2).foregroundStyle(Color.accentColor).help("High priority")
				} else if state.priority == .low {
					Image(systemName: "arrow.down.circle").font(.caption2).foregroundStyle(.secondary).help("Low priority")
				} else if state.priority == nil {
					Image(systemName: "arrow.up.arrow.down.circle").font(.caption2).foregroundStyle(.secondary).help("Mixed file priorities")
				}
				FileProgressBadge(torrentID: state.torrentID, fileIndices: state.fileIndices, totalSize: state.totalSize, selected: state.selection != .off)
			}.contextMenu {
				Section("Priority") {
					ForEach(TransferPriority.allCases.reversed()) { priority in
						Button {
							actions.setPriority(Set(state.fileIndices), priority)
						} label: {
							if state.priority == priority { Label(priority.label, systemImage: "checkmark") }
							else { Text(priority.label) }
						}
					}
				}
				Divider()
				Button("Verify Local Data") { actions.recheck(state.fileIndices) }.help("Hash complete pieces overlapping these files, including shared boundary bytes.")
				Button("Rename Local \(state.isFolder ? "Folder" : "File")") { actions.rename(state.path) }.help("Rename local contents while preserving the original torrent metadata.")
				if let index = state.repairFileIndex {
					Button("Repair from local file…") { actions.repair(index) }.help("Repair this file from a local copy, preserving the source.")
				}
			}
		}
	}
}
@MainActor private func completedBytes(torrentID: String, fileIndices: [Int], in store: TransferStore) -> Int64 {
	guard let files = store.transfers.first(where: { $0.id == torrentID })?.files else { return 0 }
	var total: Int64 = 0
	for index in fileIndices {
		if index < files.count, files[index].index == index {
			total += files[index].done
		} else if let file = files.first(where: { $0.index == index }) {
			total += file.done
		}
	}
	return total
}
private struct FileProgressBadge: View {
	@EnvironmentObject private var store: TransferStore
	var torrentID: String
	var fileIndices: [Int]
	var totalSize: Int64
	var selected: Bool
	var body: some View {
		let done = completedBytes(torrentID: torrentID, fileIndices: fileIndices, in: store)
		let complete = totalSize == 0 ? selected : done >= totalSize
		if complete {
			Image(systemName: "checkmark.circle.fill")
				.font(.caption)
				.foregroundStyle(.green)
				.accessibilityLabel("Finished")
				.help("Finished")
		} else if selected && totalSize > 0 {
			let percent = Int((Double(done) / Double(totalSize)) * 100)
			Text("\(percent)%")
				.font(.caption2)
				.monospacedDigit()
				.foregroundStyle(done > 0 ? Color.primary : .secondary)
		}
	}
}
private struct FileProgressDetail: View {
	@EnvironmentObject private var store: TransferStore
	var torrentID: String
	var fileIndices: [Int]
	var totalSize: Int64
	var selected: Bool
	var body: some View {
		let done = completedBytes(torrentID: torrentID, fileIndices: fileIndices, in: store)
		let complete = totalSize == 0 ? selected : done >= totalSize
		let fraction = totalSize > 0 ? min(1, max(0, Double(done) / Double(totalSize))) : (selected ? 1 : 0)
		HStack(spacing: 6) {
			if selected || done > 0 {
				GeometryReader { proxy in
					ZStack(alignment: .leading) {
						Capsule().fill(.quaternary)
						if fraction > 0 {
							Capsule().fill(complete ? Color.green : Color.accentColor)
								.frame(width: max(2, proxy.size.width * fraction))
						}
					}
				}
				.frame(width: 48, height: 3)
				.accessibilityHidden(true)
			}
			if complete {
				Text(bytes(totalSize)).font(.caption2).foregroundStyle(.secondary).monospacedDigit()
			} else if !selected && done == 0 {
				Text("Skipped · \(bytes(totalSize))").font(.caption2).foregroundStyle(.secondary).monospacedDigit()
			} else {
				Text("\(bytes(done)) / \(bytes(totalSize))").font(.caption2).foregroundStyle(.secondary).monospacedDigit()
			}
		}.lineLimit(1)
	}
}
struct MixedCheckbox: NSViewRepresentable {
	var state: NSControl.StateValue
	var label: String
	var identifier: String
	var action: (Bool) -> Void
	func makeCoordinator() -> Coordinator { Coordinator(action) }
	func makeNSView(context: Context) -> NSButton { let button = MixedCheckboxButton(checkboxWithTitle: "", target: context.coordinator, action: #selector(Coordinator.changed(_:))); button.allowsMixedState = true; return button }
	func updateNSView(_ button: NSButton, context: Context) { button.state = state; button.toolTip = label; button.setAccessibilityLabel(label); button.setAccessibilityIdentifier(identifier); button.setAccessibilityHelp("Include or exclude these contents from downloading. Mixed means only some files are selected."); context.coordinator.action = action; context.coordinator.state = state }
	final class Coordinator: NSObject {
		var action: (Bool) -> Void
		var state: NSControl.StateValue = .off
		init(_ action: @escaping (Bool) -> Void) { self.action = action }
		@objc func changed(_ sender: NSButton) { let enabled = state != .on; state = enabled ? .on : .off; sender.state = state; action(enabled) }
	}
}

private final class MixedCheckboxButton: NSButton {
	override func accessibilityPerformPress() -> Bool {
		guard isEnabled else { return false }
		performClick(nil); return true
	}
}
