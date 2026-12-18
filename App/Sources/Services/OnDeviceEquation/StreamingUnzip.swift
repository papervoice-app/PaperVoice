import Compression
import Foundation

enum StreamingUnzipError: LocalizedError {
    case invalidArchive
    case unsupportedMethod(UInt16)
    case decompressionFailed
    case unsafePath(String)

    var errorDescription: String? {
        switch self {
        case .invalidArchive: "The model archive is not a valid zip file."
        case .unsupportedMethod(let m): "The model archive uses an unsupported compression method (\(m))."
        case .decompressionFailed: "The model archive could not be unpacked."
        case .unsafePath(let p): "The model archive contains an unsafe path: \(p)."
        }
    }
}

/// Unzips a large archive without holding it, or any of its files, in memory: the archive is memory-mapped
/// and each entry is written out in 1 MB pieces. `ZipArchive` reads whole files into memory, which does not
/// fit a 600 MB model on an iPhone. No zip64, no encryption; integrity is the caller's SHA-256 of the archive.
enum StreamingUnzip {
    private static let chunk = 1 << 20

    static func extract(archive: URL, to destination: URL) throws {
        let data = try Data(contentsOf: archive, options: .alwaysMapped)
        guard data.count >= 22 else { throw StreamingUnzipError.invalidArchive }

        var eocd: Int?
        var cursor = data.count - 22
        let stop = max(0, data.count - 65_557)
        while cursor >= stop {
            if data.le32(cursor) == 0x06054B50 { eocd = cursor; break }
            cursor -= 1
        }
        guard let eocd else { throw StreamingUnzipError.invalidArchive }
        let entryCount = Int(data.le16(eocd + 10))
        var pos = Int(data.le32(eocd + 16))

        let fm = FileManager.default
        let root = destination.standardizedFileURL
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        for _ in 0..<entryCount {
            guard pos + 46 <= data.count, data.le32(pos) == 0x02014B50 else { throw StreamingUnzipError.invalidArchive }
            let method = data.le16(pos + 10)
            let compressedSize = Int(data.le32(pos + 20))
            let nameLength = Int(data.le16(pos + 28))
            let extraLength = Int(data.le16(pos + 30))
            let commentLength = Int(data.le16(pos + 32))
            let localOffset = Int(data.le32(pos + 42))
            let nameStart = pos + 46
            guard nameStart + nameLength <= data.count else { throw StreamingUnzipError.invalidArchive }
            let name = String(decoding: data[nameStart..<(nameStart + nameLength)], as: UTF8.self)
            pos = nameStart + nameLength + extraLength + commentLength

            if name.isEmpty || name.hasPrefix("__MACOSX/") || name.hasSuffix(".DS_Store") { continue }
            let parts = name.split(separator: "/").map(String.init)
            if name.hasPrefix("/") || parts.contains("..") || parts.contains(".") { throw StreamingUnzipError.unsafePath(name) }
            let target = root.appendingPathComponent(name).standardizedFileURL
            guard target.path.hasPrefix(root.path + "/") else { throw StreamingUnzipError.unsafePath(name) }
            if name.hasSuffix("/") {
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
                continue
            }

            guard localOffset + 30 <= data.count, data.le32(localOffset) == 0x04034B50 else { throw StreamingUnzipError.invalidArchive }
            let start = localOffset + 30 + Int(data.le16(localOffset + 26)) + Int(data.le16(localOffset + 28))
            guard start + compressedSize <= data.count else { throw StreamingUnzipError.invalidArchive }

            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: target.path, contents: nil)
            let handle = try FileHandle(forWritingTo: target)
            defer { try? handle.close() }
            switch method {
            case 0:
                var offset = start
                while offset < start + compressedSize {
                    let end = min(offset + chunk, start + compressedSize)
                    try handle.write(contentsOf: data[offset..<end])
                    offset = end
                }
            case 8:
                try inflate(data, from: start, count: compressedSize, into: handle)
            default:
                throw StreamingUnzipError.unsupportedMethod(method)
            }
        }
    }

    /// Raw deflate to `handle`, one buffer at a time.
    private static func inflate(_ data: Data, from start: Int, count: Int, into handle: FileHandle) throws {
        let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        defer { scratch.deallocate() }
        let placeholder = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { placeholder.deallocate() }
        var stream = compression_stream(dst_ptr: placeholder, dst_size: 0, src_ptr: UnsafePointer(placeholder), src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw StreamingUnzipError.decompressionFailed
        }
        defer { compression_stream_destroy(&stream) }

        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { throw StreamingUnzipError.invalidArchive }
            stream.src_ptr = base + start
            stream.src_size = count
            var status = COMPRESSION_STATUS_OK
            while status == COMPRESSION_STATUS_OK {
                stream.dst_ptr = scratch
                stream.dst_size = chunk
                status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                guard status != COMPRESSION_STATUS_ERROR else { throw StreamingUnzipError.decompressionFailed }
                let produced = chunk - stream.dst_size
                if produced > 0 { try handle.write(contentsOf: Data(bytesNoCopy: scratch, count: produced, deallocator: .none)) }
            }
        }
    }
}

private extension Data {
    func le16(_ offset: Int) -> UInt16 {
        withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt16.self) }.littleEndian
    }

    func le32(_ offset: Int) -> UInt32 {
        withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }.littleEndian
    }
}
