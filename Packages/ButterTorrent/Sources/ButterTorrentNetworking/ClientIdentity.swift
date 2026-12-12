import Foundation

/// ClientIdentity defines Butter's BEP 20 peer ID prefix, BEP 10 client name, and HTTP User-Agent.
public struct ClientIdentity: Equatable, Hashable, Sendable {
	public static let `default` = ClientIdentity()
	private static let peerIDAlphabet: [UInt8] = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz".utf8)
	private static let base36Alphabet: [UInt8] = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ".utf8)

	public let name: String
	public let code: String
	public let version: String

	public init(name: String = "Butter", code: String = "Bu", version: String = "0.1.0") {
		let cleanName = Self.sanitise(name, fallback: "Butter")
		let cleanVersion = Self.sanitise(version, fallback: "0.1.0")
		let validCode = code.utf8.count == 2 && code.utf8.allSatisfy { Self.isASCIIAlphanumeric($0) }
		self.name = cleanName
		self.code = validCode ? code : "Bu"
		self.version = cleanVersion
	}

	/// HTTP User-Agent string (e.g. "Butter/0.20.2").
	public var userAgent: String { "\(name)/\(version)" }

	/// BEP 10 extended handshake client name (e.g. "Butter 0.20.2").
	public var extendedClientName: String { "\(name) \(version)" }

	/// Four-character BEP 20 version code using base-36 per numeric component (0-9, A-Z).
	public var versionCode: String {
		let parts = version.split(separator: ".").prefix(4).map { segment -> Int in
			let digits = segment.prefix(while: { $0.isASCII && $0.isNumber })
			return min(35, max(0, Int(digits) ?? 0))
		}
		var bytes: [UInt8] = []
		bytes.reserveCapacity(4)
		for index in 0..<4 {
			let value = index < parts.count ? parts[index] : 0
			bytes.append(Self.base36Alphabet[value])
		}
		return String(decoding: bytes, as: UTF8.self)
	}

	/// Eight-byte Azureus-style BEP 20 peer ID prefix (e.g. "-Bu0K20-").
	public var peerIDPrefix: Data { Data("-\(code)\(versionCode)-".utf8) }

	/// Generates a 20-byte BEP 20 peer ID with 12 URL-safe alphanumeric random bytes.
	public func makePeerID() -> Data {
		var bytes = peerIDPrefix
		bytes.reserveCapacity(20)
		for _ in 0..<12 {
			bytes.append(Self.peerIDAlphabet[Int.random(in: 0..<Self.peerIDAlphabet.count)])
		}
		return bytes
	}

	/// Generates an 8-character lowercase hex tracker session key.
	public static func makeTrackerKey() -> String {
		String(format: "%08x", UInt32.random(in: .min ... .max))
	}

	private static func isASCIIAlphanumeric(_ byte: UInt8) -> Bool {
		(48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
	}

	private static func sanitise(_ value: String, fallback: String) -> String {
		let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty, trimmed.utf8.count <= 64,
			!trimmed.utf8.contains(where: { $0 < 32 || $0 == 127 }) else { return fallback }
		return trimmed
	}
}
