import Foundation
import Testing
import ButterTorrentMetadata
@testable import ButterTorrentNetworking

@Suite struct TrackerTests {
	@Test func binaryAnnounceAndExistingPasskey() throws {
		var request = trackerRequest()
		request.counters = TrackerCounters(downloaded: 17, left: 3, corrupt: 5, redundant: 9)
		request.event = .started; request.trackerID = Data([0, 43, 255])
		let url = try request.url(for: URL(string: "https://tracker.invalid/announce?passkey=a%2Bb")!)
		let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.percentEncodedQuery!
		#expect(query.contains("passkey=a%2Bb") && query.contains("info_hash=%00%01"))
		#expect(query.contains("trackerid=%00%2B%FF") && query.contains("event=started") && query.contains("compact=1"))
		#expect(query.contains("downloaded=17") && query.contains("corrupt=5") && query.contains("redundant=9"))
		for value in ["http://127.0.0.1/admin", "https://t.invalid/?info_hash=x", "https://t.invalid/?event=stopped", "https://t.invalid/?%74rackerid=x", "https://t.invalid/?corrupt=1", "https://t.invalid/?redundant=1"] {
			#expect(throws: HTTPServiceError.self) { try trackerRequest().url(for: URL(string: value)!) }
		}
		for (host, local, loopback) in [
			("127.0.0.2", true, true), ("localhost", true, true), ("[::1]", true, true), ("[::ffff:127.0.0.1]", true, true),
			("10.0.0.1", true, false), ("172.16.0.1", true, false), ("192.168.1.1", true, false), ("[fc00::1]", true, false),
			("8.8.8.8", false, false), ("[2001:db8::1]", false, false)
		] {
			let url = URL(string: "http://\(host)/announce")!
			#expect(HTTPURL.localLiteral(url) == local)
			#expect(HTTPURL.localLiteral(url, loopbackOnly: true) == loopback)
		}
	}
	@Test func compactAndDictionaryResponses() throws {
		let data = try bencode([
			"interval": .integer(60), "peers": .bytes(Data([127, 0, 0, 1, 0x1a, 0xe1, 127, 0, 0, 1, 0x1a, 0xe1])),
			"peers6": .bytes(Data(repeating: 0, count: 15) + Data([1, 0x1a, 0xe2])),
			"tracker id": .bytes(Data([0, 255])), "complete": .integer(4), "incomplete": .integer(2)
		])
		let response = try TrackerResponse(data)
		#expect(response.peers.map(\.address) == ["127.0.0.1", "::1"])
		#expect(response.peers.map(\.port) == [6881, 6882] && response.complete == 4)
		let entry = BencodeValue.dictionary([Data("ip".utf8): .bytes(Data("2001:db8::1".utf8)), Data("port".utf8): .integer(80)])
		let list = try TrackerResponse(bencode(["interval": .integer(1), "peers": .list([entry])]))
		#expect(list.peers.first?.address == "2001:db8::1")
	}
	@Test func failuresAndMalformedPeerBounds() throws {
		let cases: [[String: BencodeValue]] = [
			["failure reason": .bytes(Data("denied".utf8))],
			["interval": .integer(0)], ["interval": .integer(1), "min interval": .bytes(Data())],
			["interval": .integer(1), "peers": .bytes(Data([1]))],
			["interval": .integer(1), "peers6": .bytes(Data(repeating: 0, count: 17))],
			["interval": .integer(1), "peers": .bytes(Data([127, 0, 0, 1, 0, 0]))],
			["interval": .integer(1), "complete": .integer(-1)]
		]
		for fields in cases { let data = try bencode(fields); #expect(throws: (any Error).self) { try TrackerResponse(data) } }
		let peers = try bencode(["interval": .integer(1), "peers": .bytes(Data([127, 0, 0, 1, 0, 80]))])
		#expect(throws: HTTPServiceError.self) { try TrackerResponse(peers, maximumPeers: 0) }
	}
	@Test func localAnnounceRoundTrip() async throws {
		let body = try trackerBody()
		let identity = ClientIdentity(version: "0.20.2")
		let server = try await HTTPFixture.start { input in
			guard input.target.hasPrefix("/announce?"), input.target.contains("info_hash=%00%01"), input.target.contains("event=started"),
				input.target.contains("key=deadbeef"), input.headers["user-agent"] == "Butter/0.20.2" else { return .init(status: 400) }
			return .init(body: body, chunked: true)
		}
		var request = trackerRequest(); request.event = .started; request.key = "deadbeef"
		do {
			let transport = NetworkHTTPTransport(userAgent: identity.userAgent)
			let response = try await HTTPTrackerClient(transport: transport).announce(to: server.url.appendingPathComponent("announce"), request: request)
			#expect(response.interval == 60 && response.peers.isEmpty)
		} catch { await server.stop(); throw error }
		await server.stop()
	}
	@Test func clientIdentityPeerIDAndTrackerKey() throws {
		let release = ClientIdentity(version: "0.20.2")
		#expect(release.userAgent == "Butter/0.20.2")
		#expect(release.extendedClientName == "Butter 0.20.2")
		#expect(release.versionCode == "0K20")
		#expect(release.peerIDPrefix == Data("-Bu0K20-".utf8))
		let first = release.makePeerID(), second = release.makePeerID()
		#expect(first.count == 20 && second.count == 20 && first != second)
		#expect(first.prefix(8) == Data("-Bu0K20-".utf8))
		#expect(HTTPURL.encode(first) == String(decoding: first, as: UTF8.self))
		let key = ClientIdentity.makeTrackerKey()
		#expect(key.count == 8 && key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) })
		let sanitised = ClientIdentity(name: "Bad\r\nName", code: "BAD", version: "1.2.3")
		#expect(sanitised.name == "Butter" && sanitised.code == "Bu" && sanitised.versionCode == "1230")
		var badKey = trackerRequest(); badKey.key = "bad key!"
		#expect(throws: HTTPServiceError.self) { try badKey.url(for: URL(string: "https://tracker.invalid/announce")!) }
	}
}

actor ScriptedTracker: TrackerAnnouncing {
	struct Call: Sendable { let url: URL; let request: TrackerRequest }
	struct Reply: Sendable {
		var seeds: Int64?
		var partials: Int64?
		var peers: Data
		static let defaultPeer = Reply(seeds: 1, partials: 0, peers: Data([127, 0, 0, 1, 0x1a, 0xe1]))
		static let empty = Reply(seeds: 0, partials: 0, peers: Data())
	}
	var calls: [Call] = []
	var failures: Set<String> = []
	var replies: [String: Reply] = [:]
	func fail(_ hosts: Set<String>) { failures = hosts }
	func setReply(_ reply: Reply, for host: String) { replies[host] = reply }
	func announce(to tracker: URL, request: TrackerRequest) async throws -> TrackerResponse {
		calls.append(Call(url: tracker, request: request))
		let host = tracker.host!
		if failures.contains(host) { throw HTTPServiceError.status(503) }
		let reply = replies[host] ?? .defaultPeer
		var fields: [String: BencodeValue] = [
			"interval": .integer(60), "min interval": .integer(90),
			"peers": .bytes(reply.peers), "tracker id": .bytes(Data("session".utf8))
		]
		if let seeds = reply.seeds { fields["complete"] = .integer(seeds) }
		if let partials = reply.partials { fields["incomplete"] = .integer(partials) }
		return try TrackerResponse(bencode(fields))
	}
}

@Suite struct TrackerLifecycleTests {
	@Test func initialPrivateFailureDrainsBeforeTryingAnotherTracker() async throws {
		let a = URL(string: "https://a.invalid/announce")!, b = URL(string: "https://b.invalid/announce")!
		let client = ScriptedTracker(), switched = TrackerSwitchRecorder()
		await client.fail(["a.invalid"])
		let session = try TrackerAnnouncer(tiers: [[a], [b]], request: trackerRequest(), client: client,
			privateTorrent: true, beforeSwitch: { await switched.record($0) })
		try await session.start(TrackerCounters(left: 3))
		#expect(await client.calls.map(\.url) == [a, b])
		#expect(await switched.urls == [b])
		await client.fail([]); try await session.stop(TrackerCounters(left: 3))
	}
	@Test(arguments: [false, true]) func privateFailoverKeepsItsTrackerUntilFailure(_ isPrivate: Bool) async throws {
		let a = URL(string: "https://a.invalid/announce")!, b = URL(string: "https://b.invalid/announce")!
		let client = ScriptedTracker(), clock = TestClock(), switched = TrackerSwitchRecorder()
		let session = try TrackerAnnouncer(tiers: [[a], [b]], request: trackerRequest(), client: client, clock: clock,
			privateTorrent: isPrivate, beforeSwitch: { await switched.record($0) })
		try await session.start(TrackerCounters(left: 3))
		await client.fail(["a.invalid"]); clock.advance(90)
		_ = try await session.announceIfDue(TrackerCounters(left: 3))
		#expect(await client.calls.map(\.url) == [a, a, b])
		#expect(await switched.urls == (isPrivate ? [b] : []))
		await client.fail([]); clock.advance(90)
		_ = try await session.announceIfDue(TrackerCounters(left: 3))
		#expect(await client.calls.last?.url == b)
		await client.fail(["b.invalid"]); clock.advance(90)
		_ = try await session.announceIfDue(TrackerCounters(left: 3))
		#expect(await client.calls.last?.url == a)
		#expect(await switched.urls == (isPrivate ? [b, a] : []))
		await client.fail([])
		try await session.stop(TrackerCounters(left: 3))
	}
	@Test func appendingATrackerRecoversAnActiveFailedLifecycle() async throws {
		let a = URL(string: "https://a.invalid/announce")!, b = URL(string: "https://b.invalid/announce")!
		let client = ScriptedTracker(), clock = TestClock()
		await client.fail(["a.invalid"])
		let session = try TrackerAnnouncer(tiers: [[a]], request: trackerRequest(), client: client, clock: clock)
		await #expect(throws: (any Error).self) { try await session.start(TrackerCounters(left: 3)) }
		try await session.append(b); try await session.append(b)
		#expect(try await session.announceIfDue(TrackerCounters(left: 3)) != nil)
		try await session.stop(TrackerCounters(left: 3))
		let calls = await client.calls.filter { $0.url == b }
		#expect(calls.map { $0.request.event } == [.started, .stopped])
		#expect(await session.messages[a] != nil)
	}
	@Test func tiersPromotionAndLifecycle() async throws {
		let a = URL(string: "https://a.invalid/announce")!, b = URL(string: "https://b.invalid/announce")!, c = URL(string: "https://c.invalid/announce")!
		let client = ScriptedTracker(), clock = TestClock()
		await client.fail(["a.invalid"])
		let session = try TrackerAnnouncer(tiers: [[a, b], [c]], request: trackerRequest(), client: client, clock: clock, order: { $0 })
		try await session.start(TrackerCounters(left: 3))
		#expect(await client.calls.map(\.url) == [a, b])
		#expect(try await session.announceIfDue(TrackerCounters(left: 2)) == nil)
		clock.advance(90)
		_ = try await session.announceIfDue(TrackerCounters(left: 2))
		let periodic = await client.calls.last
		#expect(periodic?.url == b && periodic?.request.event == nil)
		try await session.complete(TrackerCounters(downloaded: 3, left: 0))
		try await session.complete(TrackerCounters(downloaded: 3, left: 0))
		try await session.stop(TrackerCounters(downloaded: 3, left: 0))
		let calls = await client.calls
		#expect(calls.map { $0.request.event?.rawValue ?? "periodic" } == ["started", "started", "periodic", "completed", "stopped"])
		#expect(calls.last?.request.trackerID == Data("session".utf8))
		#expect(await session.status.phase == .stopped)
	}
	@Test func backoffFallbackAndInitiallyCompleteSeed() async throws {
		let a = URL(string: "https://a.invalid/announce")!, b = URL(string: "https://b.invalid/announce")!
		let client = ScriptedTracker(), clock = TestClock()
		await client.fail(["a.invalid", "b.invalid"])
		let session = try TrackerAnnouncer(tiers: [[a], [b]], request: trackerRequest(left: 0), client: client, clock: clock, order: { $0 })
		do { try await session.start(TrackerCounters(left: 0)); Issue.record("Failed trackers returned success") } catch { }
		let failed = await session.status
		#expect(failed.nextAnnounce == 130 && failed.consecutiveFailures == 1)
		#expect(try await session.announceIfDue(TrackerCounters(left: 0)) == nil)
		clock.advance(30)
		do { _ = try await session.announceIfDue(TrackerCounters(left: 0)); Issue.record("Failed trackers returned success") } catch { }
		#expect(await session.status.nextAnnounce == 190)
		await client.fail([]); clock.advance(60)
		_ = try await session.announceIfDue(TrackerCounters(left: 0))
		#expect(try await session.complete(TrackerCounters(left: 0)) == nil)
		try await session.stop(TrackerCounters(left: 0))
		#expect(await client.calls.filter { $0.request.event == .completed }.isEmpty)
	}
	@Test func cancellationSettlesWithoutBackoffAndBlocksOverlappingCommands() async throws {
		let http = BlockingHTTP()
		let session = try TrackerAnnouncer(tiers: [[URL(string: "https://tracker.invalid/announce")!]], request: trackerRequest(), client: HTTPTrackerClient(transport: http))
		let task = Task { try await session.start(TrackerCounters(left: 3)) }
		try await http.waitForRequests(1)
		do { try await session.stop(TrackerCounters(left: 3)); Issue.record("Overlapping stop admitted") }
		catch { #expect(error as? HTTPServiceError == .busy) }
		task.cancel()
		do { _ = try await task.value; Issue.record("Cancelled tracker returned success") } catch { #expect(error is CancellationError) }
		#expect(await http.cancelled == 1)
		#expect(await session.status.consecutiveFailures == 0)
		let retry = Task { try await session.announceIfDue(TrackerCounters(left: 3)) }
		try await http.waitForRequests(2)
		await http.release(HTTPResponse(status: 200, body: try trackerBody()))
		#expect(try await retry.value?.interval == 60)
	}
	@Test func brokenTrackerIsDemotedAndAutoDisabledAfterRepeatedFailures() async throws {
		let a = URL(string: "https://a.invalid/announce")!, b = URL(string: "https://b.invalid/announce")!
		let client = ScriptedTracker(), clock = TestClock()
		await client.fail(["a.invalid"])
		let session = try TrackerAnnouncer(tiers: [[a], [b]], request: trackerRequest(), client: client, clock: clock,
			order: { $0 }, maximumConsecutiveFailures: 3)
		_ = try await session.start(TrackerCounters(left: 3))
		#expect(await client.calls.map(\.url) == [a, b])
		// Healthy b stays primary on subsequent announces without retrying broken a.
		clock.advance(90)
		_ = try await session.announceIfDue(TrackerCounters(left: 3))
		#expect(await client.calls.last?.url == b)
		// If b also fails temporarily, a is retried until it hits the failure limit and is disabled.
		await client.fail(["a.invalid", "b.invalid"])
		clock.advance(90)
		await #expect(throws: (any Error).self) { _ = try await session.announceIfDue(TrackerCounters(left: 3)) }
		clock.advance(120)
		await #expect(throws: (any Error).self) { _ = try await session.announceIfDue(TrackerCounters(left: 3)) }
		#expect(await session.disabled.contains(a))
		#expect(await session.messages[a]?.contains("Disabled after 3 consecutive failures") == true)
		// Even if a recovers later, it stays disabled until restarted or re-appended.
		await client.fail(["b.invalid"])
		let callsBefore = await client.calls.count
		clock.advance(240)
		await #expect(throws: (any Error).self) { _ = try await session.announceIfDue(TrackerCounters(left: 3)) }
		let callsAfter = await client.calls.dropFirst(callsBefore).map(\.url)
		#expect(!callsAfter.contains(a))
	}
	@Test func zeroPeerTrackersAreSkippedForTrackersWithPeers() async throws {
		let empty = URL(string: "https://empty.invalid/announce")!, active = URL(string: "https://active.invalid/announce")!
		let client = ScriptedTracker(), clock = TestClock()
		await client.setReply(.empty, for: "empty.invalid")
		await client.setReply(.init(seeds: 4, partials: 2, peers: Data([127, 0, 0, 1, 0x1a, 0xe1])), for: "active.invalid")
		let session = try TrackerAnnouncer(tiers: [[empty], [active]], request: trackerRequest(), client: client, clock: clock, order: { $0 })
		let initial = try await session.start(TrackerCounters(left: 3))
		#expect(initial.peers.count == 1 && initial.complete == 4)
		#expect(await client.calls.map(\.url) == [empty, active])
		// Next announce skips the known zero-peer tracker and goes straight to active.
		clock.advance(90)
		let periodic = try await session.announceIfDue(TrackerCounters(left: 3))
		#expect(periodic?.complete == 4)
		#expect(await client.calls.last?.url == active)
		#expect(await client.calls.filter { $0.url == empty }.count == 1)
	}
	@Test func trackersArePrioritisedBySeedsThenPartials() async throws {
		let partialLow = URL(string: "https://low.invalid/announce")!
		let partialHigh = URL(string: "https://high.invalid/announce")!
		let seeded = URL(string: "https://seed.invalid/announce")!
		let client = ScriptedTracker(), clock = TestClock()
		let onePeer = Data([127, 0, 0, 1, 0x1a, 0xe1])
		await client.setReply(.init(seeds: 0, partials: 2, peers: onePeer), for: "low.invalid")
		await client.setReply(.init(seeds: 0, partials: 9, peers: onePeer), for: "high.invalid")
		await client.setReply(.init(seeds: 6, partials: 1, peers: onePeer), for: "seed.invalid")
		let session = try TrackerAnnouncer(tiers: [[partialLow], [partialHigh], [seeded]], request: trackerRequest(), client: client, clock: clock, order: { $0 })
		// First announce hits partialLow (returns partials immediately).
		_ = try await session.start(TrackerCounters(left: 3))
		#expect(await client.calls.last?.url == partialLow)
		// Second announce probes untried partialHigh (0 seeds, 9 partials).
		clock.advance(90)
		_ = try await session.announceIfDue(TrackerCounters(left: 3))
		#expect(await client.calls.last?.url == partialHigh)
		// Third announce probes untried seeded (6 seeds) -> becomes primary.
		clock.advance(90)
		_ = try await session.announceIfDue(TrackerCounters(left: 3))
		#expect(await client.calls.last?.url == seeded)
		// Fourth announce stays on seeded (highest seeds).
		clock.advance(90)
		_ = try await session.announceIfDue(TrackerCounters(left: 3))
		#expect(await client.calls.last?.url == seeded)
		// If seeded fails, partialHigh (9 partials) is chosen ahead of partialLow (2 partials).
		await client.fail(["seed.invalid"])
		clock.advance(90)
		_ = try await session.announceIfDue(TrackerCounters(left: 3))
		#expect(await client.calls.last?.url == partialHigh)
	}
}

actor TrackerSwitchRecorder {
	var urls: [URL] = []
	func record(_ url: URL) { urls.append(url) }
}
