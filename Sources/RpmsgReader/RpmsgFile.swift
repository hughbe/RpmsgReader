//
//  RpmsgFile.swift
//  RpmsgReader
//

import CompoundFileReader
import Foundation
import Inflate

/// A rights-protected message: the message.rpmsg attachment of an Outlook message protected with Information Rights
/// Management or Microsoft Purview ([MS-OXORMMS] 2.2.4).
///
/// The file is a compound file, compressed in blocks. It holds the publishing licence, which is readable, and the
/// message itself, which is encrypted with a key that only the licensing server gives out.
public struct RpmsgFile {
    /// The decompressed compound file.
    public let compoundFile: CompoundFile
    /// The publishing licence, or nil if the file has none that can be read. `issues` says why.
    public let license: RightsLicense?
    /// The length of the message's content before it was encrypted, from the start of the `\u{9}DRMContent` stream.
    public let contentLength: UInt64?
    /// The number of bytes of encrypted content in the `\u{9}DRMContent` stream.
    public let encryptedContentCount: Int?
    /// What the reader worked around, such as a block that couldn't be decompressed or a licence header it couldn't
    /// read.
    public let issues: [String]

    static let prefix: [UInt8] = [0x76, 0xE8, 0x04, 0x60, 0xC4, 0x11, 0xE3, 0x86]
    static let blockCheck: UInt32 = 0x0FA0
    static let licenseStreamName = "\u{6}Primary"
    static let dataSpacesName = "\u{6}DataSpaces"
    static let contentStreamName = "\u{9}DRMContent"

    /// Reads an .rpmsg file. Throws if it doesn't start with the .rpmsg prefix, its first block can't be decompressed,
    /// or the result isn't a compound file.
    public init(data: Data) throws {
        var (container, issues) = try RpmsgFile.decompressFile(data)
        do {
            compoundFile = try CompoundFile(data: container)
        } catch {
            throw RpmsgError.notACompoundFile(String(describing: error))
        }

        let root = compoundFile.rootStorage
        var license: RightsLicense?
        if let stream = root[RpmsgFile.dataSpacesName].flatMap(RpmsgFile.findLicenseStream) {
            do {
                let (xml, issue) = try RpmsgFile.licenseXML(stream.readData())
                if let issue {
                    issues.append(issue)
                }
                license = try RightsLicense(data: xml)
            } catch {
                issues.append("The licence couldn't be read: \(error).")
            }
        } else {
            issues.append("The file has no licence.")
        }
        self.license = license

        if let content = root[RpmsgFile.contentStreamName], content.isStream, content.count >= 8,
           let header = try? content.readData(offset: 0, count: 8) {
            contentLength = header.enumerated().reduce(0) { $0 | UInt64($1.element) << UInt64($1.offset * 8) }
            encryptedContentCount = Int(content.count - 8)
        } else {
            contentLength = nil
            encryptedContentCount = nil
            issues.append("The file has no encrypted content.")
        }
        self.issues = issues
    }

    /// Reads an .rpmsg file.
    public init(contentsOf url: URL) throws {
        try self.init(data: Data(contentsOf: url, options: .mappedIfSafe))
    }

    /// The encrypted content, without the 8-byte length before it. It can only be decrypted with the content key, which
    /// the licensing server gives to people the licence allows.
    public func encryptedContent() throws -> Data {
        guard let content = compoundFile.rootStorage[RpmsgFile.contentStreamName], content.isStream, content.count >= 8 else {
            throw RpmsgError.noEncryptedContent
        }
        return try content.readData(offset: 8, count: Int(content.count - 8))
    }

    // MARK: - Decompression

    /// The compound file in an .rpmsg file: the data after the 8-byte prefix, decompressed block by block
    /// ([MS-OXORMMS] 2.2.4.1).
    public static func decompress(_ data: Data) throws -> Data {
        return try decompressFile(data).data
    }

    static func decompressFile(_ data: Data) throws -> (data: Data, issues: [String]) {
        guard data.starts(with: prefix) else {
            throw RpmsgError.invalidPrefix
        }
        return try decompressBlocks(data.dropFirst(prefix.count))
    }

    /// Decompresses blocks, each a 12-byte header (0x0FA0, the size after decompression and the size before) and
    /// compressed data.
    ///
    /// Real files hold one zlib stream for the whole compound file, flushed at the end of each block so that each block
    /// ends on a byte boundary, and never finished: there's no final deflate block and no Adler-32 checksum. If the
    /// first block's stream doesn't end inside it, the blocks are joined and read this way. [MS-OXORMMS] can also be
    /// read as saying that each block is compressed on its own, and files written that way are read too, as are blocks
    /// of raw deflate data with no zlib header. A damaged block after the first ends the data, and is recorded as an
    /// issue.
    static func decompressBlocks(_ data: Data) throws -> (data: Data, issues: [String]) {
        return try data.withUnsafeBytes { raw -> (Data, [String]) in
            var issues: [String] = []
            var offset = 0
            let count = raw.count

            func uint32(_ position: Int) -> UInt32 {
                return UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: position, as: UInt32.self))
            }

