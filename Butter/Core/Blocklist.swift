import Foundation
import Darwin
import Compression
import zlib

struct IPAddress: Comparable, Hashable {
	let octets: [UInt8]
	init?(_ text: String) {
		let text = text.trimmingCharacters(in: .whitespaces)
		if text.contains(":") {
			var address = in6_addr()
			guard text.withCString({ inet_pton(AF_INET6, $0, &address) }) == 1 else { return nil }
			octets = withUnsafeBytes(of: address) { Array($0) }
		} else {
			let fields = text.split(separator: ".", omittingEmptySubsequences: false)
			guard fields.count == 4 else { return nil }
			let values = fields.compactMap { UInt8($0) }
			guard values.count == 4 else { return nil }; octets = values
		}
	}
	init(octets: [UInt8]) { self.octets = octets }
	static func < (lhs: Self, rhs: Self) -> Bool { lhs.octets.count != rhs.octets.count ? lhs.octets.count < rhs.octets.count : lhs.octets.lexicographicallyPrecedes(rhs.octets) }
	var text: String {
		if octets.count == 4 { return octets.map(String.init).joined(separator: ".") }
		var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
		_ = octets.withUnsafeBytes { inet_ntop(AF_INET6, $0.baseAddress, &buffer, socklen_t(buffer.count)) }
		return String(cString: buffer)
	}
	var successor: Self? {
		var next = octets
		for i in next.indices.reversed() { if next[i] < 255 { next[i] += 1; return Self(octets: next) }; next[i] = 0 }
		return nil
	}
}
struct IPRange: Codable, Equatable {
	var first: String; var last: String
}
struct BlocklistSource: Codable, Identifiable, Equatable {
	var id = UUID()
	var name: String
	var ranges: [IPRange]
}

private struct IPv6Value: Comparable {
	let high: UInt64
	let low: UInt64
	static func < (lhs: Self, rhs: Self) -> Bool {
		lhs.high != rhs.high ? lhs.high < rhs.high : lhs.low < rhs.low
	}
	var successor: Self? {
		if low < .max { return Self(high: high, low: low &+ 1) }
		if high < .max { return Self(high: high &+ 1, low: 0) }
		return nil
	}
	var text: String {
		var address = in6_addr()
		var hi = high.bigEndian
		var lo = low.bigEndian
		withUnsafeMutableBytes(of: &address) { dst in
			withUnsafeBytes(of: &hi) { dst.baseAddress!.copyMemory(from: $0.baseAddress!, byteCount: 8) }
			withUnsafeBytes(of: &lo) { dst.baseAddress!.advanced(by: 8).copyMemory(from: $0.baseAddress!, byteCount: 8) }
		}
		var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
		_ = withUnsafePointer(to: &address) { inet_ntop(AF_INET6, $0, &buffer, socklen_t(buffer.count)) }
		return String(cString: buffer)
	}
}

enum Blocklist {
	private static let maxDecompressedBytes = 256 * 1024 * 1024

	static func load(from url: URL) throws -> [IPRange] {
		let data = try Data(contentsOf: url, options: .mappedIfSafe)
		return try decode(data, name: url.lastPathComponent)
	}

	static func decode(_ data: Data, name: String = "blocklist") throws -> [IPRange] {
		let payload = try decompressIfNeeded(data)
		let ranges = try parseBytes(payload, strict: false)
		guard !ranges.isEmpty else {
			throw NSError(domain: "Butter.Blocklist", code: 2, userInfo: [NSLocalizedDescriptionKey: "No valid IP ranges found in \(name)."])
		}
		return ranges
	}

	static func parse(_ text: String, strict: Bool = true) throws -> [IPRange] {
		try parseBytes(Data(text.utf8), strict: strict)
	}

