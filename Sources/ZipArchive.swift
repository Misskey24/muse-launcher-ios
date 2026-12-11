import Compression
import Foundation

/// Minimal ZIP support with no third-party dependency, just enough for
/// .musespace.zip bundles and multi-file feed packages.
///
/// Writing uses the stored (uncompressed) method, which every unzip
/// tool reads. Reading accepts stored and deflate entries (the method
/// desktop/Android tools produce), inflating through Apple's
/// Compression framework. All sizes are bounded by the caller.
enum ZipArchive {
    struct Entry {
        var path: String
        var data: Data
    }

    // MARK: Writing (stored)

    static func makeStoredZip(entries: [(path: String, data: Data)]) -> Data? {
        guard entries.count <= 1000 else { return nil }
        var out = Data()
        var central = Data()
        // Fixed DOS date/time (2026-01-01) keeps bundles deterministic.
        let dosTime: UInt16 = 0
        let dosDate: UInt16 = UInt16(((2026 - 1980) << 9) | (1 << 5) | 1)

        for entry in entries {
            let nameBytes = [UInt8](entry.path.utf8)
            guard !nameBytes.isEmpty, nameBytes.count <= 512,
                  entry.data.count <= 512 * 1024 * 1024 else {
                return nil
            }
            let crc = crc32(entry.data)
            let size = UInt32(entry.data.count)
            let localOffset = UInt32(out.count)

            appendUInt32(&out, 0x0403_4B50) // local file header
            appendUInt16(&out, 20)          // version needed
            appendUInt16(&out, 0x0800)      // UTF-8 filename flag
            appendUInt16(&out, 0)           // stored
            appendUInt16(&out, dosTime)
            appendUInt16(&out, dosDate)
            appendUInt32(&out, crc)
            appendUInt32(&out, size)
            appendUInt32(&out, size)
            appendUInt16(&out, UInt16(nameBytes.count))
            appendUInt16(&out, 0)           // extra length
            out.append(contentsOf: nameBytes)
            out.append(entry.data)

            appendUInt32(&central, 0x0201_4B50) // central directory
            appendUInt16(&central, 20)          // version made by
            appendUInt16(&central, 20)          // version needed
            appendUInt16(&central, 0x0800)
            appendUInt16(&central, 0)
            appendUInt16(&central, dosTime)
            appendUInt16(&central, dosDate)
            appendUInt32(&central, crc)
            appendUInt32(&central, size)
            appendUInt32(&central, size)
            appendUInt16(&central, UInt16(nameBytes.count))
            appendUInt16(&central, 0) // extra
            appendUInt16(&central, 0) // comment
            appendUInt16(&central, 0) // disk number
            appendUInt16(&central, 0) // internal attributes
            appendUInt32(&central, 0) // external attributes
            appendUInt32(&central, localOffset)
            central.append(contentsOf: nameBytes)
        }

        let centralOffset = UInt32(out.count)
        out.append(central)
        appendUInt32(&out, 0x0605_4B50) // end of central directory
        appendUInt16(&out, 0)
        appendUInt16(&out, 0)
        appendUInt16(&out, UInt16(entries.count))
        appendUInt16(&out, UInt16(entries.count))
        appendUInt32(&out, UInt32(central.count))
        appendUInt32(&out, centralOffset)
        appendUInt16(&out, 0) // comment length
        return out
    }

    // MARK: Reading (stored + deflate)

