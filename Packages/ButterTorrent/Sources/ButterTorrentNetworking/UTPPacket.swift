import Foundation

enum UTPPacketType: UInt8, Sendable { case data = 0, fin = 1, state = 2, reset = 3, syn = 4 }

struct UTPPacket: Sendable {
	let type: UTPPacketType
	let connection: UInt16
	var timestamp: UInt32
	var difference: UInt32
	var window: UInt32
	let sequence: UInt16
	let acknowledgement: UInt16
	var selective = Data()
	var payload = Data()
	init(type: UTPPacketType, connection: UInt16, timestamp: UInt32 = 0, difference: UInt32 = 0, window: UInt32 = 262_144,
		sequence: UInt16, acknowledgement: UInt16, selective: Data = Data(), payload: Data = Data()) {
		self.type = type; self.connection = connection; self.timestamp = timestamp; self.difference = difference; self.window = window
		self.sequence = sequence; self.acknowledgement = acknowledgement; self.selective = selective; self.payload = payload
	}
	init(_ bytes: Data) throws {
		guard (20...4096).contains(bytes.count) else { throw NetworkFailure.invalid("µTP header") }
		let base = bytes.startIndex
		guard bytes[base] & 15 == 1, let type = UTPPacketType(rawValue: bytes[base] >> 4) else { throw NetworkFailure.invalid("µTP header") }
		self.type = type; connection = try PacketBytes.uint16(bytes, at: 2); timestamp = try PacketBytes.uint32(bytes, at: 4)
		difference = try PacketBytes.uint32(bytes, at: 8); window = try PacketBytes.uint32(bytes, at: 12)
		sequence = try PacketBytes.uint16(bytes, at: 16); acknowledgement = try PacketBytes.uint16(bytes, at: 18)
		var next = bytes[base + 1], cursor = 20, extensions = 0
		while next != 0 {
			extensions += 1
			guard extensions <= 8, cursor <= bytes.count - 2 else { throw NetworkFailure.invalid("µTP extension chain") }
			let kind = next, length = Int(bytes[base + cursor + 1]); next = bytes[base + cursor]; cursor += 2
			guard length <= bytes.count - cursor else { throw NetworkFailure.invalid("µTP extension length") }
			if kind == 1 {
				// Libtorrent emits compact bitmaps, including a single byte. Keep our output
				// padded to BEP 29's four-byte units, but accept its bounded wire format.
				guard selective.isEmpty, length > 0 else { throw NetworkFailure.invalid("µTP selective acknowledgement") }
				selective = bytes[(base + cursor)..<(base + cursor + length)]
			}
			cursor += length
		}
		payload = cursor < bytes.count ? bytes[(base + cursor)..<bytes.endIndex] : Data()
		guard type == .data ? !payload.isEmpty : payload.isEmpty else { throw NetworkFailure.invalid("µTP packet payload") }
	}
	func encoded() throws -> Data {
		guard selective.isEmpty || (selective.count >= 4 && selective.count <= 252 && selective.count % 4 == 0),
			type == .data ? !payload.isEmpty : payload.isEmpty else { throw NetworkFailure.invalid("µTP packet fields") }
		let headerLength = 20 + (selective.isEmpty ? 0 : 2 + selective.count)
		let totalLength = headerLength + payload.count
		guard totalLength <= 4096 else { throw NetworkFailure.limit("µTP datagram") }
		var bytes = Data(count: totalLength)
		bytes.withUnsafeMutableBytes { raw in
			let base = raw.baseAddress!
			base.storeBytes(of: type.rawValue << 4 | 1, toByteOffset: 0, as: UInt8.self)
			base.storeBytes(of: selective.isEmpty ? UInt8(0) : UInt8(1), toByteOffset: 1, as: UInt8.self)
			base.storeBytes(of: connection.bigEndian, toByteOffset: 2, as: UInt16.self)
			base.storeBytes(of: timestamp.bigEndian, toByteOffset: 4, as: UInt32.self)
			base.storeBytes(of: difference.bigEndian, toByteOffset: 8, as: UInt32.self)
			base.storeBytes(of: window.bigEndian, toByteOffset: 12, as: UInt32.self)
			base.storeBytes(of: sequence.bigEndian, toByteOffset: 16, as: UInt16.self)
			base.storeBytes(of: acknowledgement.bigEndian, toByteOffset: 18, as: UInt16.self)
			var offset = 20
			if !selective.isEmpty {
				base.storeBytes(of: UInt8(0), toByteOffset: offset, as: UInt8.self)
				base.storeBytes(of: UInt8(selective.count), toByteOffset: offset + 1, as: UInt8.self)
				offset += 2
				selective.withUnsafeBytes { source in
					if let sourceBase = source.baseAddress { base.advanced(by: offset).copyMemory(from: sourceBase, byteCount: source.count) }
				}
				offset += selective.count
			}
			if !payload.isEmpty {
				payload.withUnsafeBytes { source in
					if let sourceBase = source.baseAddress { base.advanced(by: offset).copyMemory(from: sourceBase, byteCount: source.count) }
				}
			}
		}
		return bytes
	}
}

func utpDistance(_ a: UInt16, _ b: UInt16) -> Int { Int(a &- b) }
func utpBefore(_ a: UInt16, _ b: UInt16) -> Bool { a != b && (a &- b) & 0x8000 != 0 }
func utpTimestamp(_ now: TimeInterval) -> UInt32 { UInt32(truncatingIfNeeded: UInt64(max(0, now) * 1_000_000)) }