	static func merge(_ ranges: [IPRange]) -> [IPRange] {
		var v4: [(UInt32, UInt32)] = []
		var v6: [(IPv6Value, IPv6Value)] = []
		v4.reserveCapacity(ranges.count)
		for range in ranges {
			let firstBytes = Array(range.first.utf8)
			let lastBytes = Array(range.last.utf8)
			if let a = parseIPv4(firstBytes[...]), let b = parseIPv4(lastBytes[...]), a <= b {
				v4.append((a, b))
			} else if let a = parseIPv6(firstBytes[...]), let b = parseIPv6(lastBytes[...]), a <= b {
				v6.append((a, b))
			}
		}
		return mergeBinary(v4: &v4, v6: &v6)
	}

	static func export(_ ranges: [IPRange]) -> String {
		merge(ranges).map { "\($0.first)-\($0.last)" }.joined(separator: "\n") + "\n"
	}

	// MARK: - Fast Byte-Level Parsing & Merging

	private static func parseBytes(_ data: Data, strict: Bool) throws -> [IPRange] {
		var v4: [(UInt32, UInt32)] = []
		var v6: [(IPv6Value, IPv6Value)] = []
		var malformed: [Int] = []
		data.withUnsafeBytes { raw in
			guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
			let count = raw.count
			var pos = 0
			// Skip UTF-8 BOM if present.
			if count >= 3, base[0] == 0xEF, base[1] == 0xBB, base[2] == 0xBF { pos = 3 }
			var lineNumber = 0
			while pos < count {
				lineNumber += 1
				let lineStart = pos
				while pos < count, base[pos] != 0x0A && base[pos] != 0x0D { pos += 1 }
				let lineEnd = pos
				if pos < count {
					if base[pos] == 0x0D && pos + 1 < count && base[pos + 1] == 0x0A { pos += 2 }
					else { pos += 1 }
				}
				var start = lineStart
				var end = lineEnd
				while start < end, isASCIIWhitespace(base[start]) { start += 1 }
				while end > start, isASCIIWhitespace(base[end - 1]) { end -= 1 }
				if start == end || base[start] == 0x23 /* # */ || base[start] == 0x3B /* ; */ { continue }
				let slice = UnsafeBufferPointer(start: base.advanced(by: start), count: end - start)
				switch parseLine(slice) {
				case .v4(let a, let b): v4.append((a, b))
				case .v6(let a, let b): v6.append((a, b))
				case .invalid:
					if strict && malformed.count < 12 { malformed.append(lineNumber) }
				}
			}
		}
		if strict && !malformed.isEmpty {
			throw NSError(domain: "Butter.Blocklist", code: 1, userInfo: [NSLocalizedDescriptionKey: "Malformed blocklist input on lines \(malformed.prefix(12).map(String.init).joined(separator: ", ")). No changes were applied."])
		}
		return mergeBinary(v4: &v4, v6: &v6)
	}

	private enum ParsedLine {
		case v4(UInt32, UInt32)
		case v6(IPv6Value, IPv6Value)
		case invalid
	}