    /// Parses the central directory and extracts every regular file.
    /// Returns nil on any structural problem; callers enforce their
    /// own count/size/path safety limits on the result.
    static func read(data: Data) -> [Entry]? {
        guard data.count >= 22, data.count <= 1100 * 1024 * 1024 else { return nil }
        let bytes = [UInt8](data)

        // Locate the end-of-central-directory record (scan the tail,
        // allowing a trailing comment of up to 64KB).
        var eocdOffset: Int?
        let tailStart = max(0, bytes.count - 22 - 65536)
        var cursor = bytes.count - 22
        while cursor >= tailStart {
            if readUInt32(bytes, cursor) == 0x0605_4B50 {
                eocdOffset = cursor
                break
            }
            cursor -= 1
        }
        guard let eocd = eocdOffset,
              let entryCount = readUInt16(bytes, eocd + 10),
              let centralSize = readUInt32(bytes, eocd + 12),
              let centralOffset = readUInt32(bytes, eocd + 16),
              entryCount <= 2000,
              Int(centralOffset) + Int(centralSize) <= bytes.count else {
            return nil
        }

        var result: [Entry] = []
        var offset = Int(centralOffset)
        for _ in 0..<Int(entryCount) {
            guard offset + 46 <= bytes.count,
                  readUInt32(bytes, offset) == 0x0201_4B50,
                  let method = readUInt16(bytes, offset + 10),
                  let compressedSize = readUInt32(bytes, offset + 20),
                  let uncompressedSize = readUInt32(bytes, offset + 24),
                  let nameLength = readUInt16(bytes, offset + 28),
                  let extraLength = readUInt16(bytes, offset + 30),
                  let commentLength = readUInt16(bytes, offset + 32),
                  let localOffset = readUInt32(bytes, offset + 42) else {
                return nil
            }
            let nameStart = offset + 46
            let nameEnd = nameStart + Int(nameLength)
            guard nameEnd + Int(extraLength) + Int(commentLength) <= bytes.count else {
                return nil
            }
            let name = String(
                bytes: bytes[nameStart..<nameEnd],
                encoding: .utf8
            ) ?? ""
            offset = nameEnd + Int(extraLength) + Int(commentLength)

            // Skip directories and metadata noise.
            if name.isEmpty || name.hasSuffix("/") || name.hasPrefix("__MACOSX/") {
                continue
            }
            guard uncompressedSize <= 512 * 1024 * 1024 else { return nil }

            // Resolve the data range through the local header (its
            // name/extra lengths may differ from the central record).
            let local = Int(localOffset)
            guard local + 30 <= bytes.count,
                  readUInt32(bytes, local) == 0x0403_4B50,
                  let localNameLength = readUInt16(bytes, local + 26),
                  let localExtraLength = readUInt16(bytes, local + 28) else {
                return nil
            }
            let dataStart = local + 30 + Int(localNameLength) + Int(localExtraLength)
            let dataEnd = dataStart + Int(compressedSize)
            guard dataStart >= 0, dataEnd <= bytes.count, dataStart <= dataEnd else {
                return nil
            }
            let compressed = Data(bytes[dataStart..<dataEnd])
            let extracted: Data?
            switch method {
            case 0:
                extracted = compressed
            case 8:
                extracted = inflate(compressed, expectedSize: Int(uncompressedSize))
            default:
                return nil
            }
            guard let extracted, extracted.count == Int(uncompressedSize) else {
                return nil
            }
            result.append(Entry(path: name, data: extracted))
        }
        return result
    }

    /// Raw DEFLATE inflate via the Compression framework. Apple's
    /// COMPRESSION_ZLIB consumes a raw deflate stream; if a producer
    /// wrapped it in a zlib header instead, retry past the header.
    private static func inflate(_ data: Data, expectedSize: Int) -> Data? {
        guard expectedSize > 0 else { return Data() }
        if let raw = inflateRaw(data, expectedSize: expectedSize) {
            return raw
        }
        if data.count > 6 {
            return inflateRaw(data.dropFirst(2), expectedSize: expectedSize)
        }
        return nil
    }

    private static func inflateRaw(_ data: Data, expectedSize: Int) -> Data? {
        var destination = Data(count: expectedSize)
        let written: Int = destination.withUnsafeMutableBytes { dstBuffer in
            data.withUnsafeBytes { srcBuffer in
                guard let dst = dstBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let src = srcBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return 0
                }
                return compression_decode_buffer(
                    dst, expectedSize,
                    src, data.count,
                    nil, COMPRESSION_ZLIB
                )
            }
        }
        guard written == expectedSize else { return nil }
        return destination
    }

    // MARK: CRC-32 (IEEE)

    private static let crcTable: [UInt32] = (0..<256).map { value in
        var crc = UInt32(value)
        for _ in 0..<8 {
            crc = (crc & 1) != 0 ? (0xEDB8_8320 ^ (crc >> 1)) : (crc >> 1)
        }
        return crc
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }

    // MARK: Little-endian helpers

    private static func appendUInt16(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }

    private static func appendUInt32(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }

    private static func readUInt16(_ bytes: [UInt8], _ offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= bytes.count else { return nil }
        return UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func readUInt32(_ bytes: [UInt8], _ offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= bytes.count else { return nil }
        return UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }
}
