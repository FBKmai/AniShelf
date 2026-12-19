import CryptoKit
import Darwin
import Foundation

struct DirectFileValidator: Sendable {
    let root: URL

    init(root: URL = .applicationSupportDirectory) {
        self.root = root
    }

    func validateAndMove(_ file: URL, response: HTTPURLResponse, expectedETag: String? = nil,
                         canonicalAnimeID: String, episodeID: [String], assetID: UUID) throws
        -> (relativeLocation: String, sizeBytes: Int64) {
        let attributes = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard attributes.isRegularFile == true, let count = attributes.fileSize, count > 0 else {
            throw AppError.corruptedAsset(reason: "离线文件为空或不是普通文件")
        }
        let size = Int64(count)
        try validate(response, size: size, expectedETag: expectedETag)
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        let header = try input.read(upToCount: 16) ?? Data()
        let boxSize = header.prefix(4).reduce(Int64(0)) { ($0 << 8) | Int64($1) }
        guard header.count == 16, header[4..<8].elementsEqual("ftyp".utf8),
              boxSize >= 16, boxSize <= size else {
            throw AppError.corruptedAsset(reason: "缺少有效的 MP4/MOV 文件头")
        }

        let workKey = Self.key([canonicalAnimeID])
        let episodeKey = Self.key(episodeID)
        let relative = "OfflineMedia/\(workKey)/\(episodeKey)/\(assetID.uuidString).mp4"
        let target = root.appending(path: relative)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Set the attribute on the inode before publishing it, not after the rename.
        try ResumeDataStore.excludeFromBackup(file)
        try Self.moveAtomically(file, to: target)
        return (relative, size)
    }

    private func validate(_ response: HTTPURLResponse, size: Int64, expectedETag: String?) throws {
        func header(_ field: String) -> String? {
            response.value(forHTTPHeaderField: field)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let type = header("Content-Type")?.lowercased() ?? ""
        guard [200, 206].contains(response.statusCode), !type.hasPrefix("text/html"),
              !type.hasPrefix("application/xhtml+xml") else {
            throw AppError.corruptedAsset(reason: "响应不是媒体文件")
        }
        if let expectedETag, expectedETag.isEmpty || expectedETag.hasPrefix("W/") || header("ETag") != expectedETag {
            throw AppError.corruptedAsset(reason: "续传实体标识不匹配")
        }

        // URLSession gives us the assembled file. Content-Length on 206 only
        // describes the last slice, which must end at the last byte of that file.
        var length = size
        if response.statusCode == 206 {
            let range = header("Content-Range")?.lowercased() ?? ""
            let parts = range.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
            let bounds = parts.first?.split(separator: "-", omittingEmptySubsequences: false) ?? []
            guard range.hasPrefix("bytes "), parts.count == 2, bounds.count == 2,
                  let start = Int64(bounds[0]), start >= 0, start < size,
                  Int64(bounds[1]) == size - 1, Int64(parts[1]) == size else {
                throw AppError.corruptedAsset(reason: "续传区间与文件不匹配")
            }
            length = size - start
        }
        if let declared = header("Content-Length"), Int64(declared) != length {
            throw AppError.corruptedAsset(reason: "文件长度与响应不匹配")
        }
    }

    // Length prefixes disambiguate compound source/route/episode identifiers.
    private static func key(_ fields: [String]) -> String {
        let bytes = fields.map { "\($0.utf8.count):\($0)" }.joined().utf8
        return SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined()
    }

    static func moveAtomically(_ source: URL, to destination: URL) throws {
        // Never copy across volumes or overwrite a previously committed asset.
        guard renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