	private static func parseLine(_ line: UnsafeBufferPointer<UInt8>) -> ParsedLine {
		// 1. Try range parsed from the rightmost '-' (covers plain "a-b" and PeerGuardian "label:a-b" even when label has '-', ',', '/', ':').
		if let dash = lastIndex(of: 0x2D /* - */, in: line) {
			let right = trimmed(line, from: dash + 1, to: line.count)
			if let lastV4 = parseIPv4(right) {
				let left = trimmed(line, from: 0, to: dash)
				if let firstV4 = parseIPv4(left) {
					return firstV4 <= lastV4 ? .v4(firstV4, lastV4) : .invalid
				}
				if let colon = lastIndex(of: 0x3A /* : */, in: left) {
					let candidate = trimmed(left, from: colon + 1, to: left.count)
					if let firstV4 = parseIPv4(candidate) {
						return firstV4 <= lastV4 ? .v4(firstV4, lastV4) : .invalid
					}
				}
			} else if let lastV6 = parseIPv6(right) {
				let left = trimmed(line, from: 0, to: dash)
				if let firstV6 = parseIPv6(left) {
					return firstV6 <= lastV6 ? .v6(firstV6, lastV6) : .invalid
				}
				if let firstV6 = parseTrailingIPv6AfterColon(left) {
					return firstV6 <= lastV6 ? .v6(firstV6, lastV6) : .invalid
				}
			}
		}

		// 2. Try eMule format: "start - end , access , description".
		if let comma = firstIndex(of: 0x2C /* , */, in: line) {
			let prefix = trimmed(line, from: 0, to: comma)
			if let dash = lastIndex(of: 0x2D /* - */, in: prefix) {
				let left = trimmed(prefix, from: 0, to: dash)
				let right = trimmed(prefix, from: dash + 1, to: prefix.count)
				if let firstV4 = parseIPv4(left), let lastV4 = parseIPv4(right) {
					return firstV4 <= lastV4 ? .v4(firstV4, lastV4) : .invalid
				}
				if let firstV6 = parseIPv6(left), let lastV6 = parseIPv6(right) {
					return firstV6 <= lastV6 ? .v6(firstV6, lastV6) : .invalid
				}
			}
		}

		// 3. Try CIDR: "ip/prefix".
		if let slash = firstIndex(of: 0x2F /* / */, in: line) {
			let left = trimmed(line, from: 0, to: slash)
			let right = trimmed(line, from: slash + 1, to: line.count)
			if let prefixLen = parsePrefixLength(right) {
				if let ip = parseIPv4(left), prefixLen <= 32 {
					let mask: UInt32 = prefixLen == 0 ? 0 : (~UInt32(0) << (32 - prefixLen))
					return .v4(ip & mask, ip | ~mask)
				}
				if let ip = parseIPv6(left), prefixLen <= 128 {
					let (low, high) = applyIPv6Mask(ip, prefix: prefixLen)
					return .v6(low, high)
				}
			}
			return .invalid
		}

		// 4. Try single IP address.
		if let ip = parseIPv4(line) { return .v4(ip, ip) }
		if let ip = parseIPv6(line) { return .v6(ip, ip) }
		return .invalid
	}

	private static func parseTrailingIPv6AfterColon(_ left: UnsafeBufferPointer<UInt8>) -> IPv6Value? {
		// Find the start of the trailing run of IPv6-valid characters [0-9a-fA-F:.].
		var runStart = left.count
		while runStart > 0 && isIPv6Byte(left[runStart - 1]) { runStart -= 1 }
		// Scan ':' positions within [runStart..<left.count] from left to right so the longest valid IPv6 wins.
		// If runStart > 0 and left[runStart - 1] == ':', start right at runStart first; otherwise try after each ':'.
		if runStart > 0 && left[runStart - 1] == 0x3A {
			let candidate = trimmed(left, from: runStart, to: left.count)
			if let ip = parseIPv6(candidate) { return ip }
		}
		var i = runStart
		while i < left.count {
			if left[i] == 0x3A /* : */ {
				let candidate = trimmed(left, from: i + 1, to: left.count)
				if let ip = parseIPv6(candidate) { return ip }
			}
			i += 1
		}
		return nil
	}