            // The total size, to allocate the output once.
            var total = 0
            var position = 0
            while position + 12 <= count, uint32(position) == blockCheck {
                total += Int(uint32(position + 4))
                position += 12 + Int(uint32(position + 8))
            }
            if position > 0, isOneStream(UnsafeRawBufferPointer(rebasing: raw[12..<min(12 + Int(uint32(8)), count)]), size: Int(uint32(4))) {
                return try decompressStream(raw, total: total)
            }

            var output = Data()
            output.reserveCapacity(min(total, count * 1032))

            var blockIndex = 0
            while offset < count {
                func fail(_ error: RpmsgError) throws {
                    if blockIndex == 0 {
                        throw error
                    }
                    issues.append("Block \(blockIndex + 1), at byte \(offset), \(error.reason), so the data ends there.")
                }
                guard offset + 12 <= count else {
                    try fail(.invalidBlockHeader(offset: offset))
                    break
                }
                guard uint32(offset) == blockCheck else {
                    try fail(.invalidBlockHeader(offset: offset))
                    break
                }
                let sizeAfter = Int(uint32(offset + 4))
                let sizeBefore = Int(uint32(offset + 8))
                let start = offset + 12
                let end = min(start + sizeBefore, count)
                let input = UnsafeRawBufferPointer(rebasing: raw[start..<end])

                let block: Data
                do {
                    block = try decompressBlock(input, size: sizeAfter)
                } catch {
                    try fail(.decompressionFailed(String(describing: error)))
                    break
                }
                if block.count != sizeAfter {
                    issues.append("Block \(blockIndex + 1) decompressed to \(block.count) bytes rather than the \(sizeAfter) its header gives.")
                }
                output.append(block)
                offset = start + sizeBefore
                blockIndex += 1
            }
            guard blockIndex > 0 else {
                throw RpmsgError.invalidBlockHeader(offset: 0)
            }
            return (output, issues)
        }
    }

    /// Whether a block holds the start of a zlib stream that goes on into the blocks after it.
    private static func isOneStream(_ input: UnsafeRawBufferPointer, size: Int) -> Bool {
        guard looksLikeZlib(input) else {
            return false
        }
        do {
            _ = try Inflate.decompress(input, format: .zlib, sizeHint: size, limit: size * 2 + 65_536)
            return false
        } catch InflateError.truncated {
            return true
        } catch {
            return false
        }
    }

    /// Joins the data of each block and decompresses it as one zlib stream. A stream that isn't finished, as in real
    /// files, is read by adding an empty final block (`03 00`) after it and reading it as raw deflate data, without the
    /// checksum.
    private static func decompressStream(_ raw: UnsafeRawBufferPointer, total: Int) throws -> (Data, [String]) {
        var joined: [UInt8] = []
        joined.reserveCapacity(raw.count)
        var issues: [String] = []
        var offset = 0
        while offset + 12 <= raw.count, raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self) == blockCheck.littleEndian {
            let sizeBefore = Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset + 8, as: UInt32.self)))
            let start = offset + 12
            let end = min(start + sizeBefore, raw.count)
            joined.append(contentsOf: UnsafeRawBufferPointer(rebasing: raw[start..<end]))
            offset = start + sizeBefore
        }
        if offset < raw.count {
            issues.append("The data at byte \(offset) doesn't start with a valid block header, so the data ends there.")
        }
        let data: Data
        do {
            let limit = max(total, 1) * 2
            do {
                data = try joined.withUnsafeBytes { try Inflate.decompress($0, format: .zlib, sizeHint: total, limit: limit).data }
            } catch InflateError.truncated {
                joined.append(contentsOf: [0x03, 0x00])
                data = try joined.withUnsafeBytes {
                    try Inflate.decompress(UnsafeRawBufferPointer(rebasing: $0.dropFirst(2)), format: .deflate, sizeHint: total, limit: limit).data
                }
            }
        } catch {
            throw RpmsgError.decompressionFailed(String(describing: error))
        }
        if data.count != total {
            issues.append("The blocks decompressed to \(data.count) bytes rather than the \(total) their headers give.")
        }
        return (data, issues)
    }

    /// Whether data starts with a zlib header: two bytes whose value, big-endian, is a multiple of 31, with the deflate
    /// method in the first.
    private static func looksLikeZlib(_ input: UnsafeRawBufferPointer) -> Bool {
        return input.count >= 2 && input[0] & 0x0F == 8 && (UInt16(input[0]) << 8 | UInt16(input[1])) % 31 == 0
    }

    private static func decompressBlock(_ input: UnsafeRawBufferPointer, size: Int) throws -> Data {
        let limit = max(size, 4096)
        if looksLikeZlib(input), let result = try? Inflate.decompress(input, format: .zlib, sizeHint: size, limit: limit) {
            return result.data
        }
        return try Inflate.decompress(input, format: .deflate, sizeHint: size, limit: limit).data
    }

    // MARK: - The licence

    /// The first stream named `\u{6}Primary` in the data spaces storage. [MS-OXORMMS] puts it in the transform's storage
    /// in `TransformInfo`, whose name isn't fixed, so every storage is searched.
    static func findLicenseStream(in storage: CompoundFileStorage) -> CompoundFileStorage? {
        if let transformInfo = storage["TransformInfo"], let stream = findStream(named: licenseStreamName, in: transformInfo) {
            return stream
        }
        return findStream(named: licenseStreamName, in: storage)
    }

    private static func findStream(named name: String, in storage: CompoundFileStorage, depth: Int = 0) -> CompoundFileStorage? {
        guard depth < 8 else {
            return nil
        }
        for child in storage.orderedChildren {
            if child.isStream, child.name == name {
                return child
            }
        }
        for child in storage.orderedChildren where child.isStorage {
            if let found = findStream(named: name, in: child, depth: depth + 1) {
                return found
            }
        }
        return nil
    }

    /// The licence in an IRMDSTransformInfo stream ([MS-OFFCRYPTO] 2.2.6): a TransformInfoHeader, an
    /// ExtensibilityHeader, and the licence as a 4-byte length and UTF-8 text. If the headers can't be read, the
    /// licence is found by looking for its XML, and the second value says so.
    static func licenseXML(_ stream: Data) throws -> (Data, String?) {
        let bytes = [UInt8](stream)
        func uint32(_ position: Int) -> Int? {
            guard position >= 0, position + 4 <= bytes.count else {
                return nil
            }
            return Int(bytes[position]) | Int(bytes[position + 1]) << 8 | Int(bytes[position + 2]) << 16 | Int(bytes[position + 3]) << 24
        }
        func paddedLength(_ position: Int) -> Int? {
            guard let length = uint32(position), length <= bytes.count else {
                return nil
            }
            return 4 + length + (4 - length % 4) % 4
        }

        // TransformLength, TransformType, TransformID, TransformName, then three 4-byte versions.
        if let idLength = paddedLength(8), let nameLength = paddedLength(8 + idLength) {
            let extensibility = 8 + idLength + nameLength + 12
            if let headerLength = uint32(extensibility), headerLength >= 4 {
                let licenseStart = extensibility + headerLength
                if let length = uint32(licenseStart), length > 0, licenseStart + 4 + length <= bytes.count {
                    let xml = Data(bytes[(licenseStart + 4)..<(licenseStart + 4 + length)])
                    if xml.first(where: { $0 != 0x20 && $0 != 0x0D && $0 != 0x0A && $0 != 0x09 && $0 != 0xEF && $0 != 0xBB && $0 != 0xBF }) == UInt8(ascii: "<") {
                        return (xml, nil)
                    }
                }
            }
        }

        // Look for the XML instead.
        for marker in ["<?xml", "<XrML"] {
            let markerBytes = Array(marker.utf8)
            if let start = bytes.indices.first(where: { bytes[$0...].starts(with: markerBytes) }) {
                var end = bytes.count
                while end > start, bytes[end - 1] == 0 {
                    end -= 1
                }
                return (Data(bytes[start..<end]), "The licence stream's header couldn't be read, so the licence was found by looking for its XML.")
            }
        }
        throw RpmsgError.noLicense
    }
}

