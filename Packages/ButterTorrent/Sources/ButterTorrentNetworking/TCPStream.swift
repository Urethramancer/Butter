import Foundation
@preconcurrency import Network
import os
import Security

private final class SingleWaiter<Value: Sendable>: @unchecked Sendable {
	private struct State {
		var result: Result<Value, Error>?
		var continuation: CheckedContinuation<Value, Error>?
	}
	private let state = OSAllocatedUnfairLock(initialState: State())
	@discardableResult func resolveOnce(_ result: Result<Value, Error>) -> Bool {
		let outcome = state.withLock { state -> (Bool, CheckedContinuation<Value, Error>?) in
			guard state.result == nil else { return (false, nil) }
			state.result = result
			let continuation = state.continuation
			state.continuation = nil
			return (true, continuation)
		}
		outcome.1?.resume(with: result)
		return outcome.0
	}
	func value() async throws -> Value {
		try await withTaskCancellationHandler {
			try await withCheckedThrowingContinuation { continuation in
				let resolved = state.withLock { state -> Result<Value, Error>? in
					if let result = state.result { return result }
					state.continuation = continuation
					return nil
				}
				if let resolved { continuation.resume(with: resolved) }
			}
		} onCancel: { self.resolveOnce(.failure(CancellationError())) }
	}
}

