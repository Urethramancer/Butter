import Foundation

package struct RingBuffer<Element> {
	private var storage: [Element?] = []
	private var head = 0
	package private(set) var count = 0
	package var isEmpty: Bool { count == 0 }
	package init(minimumCapacity: Int = 0) {
		if minimumCapacity > 0 {
			var capacity = 1
			while capacity < minimumCapacity { capacity <<= 1 }
			storage = Array(repeating: nil, count: capacity)
		}
	}
	package subscript(offset: Int) -> Element {
		precondition(offset >= 0 && offset < count, "RingBuffer index out of range")
		return storage[(head + offset) & (storage.count - 1)]!
	}
	package mutating func append(_ element: Element) {
		if count == storage.count { grow() }
		storage[(head + count) & (storage.count - 1)] = element
		count += 1
	}
	package mutating func append<S: Sequence>(contentsOf elements: S) where S.Element == Element {
		for element in elements { append(element) }
	}
	package mutating func popFirst() -> Element? {
		guard count > 0 else { return nil }
		let element = storage[head]!
		storage[head] = nil
		head = (head + 1) & (storage.count - 1)
		count -= 1
		if count == 0 { head = 0 }
		return element
	}
	package mutating func popLast() -> Element? {
		guard count > 0 else { return nil }
		let tail = (head + count - 1) & (storage.count - 1)
		let element = storage[tail]!
		storage[tail] = nil
		count -= 1
		if count == 0 { head = 0 }
		return element
	}
	package mutating func removeFirst(where predicate: (Element) -> Bool) -> Element? {
		let mask = storage.count - 1
		for offset in 0..<count {
			let index = (head + offset) & mask
			let element = storage[index]!
			if predicate(element) {
				if offset == 0 { return popFirst() }
				for shift in offset..<(count - 1) {
					storage[(head + shift) & mask] = storage[(head + shift + 1) & mask]
				}
				storage[(head + count - 1) & mask] = nil
				count -= 1
				return element
			}
		}
		return nil
	}
	package mutating func removeAll(keepingCapacity: Bool = false) {
		if keepingCapacity {
			let mask = storage.count - 1
			for offset in 0..<count { storage[(head + offset) & mask] = nil }
		} else {
			storage.removeAll(keepingCapacity: false)
		}
		head = 0
		count = 0
	}
	package func elements() -> [Element] {
		guard count > 0 else { return [] }
		var result: [Element] = []
		result.reserveCapacity(count)
		let mask = storage.count - 1
		for offset in 0..<count { result.append(storage[(head + offset) & mask]!) }
		return result
	}
	private mutating func grow() {
		let newCapacity = max(8, storage.count << 1)
		var next = Array<Element?>(repeating: nil, count: newCapacity)
		if count > 0 {
			let mask = storage.count - 1
			for offset in 0..<count { next[offset] = storage[(head + offset) & mask] }
		}
		storage = next
		head = 0
	}
}

extension RingBuffer: Sendable where Element: Sendable {}