	private static func mergeBinary(v4: inout [(UInt32, UInt32)], v6: inout [(IPv6Value, IPv6Value)]) -> [IPRange] {
		var result: [IPRange] = []
		if !v4.isEmpty {
			v4.sort { $0.0 < $1.0 }
			var mergedCount = 0
			for range in v4 {
				if mergedCount > 0 {
					let prev = v4[mergedCount - 1]
					if range.0 <= prev.1 || (prev.1 < .max && range.0 == prev.1 &+ 1) {
						if range.1 > prev.1 { v4[mergedCount - 1].1 = range.1 }
						continue
					}
				}
				v4[mergedCount] = range
				mergedCount += 1
			}
			result.reserveCapacity(mergedCount + v6.count)
			for i in 0..<mergedCount {
				result.append(IPRange(first: formatIPv4(v4[i].0), last: formatIPv4(v4[i].1)))
			}
		}
		if !v6.isEmpty {
			v6.sort { $0.0 < $1.0 }
			var mergedCount = 0
			for range in v6 {
				if mergedCount > 0 {
					let prev = v6[mergedCount - 1]
					if range.0 <= (prev.1.successor ?? prev.1) {
						if range.1 > prev.1 { v6[mergedCount - 1].1 = range.1 }
						continue
					}
				}
				v6[mergedCount] = range
				mergedCount += 1
			}
			result.reserveCapacity(result.count + mergedCount)
			for i in 0..<mergedCount {
				result.append(IPRange(first: v6[i].0.text, last: v6[i].1.text))
			}
		}
		return result
	}

	private static func formatIPv4(_ value: UInt32) -> String {
		"\((value >> 24) & 0xFF).\((value >> 16) & 0xFF).\((value >> 8) & 0xFF).\(value & 0xFF)"
	}

	private static func parseIPv4<C: RandomAccessCollection>(_ bytes: C) -> UInt32? where C.Element == UInt8, C.Index == Int {
		guard !bytes.isEmpty else { return nil }
		var result: UInt32 = 0
		var octet: UInt32 = 0
		var digits = 0
		var dots = 0
		for byte in bytes {
			if byte >= 0x30 && byte <= 0x39 {
				octet = octet * 10 + UInt32(byte - 0x30)
				digits += 1
				if octet > 255 || digits > 3 { return nil }
			} else if byte == 0x2E /* . */ {
				if digits == 0 || dots == 3 { return nil }
				result = (result << 8) | octet
				octet = 0; digits = 0; dots += 1
			} else {
				return nil
			}
		}
		guard dots == 3 && digits > 0 else { return nil }
		return (result << 8) | octet
	}

	private static func parseIPv6<C: RandomAccessCollection>(_ bytes: C) -> IPv6Value? where C.Element == UInt8, C.Index == Int {
		let count = bytes.count
		guard count >= 2, count < Int(INET6_ADDRSTRLEN) else { return nil }
		var hasColon = false
		var buf = [CChar](repeating: 0, count: count + 1)
		var idx = 0
		for byte in bytes {
			if byte == 0x3A { hasColon = true }
			else if !isIPv6Byte(byte) { return nil }
			buf[idx] = CChar(bitPattern: byte)
			idx += 1
		}
		guard hasColon else { return nil }
		var address = in6_addr()
		guard inet_pton(AF_INET6, buf, &address) == 1 else { return nil }
		return withUnsafeBytes(of: &address) { raw in
			var hi: UInt64 = 0, lo: UInt64 = 0
			withUnsafeMutableBytes(of: &hi) { $0.baseAddress!.copyMemory(from: raw.baseAddress!, byteCount: 8) }
			withUnsafeMutableBytes(of: &lo) { $0.baseAddress!.copyMemory(from: raw.baseAddress!.advanced(by: 8), byteCount: 8) }
			return IPv6Value(high: UInt64(bigEndian: hi), low: UInt64(bigEndian: lo))
		}
	}

	private static func parsePrefixLength(_ bytes: UnsafeBufferPointer<UInt8>) -> Int? {
		guard !bytes.isEmpty, bytes.count <= 3 else { return nil }
		var value = 0
		for byte in bytes {
			guard byte >= 0x30 && byte <= 0x39 else { return nil }
			value = value * 10 + Int(byte - 0x30)
		}
		return value
	}