/// TCPStream is a bounded Network-framework stream. Cancelling I/O closes the stream.
public final class TCPStream: @unchecked Sendable {
	private struct State {
		var closed: Error?
		var reading = false
		var writing = false
		var eof = false
		var ready = false
		var readCancel: (@Sendable (Error) -> Void)?
		var writeCancel: (@Sendable (Error) -> Void)?
	}
	private let connection: NWConnection
	private let queue = DispatchQueue(label: "Butter.TCP")
	private let state = OSAllocatedUnfairLock(initialState: State())
	private let deadlines: ConnectionDeadlines
	private let onClose: @Sendable () -> Void
	private let opened = SingleWaiter<Void>()
	public var isClosed: Bool { state.withLock { $0.closed != nil } }
	public var remoteEndpoint: NetworkEndpoint? {
		guard case .hostPort(let host, let port) = connection.endpoint else { return nil }
		return try? NetworkEndpoint(String(describing: host), port: port.rawValue)
	}
	private init(_ connection: NWConnection, clock: any TransportClock, onClose: @escaping @Sendable () -> Void = {}) {
		self.connection = connection; deadlines = ConnectionDeadlines(clock: clock); self.onClose = onClose
		connection.stateUpdateHandler = { [weak self] state in
			guard let self else { return }
			switch state {
			case .ready: self.state.withLock { $0.ready = true }; self.opened.resolveOnce(.success(()))
			case .failed(let error): self.close(error)
			case .waiting(let error): self.close(error)
			case .cancelled: self.close()
			default: break
			}
		}
	}
	public static func connect(to endpoint: NetworkEndpoint, tlsServerName: String? = nil, timeout: TimeInterval = 10,
		clock: any TransportClock = ContinuousTransportClock(), budget: TCPPeerBudget? = nil) async throws -> TCPStream {
		try Task.checkCancellation()
		guard endpoint.port > 0, !endpoint.address.isUnspecified, !endpoint.address.isMulticast else { throw NetworkFailure.invalid("TCP destination") }
		let tls: NWProtocolTLS.Options?
		if let name = tlsServerName {
			guard !name.isEmpty, name.utf8.count <= 253, !name.utf8.contains(0) else { throw NetworkFailure.invalid("TLS server name") }
			let options = NWProtocolTLS.Options()
			sec_protocol_options_set_tls_server_name(options.securityProtocolOptions, name)
			sec_protocol_options_set_peer_authentication_required(options.securityProtocolOptions, true)
			tls = options
		} else { tls = nil }
		let lease = budget?.acquire()
		guard budget == nil || lease != nil else { throw NetworkFailure.limit("peer connections") }
		let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
		// Explicit port-zero binding avoids intermittent EADDRINUSE during
		// connection churn while retaining automatic local address/port selection.
		parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(endpoint.address.isIPv6 ? "::" : "0.0.0.0"), port: .any)
		let connection = NWConnection(host: NWEndpoint.Host(endpoint.address.description), port: NWEndpoint.Port(rawValue: endpoint.port)!, using: parameters)
		let stream = TCPStream(connection, clock: clock) { lease?.release() }
		try await stream.start(timeout: timeout)
		return stream
	}
	static func accept(_ connection: NWConnection, clock: any TransportClock, onClose: @escaping @Sendable () -> Void) async throws -> TCPStream {
		let stream = TCPStream(connection, clock: clock, onClose: onClose)
		try await stream.start(timeout: 10)
		return stream
	}
	private func start(timeout: TimeInterval) async throws {
		defer { deadlines.remove(slot: .open) }
		do {
			try deadlines.insert(slot: .open, timeout: timeout) { [weak self, opened] error in
				if opened.resolveOnce(.failure(error)) { self?.close(error) }
			}
			connection.start(queue: queue)
			try await opened.value()
		}
		catch { close(error); throw error }
	}
	public func read(maximumBytes: Int = 65_536, timeout: TimeInterval = 30) async throws -> Data {
		try Task.checkCancellation()
		guard (1...1_048_576).contains(maximumBytes) else { throw NetworkFailure.invalid("TCP read size") }
		let waiter = SingleWaiter<Data>()
		let ended = try state.withLock { state -> Bool in
			if let closed = state.closed { throw closed }
			guard state.ready, !state.reading else { throw NetworkFailure.busy }
			if state.eof { return true }
			state.reading = true; state.readCancel = { waiter.resolveOnce(.failure($0)) }
			return false
		}
		if ended { return Data() }
		defer { deadlines.remove(slot: .read) }
		do {
			try deadlines.insert(slot: .read, timeout: timeout) { [weak self] error in
				if waiter.resolveOnce(.failure(error)) { self?.close(error) }
			}
		} catch { close(error); throw error }
		connection.receive(minimumIncompleteLength: 1, maximumLength: maximumBytes) { [weak self] data, _, complete, error in
			guard let self else { return }
			self.state.withLock { $0.reading = false; $0.eof = complete; $0.readCancel = nil }
			if let error { waiter.resolveOnce(.failure(error)); self.close(error) }
			else if let data, !data.isEmpty { waiter.resolveOnce(.success(data)) }
			else if complete { waiter.resolveOnce(.success(Data())) }
			else { waiter.resolveOnce(.failure(NetworkFailure.invalid("empty TCP receive"))); self.close() }
		}
		do { return try await waiter.value() }
		catch { close(error); throw error }
	}
	public func write(_ data: Data, timeout: TimeInterval = 30) async throws {
		try Task.checkCancellation()
		guard !data.isEmpty, data.count <= 1_048_576 else { throw NetworkFailure.invalid("TCP write size") }
		let waiter = SingleWaiter<Void>()
		try state.withLock { state in
			if let closed = state.closed { throw closed }
			guard state.ready, !state.writing else { throw NetworkFailure.busy }
			state.writing = true; state.writeCancel = { waiter.resolveOnce(.failure($0)) }
		}
		defer { deadlines.remove(slot: .write) }
		do {
			try deadlines.insert(slot: .write, timeout: timeout) { [weak self] error in
				if waiter.resolveOnce(.failure(error)) { self?.close(error) }
			}
		} catch { close(error); throw error }
		connection.send(content: data, completion: .contentProcessed { [weak self] error in
			guard let self else { return }
			self.state.withLock { $0.writing = false; $0.writeCancel = nil }
			if let error { waiter.resolveOnce(.failure(error)); self.close(error) }
			else { waiter.resolveOnce(.success(())) }
		})
		do { try await waiter.value() }
		catch { close(error); throw error }
	}
	public func close() { close(NetworkFailure.closed) }
	private func close(_ error: Error) {
		let pending = state.withLock { state -> (Bool, (@Sendable (Error) -> Void)?, (@Sendable (Error) -> Void)?) in
			guard state.closed == nil else { return (false, nil, nil) }
			state.closed = error
			let readCancel = state.readCancel; state.readCancel = nil
			let writeCancel = state.writeCancel; state.writeCancel = nil
			return (true, readCancel, writeCancel)
		}
		guard pending.0 else { return }
		opened.resolveOnce(.failure(error)); deadlines.close(error); connection.cancel()
		pending.1?(error)
		pending.2?(error)
		onClose()
	}
	deinit { deadlines.close(NetworkFailure.closed); connection.cancel() }
}