/// Why an .rpmsg file or a licence couldn't be read.
public enum RpmsgError: Error, Sendable, Hashable, CustomStringConvertible {
    /// The data doesn't start with the 8 bytes every .rpmsg file starts with.
    case invalidPrefix
    /// The block at this offset, counted from after the prefix, doesn't start with a valid header.
    case invalidBlockHeader(offset: Int)
    /// A block's data couldn't be decompressed.
    case decompressionFailed(String)
    /// The decompressed data isn't a compound file.
    case notACompoundFile(String)
    /// There's no licence, or the licence has no `XrML` element.
    case noLicense
    /// The file has no `\u{9}DRMContent` stream.
    case noEncryptedContent

    var reason: String {
        switch self {
        case .invalidPrefix:
            return "doesn't start with the .rpmsg prefix"
        case .invalidBlockHeader:
            return "doesn't start with a valid block header"
        case .decompressionFailed(let error):
            return "couldn't be decompressed (\(error))"
        case .notACompoundFile(let error):
            return "isn't a compound file (\(error))"
        case .noLicense:
            return "has no licence"
        case .noEncryptedContent:
            return "has no encrypted content"
        }
    }

    public var description: String {
        switch self {
        case .invalidPrefix:
            return "The data doesn't start with the .rpmsg prefix."
        case .invalidBlockHeader(let offset):
            return "The block at byte \(offset) doesn't start with a valid header."
        case .decompressionFailed(let error):
            return "A block couldn't be decompressed: \(error)."
        case .notACompoundFile(let error):
            return "The decompressed data isn't a compound file: \(error)."
        case .noLicense:
            return "There's no licence."
        case .noEncryptedContent:
            return "There's no encrypted content."
        }
    }
}