	private static func applyIPv6Mask(_ ip: IPv6Value, prefix: Int) -> (IPv6Value, IPv6Value) {
		let hiBits = min(64, prefix)
		let loBits = max(0, prefix - 64)
		let hiMask: UInt64 = hiBits == 0 ? 0 : (~UInt64(0) << (64 - hiBits))
		let loMask: UInt64 = loBits == 0 ? 0 : (~UInt64(0) << (64 - loBits))
		return (IPv6Value(high: ip.high & hiMask, low: ip.low & loMask),
			IPv6Value(high: ip.high | ~hiMask, low: ip.low | ~loMask))
	}

	private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
		byte == 0x20 || byte == 0x09 || byte == 0x0D || byte == 0x0A
	}

	private static func isIPv6Byte(_ byte: UInt8) -> Bool {
		(byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x46) || (byte >= 0x61 && byte <= 0x66) || byte == 0x3A || byte == 0x2E
	}

	private static func firstIndex(of target: UInt8, in slice: UnsafeBufferPointer<UInt8>) -> Int? {
		for i in 0..<slice.count where slice[i] == target { return i }
		return nil
	}

	private static func lastIndex(of target: UInt8, in slice: UnsafeBufferPointer<UInt8>) -> Int? {
		var i = slice.count - 1
		while i >= 0 {
			if slice[i] == target { return i }
			i -= 1
		}
		return nil
	}

	private static func trimmed(_ slice: UnsafeBufferPointer<UInt8>, from start: Int, to end: Int) -> UnsafeBufferPointer<UInt8> {
		var s = start, e = end
		while s < e && isASCIIWhitespace(slice[s]) { s += 1 }
		while e > s && isASCIIWhitespace(slice[e - 1]) { e -= 1 }
		return UnsafeBufferPointer(start: slice.baseAddress?.advanced(by: s), count: e - s)
	}

	// MARK: - Decompression (gzip, zip, xz, zlib)

	private static func decompressIfNeeded(_ data: Data) throws -> Data {
		guard data.count >= 2 else { return data }
		let b0 = data[data.startIndex]
		let b1 = data[data.startIndex + 1]
		// Gzip: 1F 8B
		if b0 == 0x1F && b1 == 0x8B {
			return try decompressGzip(data)
		}
		// ZIP: 50 4B 03 04
		if data.count >= 4, b0 == 0x50, b1 == 0x4B, data[data.startIndex + 2] == 0x03, data[data.startIndex + 3] == 0x04 {
			return try decompressZip(data)
		}
		// XZ: FD 37 7A 58 5A 00
		if data.count >= 6, b0 == 0xFD, b1 == 0x37, data[data.startIndex + 2] == 0x7A, data[data.startIndex + 3] == 0x58, data[data.startIndex + 4] == 0x5A, data[data.startIndex + 5] == 0x00 {
			return try decompressStream(data, algorithm: COMPRESSION_LZMA)
		}
		// Bzip2: 42 5A 68 ("BZh")
		if data.count >= 3, b0 == 0x42, b1 == 0x5A, data[data.startIndex + 2] == 0x68 {
			throw NSError(domain: "Butter.Blocklist", code: 3, userInfo: [NSLocalizedDescriptionKey: "Bzip2 (.bz2) blocklists are not supported. Use plain text, .gz, .zip, or .xz."])
		}
		return data
	}

	private static func decompressGzip(_ data: Data) throws -> Data {
		var output = Data()
		try data.withUnsafeBytes { raw in
			guard let base = raw.bindMemory(to: Bytef.self).baseAddress else { return }
			let total = raw.count
			var pos = 0
			let chunkSize = 65_536
			let buffer = UnsafeMutablePointer<Bytef>.allocate(capacity: chunkSize)
			defer { buffer.deallocate() }
			while pos < total {
				guard total - pos >= 18, base[pos] == 0x1F, base[pos + 1] == 0x8B else {
					throw NSError(domain: "Butter.Blocklist", code: 4, userInfo: [NSLocalizedDescriptionKey: "Invalid gzip blocklist header."])
				}
				var stream = z_stream()
				stream.next_in = UnsafeMutablePointer(mutating: base.advanced(by: pos))
				stream.avail_in = uInt(min(total - pos, Int(uInt.max)))
				guard inflateInit2_(&stream, MAX_WBITS + 32, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
					throw NSError(domain: "Butter.Blocklist", code: 4, userInfo: [NSLocalizedDescriptionKey: "Could not initialise gzip decompressor."])
				}
				defer { inflateEnd(&stream) }
				var remaining = total - pos - Int(stream.avail_in)
				var nextOffset = pos + Int(stream.avail_in)
				while true {
					if stream.avail_in == 0 && remaining > 0 {
						let feed = min(remaining, Int(uInt.max))
						stream.next_in = UnsafeMutablePointer(mutating: base.advanced(by: nextOffset))
						stream.avail_in = uInt(feed)
						nextOffset += feed
						remaining -= feed
					}
					stream.next_out = buffer
					stream.avail_out = uInt(chunkSize)
					let status = inflate(&stream, Z_NO_FLUSH)
					let produced = chunkSize - Int(stream.avail_out)
					if produced > 0 {
						guard output.count + produced <= maxDecompressedBytes else {
							throw NSError(domain: "Butter.Blocklist", code: 6, userInfo: [NSLocalizedDescriptionKey: "Blocklist exceeds maximum supported size."])
						}
						output.append(buffer, count: produced)
					}
					if status == Z_STREAM_END {
						pos = nextOffset - Int(stream.avail_in)
						break
					}
					if status != Z_OK {
						throw NSError(domain: "Butter.Blocklist", code: 4, userInfo: [NSLocalizedDescriptionKey: "Corrupt gzip blocklist data."])
					}
				}
			}
		}
		return output
	}

	private static func decompressZip(_ data: Data) throws -> Data {
		var output = Data()
		try data.withUnsafeBytes { raw in
			guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
			let total = raw.count
			func u16(_ offset: Int) -> Int { Int(base[offset]) | (Int(base[offset + 1]) << 8) }
			func u32(_ offset: Int) -> Int {
				Int(base[offset]) | (Int(base[offset + 1]) << 8) | (Int(base[offset + 2]) << 16) | (Int(base[offset + 3]) << 24)
			}
			// Locate End of Central Directory (PK\x05\x06) scanning backwards from the end.
			let minEOCD = max(0, total - 65557)
			var eocd = -1
			var pos = total - 22
			while pos >= minEOCD {
				if base[pos] == 0x50 && base[pos + 1] == 0x4B && base[pos + 2] == 0x05 && base[pos + 3] == 0x06 {
					eocd = pos; break
				}
				pos -= 1
			}
			guard eocd >= 0 else {
				throw NSError(domain: "Butter.Blocklist", code: 5, userInfo: [NSLocalizedDescriptionKey: "Invalid ZIP blocklist archive."])
			}
			let entryCount = u16(eocd + 10)
			let cdOffset = u32(eocd + 16)
			var cursor = cdOffset
			for _ in 0..<entryCount {
				guard cursor + 46 <= total,
					base[cursor] == 0x50, base[cursor + 1] == 0x4B, base[cursor + 2] == 0x01, base[cursor + 3] == 0x02 else {
					throw NSError(domain: "Butter.Blocklist", code: 5, userInfo: [NSLocalizedDescriptionKey: "Corrupt ZIP central directory."])
				}
				let method = u16(cursor + 10)
				let compressedSize = u32(cursor + 20)
				let nameLength = u16(cursor + 28)
				let extraLength = u16(cursor + 30)
				let commentLength = u16(cursor + 32)
				let localOffset = u32(cursor + 42)
				guard cursor + 46 + nameLength + extraLength + commentLength <= total else {
					throw NSError(domain: "Butter.Blocklist", code: 5, userInfo: [NSLocalizedDescriptionKey: "Truncated ZIP entry metadata."])
				}
				let nameBytes = UnsafeBufferPointer(start: base.advanced(by: cursor + 46), count: nameLength)
				let name = String(decoding: nameBytes, as: UTF8.self)
				cursor += 46 + nameLength + extraLength + commentLength
				let lastComponent = name.split(separator: "/").last.map(String.init) ?? name
				if name.hasSuffix("/") || name.hasPrefix("__MACOSX/") || lastComponent == ".DS_Store" || lastComponent.hasPrefix("._") {
					continue
				}
				guard localOffset + 30 <= total,
					base[localOffset] == 0x50, base[localOffset + 1] == 0x4B, base[localOffset + 2] == 0x03, base[localOffset + 3] == 0x04 else {
					throw NSError(domain: "Butter.Blocklist", code: 5, userInfo: [NSLocalizedDescriptionKey: "Corrupt ZIP local header."])
				}
				let localNameLen = u16(localOffset + 26)
				let localExtraLen = u16(localOffset + 28)
				let payloadStart = localOffset + 30 + localNameLen + localExtraLen
				guard payloadStart + compressedSize <= total else {
					throw NSError(domain: "Butter.Blocklist", code: 5, userInfo: [NSLocalizedDescriptionKey: "Truncated ZIP entry payload."])
				}
				if !output.isEmpty { output.append(0x0A) }
				if method == 0 {
					guard output.count + compressedSize <= maxDecompressedBytes else {
						throw NSError(domain: "Butter.Blocklist", code: 6, userInfo: [NSLocalizedDescriptionKey: "Blocklist exceeds maximum supported size."])
					}
					output.append(base.advanced(by: payloadStart), count: compressedSize)
				} else if method == 8 {
					_ = try decompressRawStream(src: base.advanced(by: payloadStart), srcCount: compressedSize, algorithm: COMPRESSION_ZLIB, into: &output)
				} else {
					throw NSError(domain: "Butter.Blocklist", code: 5, userInfo: [NSLocalizedDescriptionKey: "Unsupported ZIP compression method (\(method))."])
				}
			}
		}
		return output
	}

	private static func decompressStream(_ data: Data, algorithm: compression_algorithm) throws -> Data {
		var output = Data()
		try data.withUnsafeBytes { raw in
			guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
			_ = try decompressRawStream(src: base, srcCount: raw.count, algorithm: algorithm, into: &output)
		}
		return output
	}

	private static func decompressRawStream(src: UnsafePointer<UInt8>, srcCount: Int, algorithm: compression_algorithm, into output: inout Data) throws -> Int {
		let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
		defer { stream.deallocate() }
		guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, algorithm) == COMPRESSION_STATUS_OK else {
			throw NSError(domain: "Butter.Blocklist", code: 4, userInfo: [NSLocalizedDescriptionKey: "Could not initialise blocklist decompressor."])
		}
		defer { compression_stream_destroy(stream) }
		stream.pointee.src_ptr = src
		stream.pointee.src_size = srcCount
		let chunkSize = 65_536
		let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
		defer { buffer.deallocate() }
		while true {
			stream.pointee.dst_ptr = buffer
			stream.pointee.dst_size = chunkSize
			let status = compression_stream_process(stream, 0)
			let produced = chunkSize - stream.pointee.dst_size
			if produced > 0 {
				guard output.count + produced <= maxDecompressedBytes else {
					throw NSError(domain: "Butter.Blocklist", code: 6, userInfo: [NSLocalizedDescriptionKey: "Blocklist exceeds maximum supported size."])
				}
				output.append(buffer, count: produced)
			}
			if status == COMPRESSION_STATUS_END {
				return srcCount - stream.pointee.src_size
			}
			if status != COMPRESSION_STATUS_OK {
				throw NSError(domain: "Butter.Blocklist", code: 4, userInfo: [NSLocalizedDescriptionKey: "Corrupt compressed blocklist data."])
			}
		}
	}
}
