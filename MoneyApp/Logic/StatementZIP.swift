import Foundation
import Compression

/// Read-only, bounded ZIP container for XLSX. No filesystem extraction.
struct StatementZIP {
    enum Invalid: Error { case archive }
    private struct Entry {
        let method: Int
        let flags: Int
        let crc: UInt32
        let compressed: Int
        let size: Int
        let offset: Int
    }
    static let maximumExpandedBytes = 16 * 1024 * 1024
    private let bytes: [UInt8]
    private let entries: [String: Entry]
    private let directoryStart: Int

    init(_ data: Data) throws {
        guard data.count >= 22, data.count <= OFXImporter.maximumBytes else { throw Invalid.archive }
        let b = Array(data)
        func u16(_ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
        func u32(_ i: Int) -> Int { u16(i) | u16(i + 2) << 16 }
        let lower = max(0, b.count - 65_557)
        guard let end = stride(from: b.count - 22, through: lower, by: -1).first(where: {
            u32($0) == 0x06054b50 && $0 + 22 + u16($0 + 20) == b.count
        }), u16(end + 4) == 0, u16(end + 6) == 0,
              u16(end + 8) == u16(end + 10) else { throw Invalid.archive }
        let count = u16(end + 10), size = u32(end + 12), start = u32(end + 16)
        guard (1...256).contains(count), start <= end, size == end - start else { throw Invalid.archive }
        var index = start
        var total = 0
        var result: [String: Entry] = [:]
        for _ in 0..<count {
            guard index <= end - 46, u32(index) == 0x02014b50 else { throw Invalid.archive }
            let flags = u16(index + 8), method = u16(index + 10)
            let crc = UInt32(u32(index + 16)), compressed = u32(index + 20), expanded = u32(index + 24)
            let nameLength = u16(index + 28), extra = u16(index + 30), comment = u16(index + 32)
            let offset = u32(index + 42), next = index + 46 + nameLength + extra + comment
            guard next <= end, nameLength > 0, u16(index + 34) == 0,
                  flags & ~0x080e == 0, [0, 8].contains(method),
                  expanded <= Self.maximumExpandedBytes - total, offset <= start - 30,
                  compressed <= start - offset - 30 else { throw Invalid.archive }
            let nameBytes = b[(index + 46)..<(index + 46 + nameLength)]
            guard let name = String(bytes: nameBytes, encoding: .utf8),
                  !name.hasPrefix("/"), !name.contains("\\"), !name.contains("\0"),
                  !name.split(separator: "/", omittingEmptySubsequences: false).contains(where: {
                      $0 == ".." || $0 == "." || $0.isEmpty
                  }), result[name] == nil else { throw Invalid.archive }
            result[name] = Entry(method: method, flags: flags, crc: crc, compressed: compressed, size: expanded, offset: offset)
            total += expanded
            index = next
        }
        guard index == end else { throw Invalid.archive }

        // Validate every local record, including unused package parts.
        // A central-directory entry may not point into another entry's
        // header, compressed bytes or data descriptor.
        var ranges: [Range<Int>] = []
        for (name, entry) in result {
            try Task.checkCancellation()
            let local = entry.offset
            guard u32(local) == 0x04034b50,
                  u16(local + 6) == entry.flags,
                  u16(local + 8) == entry.method else { throw Invalid.archive }
            let localNameLength = u16(local + 26)
            let localNameEnd = local + 30 + localNameLength
            let payloadStart = localNameEnd + u16(local + 28)
            guard localNameEnd <= start, payloadStart <= start,
                  entry.compressed <= start - payloadStart,
                  String(bytes: b[(local + 30)..<localNameEnd], encoding: .utf8) == name else { throw Invalid.archive }
            let localCRC = u32(local + 14)
            let localCompressed = u32(local + 18)
            let localExpanded = u32(local + 22)
            var recordEnd = payloadStart + entry.compressed
            if entry.flags & 8 == 0 {
                guard localCRC == Int(entry.crc), localCompressed == entry.compressed,
                      localExpanded == entry.size else { throw Invalid.archive }
            } else {
                // Streaming ZIP writers can leave zero placeholders in the
                // local header and write a 12/16-byte descriptor after data.
                guard (localCRC == 0 || localCRC == Int(entry.crc)),
                      (localCompressed == 0 || localCompressed == entry.compressed),
                      (localExpanded == 0 || localExpanded == entry.size),
                      recordEnd <= start - 12 else { throw Invalid.archive }
                let unsignedMatches = u32(recordEnd) == Int(entry.crc) &&
                    u32(recordEnd + 4) == entry.compressed && u32(recordEnd + 8) == entry.size
                let signedMatches = recordEnd <= start - 16 && u32(recordEnd) == 0x08074b50 &&
                    u32(recordEnd + 4) == Int(entry.crc) && u32(recordEnd + 8) == entry.compressed &&
                    u32(recordEnd + 12) == entry.size
                guard unsignedMatches != signedMatches else { throw Invalid.archive }
                recordEnd += signedMatches ? 16 : 12
            }
            if entry.method == 0, entry.compressed != entry.size { throw Invalid.archive }
            ranges.append(local..<recordEnd)
        }
        ranges.sort { $0.lowerBound < $1.lowerBound }
        for (previous, next) in zip(ranges, ranges.dropFirst()) {
            guard previous.upperBound <= next.lowerBound else { throw Invalid.archive }
        }
        bytes = b
        entries = result
        directoryStart = start
    }

    var names: Set<String> { Set(entries.keys) }

    func read(_ name: String) throws -> Data {
        guard let entry = entries[name] else { throw Invalid.archive }
        let i = entry.offset
        func u16(_ p: Int) -> Int { Int(bytes[p]) | Int(bytes[p + 1]) << 8 }
        func u32(_ p: Int) -> Int { u16(p) | u16(p + 2) << 16 }
        guard u32(i) == 0x04034b50, u16(i + 6) == entry.flags, u16(i + 8) == entry.method else { throw Invalid.archive }
        let nameLength = u16(i + 26), start = i + 30 + nameLength + u16(i + 28)
        guard start <= directoryStart, entry.compressed <= directoryStart - start,
              String(bytes: bytes[(i + 30)..<(i + 30 + nameLength)], encoding: .utf8) == name else { throw Invalid.archive }
        if entry.flags & 8 == 0 {
            guard u32(i + 14) == Int(entry.crc), u32(i + 18) == entry.compressed,
                  u32(i + 22) == entry.size else { throw Invalid.archive }
        }
        let source = Array(bytes[start..<(start + entry.compressed)])
        let output: [UInt8]
        if entry.method == 0 {
            guard entry.compressed == entry.size else { throw Invalid.archive }
            output = source
        } else {
            guard !source.isEmpty else { throw Invalid.archive }
            // One extra byte detects declared-size truncation.
            let capacity = entry.size + 1
            var destination = [UInt8](repeating: 0, count: capacity)
            let written = destination.withUnsafeMutableBufferPointer { dst in
                source.withUnsafeBufferPointer { src in
                    compression_decode_buffer(dst.baseAddress!, capacity, src.baseAddress!, source.count, nil, COMPRESSION_ZLIB)
                }
            }
            guard written == entry.size, written > 0 else { throw Invalid.archive }
            output = Array(destination.prefix(written))
        }
        guard Self.checksum(output) == entry.crc else { throw Invalid.archive }
        return Data(output)
    }

    static func checksum(_ bytes: [UInt8]) -> UInt32 {
        let table: [UInt32] = (0..<256).map { index in
            var value = UInt32(index)
            for _ in 0..<8 { value = value & 1 == 1 ? (value >> 1) ^ 0xedb88320 : value >> 1 }
            return value
        }
        var crc = UInt32.max
        for byte in bytes { crc = (crc >> 8) ^ table[Int((crc ^ UInt32(byte)) & 0xff)] }
        return crc ^ UInt32.max
    }
}
