import CZlib
import Foundation

/// How values are written inside sealed objects and in the sync state
/// (docs/FORMAT.md, "Sealed objects").
enum Wire {
    static func encode(_ value: some Encodable) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        // The parser for the other formats can be made to overflow the stack.
        guard data.starts(with: Data("bplist00".utf8)) else { throw SyncError.damaged("encoding") }
        return try PropertyListDecoder().decode(type, from: data)
    }

    /// Whether a number of logs, versions or parts from another device is one
    /// it's safe to count with.
    static func isCount(_ number: Int) -> Bool { (0...1 << 40).contains(number) }
    static func areCounts(_ numbers: [String: Int]) -> Bool { numbers.count < 1 << 16 && numbers.values.allSatisfy(isCount) }

    enum CompressionError: Error { case failed(Int32), tooLarge }

    /// The original size as four bytes, big-endian, then a zlib stream.
    static func compress(_ data: Data) throws -> Data {
        var size = compressBound(uLong(data.count))
        var output = Data(count: Int(size))
        let status = output.withUnsafeMutableBytes { target in
            data.withUnsafeBytes { source in
                compress2(target.bindMemory(to: Bytef.self).baseAddress, &size,
                          source.bindMemory(to: Bytef.self).baseAddress, uLong(data.count), 6)
            }
        }
        guard status == Z_OK else { throw CompressionError.failed(status) }
        return UInt32(data.count).bytes + output.prefix(Int(size))
    }

    /// Refuses anything that would be bigger than `limit` (256 MB).
    static func decompress(_ data: Data, limit: Int = 256_000_000) throws -> Data {
        let data = Data(data)
        guard data.count >= 4 else { throw CompressionError.tooLarge }
        let expected = Int(UInt32(bytes: data.prefix(4)))
        guard expected <= limit else { throw CompressionError.tooLarge }
        var size = uLong(expected)
        var output = Data(count: max(expected, 1))
        let status = output.withUnsafeMutableBytes { target in
            data.dropFirst(4).withUnsafeBytes { source in
                uncompress(target.bindMemory(to: Bytef.self).baseAddress, &size,
                           source.bindMemory(to: Bytef.self).baseAddress, uLong(source.count))
            }
        }
        guard status == Z_OK, Int(size) == expected else { throw CompressionError.failed(status) }
        return output.prefix(expected)
    }

    /// Decompresses a DEFLATE stream without a header, as Automerge writes
    /// one, up to `limit` bytes.
    static func decompressRaw(_ data: Data, limit: Int = 256_000_000) throws -> Data {
        var stream = z_stream(), output = Data(), buffer = [UInt8](repeating: 0, count: 1 << 16), input = [UInt8](data)
        let start = inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard start == Z_OK else { throw CompressionError.failed(start) }
        defer { inflateEnd(&stream) }
        return try input.withUnsafeMutableBufferPointer { input in
            stream.next_in = input.baseAddress
            stream.avail_in = uInt(input.count)
            while true {
                let (status, count) = buffer.withUnsafeMutableBufferPointer { buffer in
                    stream.next_out = buffer.baseAddress
                    stream.avail_out = uInt(buffer.count)
                    let status = inflate(&stream, Z_NO_FLUSH), count = buffer.count - Int(stream.avail_out)
                    if let start = buffer.baseAddress { output.append(start, count: count) }
                    return (status, count)
                }
                guard output.count <= limit else { throw CompressionError.tooLarge }
                if status == Z_STREAM_END { return output }
                guard status == Z_OK, count > 0 else { throw CompressionError.failed(status) }
            }
        }
    }

    /// The padded plaintext: the length (4 bytes, big-endian), `data`, then
    /// zeros up to 4 KiB, or above that up to the next multiple of
    /// 2^(⌊log2 n⌋ − 3) bytes, which adds at most 12.5%.
    static func pad(_ data: Data) -> Data {
        let needed = data.count + 4
        return UInt32(data.count).bytes + data + Data(count: paddedSize(needed) - needed)
    }

    static func paddedSize(_ needed: Int) -> Int {
        guard needed > 4096 else { return 4096 }
        let exponent = Int.bitWidth - 1 - needed.leadingZeroBitCount
        let step = 1 << (exponent - 3)
        return (needed + step - 1) / step * step
    }

    static func unpad(_ data: Data) throws -> Data {
        let data = Data(data)
        guard data.count >= 4 else { throw SyncError.damaged("padding") }
        let count = Int(UInt32(bytes: data.prefix(4)))
        guard count <= data.count - 4 else { throw SyncError.damaged("padding") }
        return data.dropFirst(4).prefix(count)
    }
}

extension UInt32 {
    var bytes: Data { withUnsafeBytes(of: bigEndian) { Data($0) } }
    init(bytes: some Collection<UInt8>) { self = bytes.reduce(0) { $0 << 8 | UInt32($1) } }
}

extension Data {
    /// Lowercase hexadecimal.
    var hex: String {
        let digits = Array("0123456789abcdef".utf8)
        return String(decoding: flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }, as: UTF8.self)
    }

    /// Reads hexadecimal; `nil` for anything else.
    init?(hex: String) {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard hex[index..<next].allSatisfy(\.isHexDigit), let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}
