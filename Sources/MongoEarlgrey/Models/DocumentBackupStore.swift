import Foundation
import CryptoKit

public struct DocumentBackupEntry: Identifiable, Hashable, Sendable {
    public var id: String { fileURL.lastPathComponent }
    public let fileURL: URL
    public let createdAt: Date
    public let byteSize: Int

    private static let formatterLock = NSLock()
    private static let displayDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyy-MM-dd HH:mm:ss 'UTC'"
        return f
    }()

    private static let downloadTimestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f
    }()

    public var formattedTimestamp: String {
        Self.formatterLock.lock()
        defer { Self.formatterLock.unlock() }
        return Self.displayDateFormatter.string(from: createdAt)
    }

    public var formattedSize: String {
        if byteSize < 1024 {
            return "\(byteSize) B"
        } else if byteSize < 1024 * 1024 {
            return String(format: "%.1f KB", Double(byteSize) / 1024.0)
        } else {
            return String(format: "%.2f MB", Double(byteSize) / (1024.0 * 1024.0))
        }
    }

    public func suggestedDownloadFilename(collection: String) -> String {
        let safeCol = collection
            .map { ch -> Character in
                if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "-") {
                    return ch
                }
                return "_"
            }
        let colPrefix = String(safeCol).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        let baseCol = colPrefix.isEmpty ? "document" : colPrefix

        Self.formatterLock.lock()
        let stamp = Self.downloadTimestampFormatter.string(from: createdAt)
        Self.formatterLock.unlock()
        return "\(baseCol)_backup_\(stamp).json"
    }
}

public final class DocumentBackupStore {
    public static let shared = DocumentBackupStore()

    public let baseURL: URL
    public let maxVersions: Int

    private static let filenameLock = NSLock()
    private static let filenameDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return f
    }()

    public init(baseURL: URL? = nil, maxVersions: Int = 10) {
        if let customURL = baseURL {
            self.baseURL = customURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.baseURL = appSupport
                .appendingPathComponent("MongoEarlgrey", isDirectory: true)
                .appendingPathComponent("Backups", isDirectory: true)
        }
        self.maxVersions = max(1, maxVersions)
    }

    public func backupDirectory(
        connectionId: UUID,
        database: String,
        collection: String,
        documentId: BSONValue
    ) -> URL {
        let safeDb = Self.safeComponent(database, fallback: "db")
        let safeCol = Self.safeComponent(collection, fallback: "collection")
        let docHash = Self.documentIdHash(documentId)

        return baseURL
            .appendingPathComponent(connectionId.uuidString, isDirectory: true)
            .appendingPathComponent(safeDb, isDirectory: true)
            .appendingPathComponent(safeCol, isDirectory: true)
            .appendingPathComponent(docHash, isDirectory: true)
    }

    @discardableResult
    public func saveBackup(
        document: BSONDocument,
        documentId: BSONValue,
        connectionId: UUID,
        database: String,
        collection: String,
        timestamp: Date = Date()
    ) -> DocumentBackupEntry? {
        let docDir = backupDirectory(
            connectionId: connectionId,
            database: database,
            collection: collection,
            documentId: documentId
        )

        ensureSecureDirectoryHierarchy(through: docDir)

        let formatted = BSONShellFormatter.format(document, indent: 2) + "\n"
        guard let payload = formatted.data(using: .utf8) else {
            return nil
        }

        let stamp = Self.formatFilenameTimestamp(timestamp)
        let shortId = String(Self.documentIdHash(documentId).prefix(8))

        let fm = FileManager.default
        var chosenURL: URL?
        for seq in 0..<1000 {
            let fileName = String(format: "%@-%03d_%@.json", stamp, seq, shortId)
            let candidate = docDir.appendingPathComponent(fileName, isDirectory: false)
            if !fm.fileExists(atPath: candidate.path) {
                chosenURL = candidate
                break
            }
        }
        guard let targetURL = chosenURL else { return nil }

        do {
            try payload.write(to: targetURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: targetURL.path)
        } catch {
            return nil
        }

        pruneOldVersions(in: docDir)

        return DocumentBackupEntry(
            fileURL: targetURL,
            createdAt: timestamp,
            byteSize: payload.count
        )
    }

    public func listBackups(
        connectionId: UUID,
        database: String,
        collection: String,
        documentId: BSONValue
    ) -> [DocumentBackupEntry] {
        let docDir = backupDirectory(
            connectionId: connectionId,
            database: database,
            collection: collection,
            documentId: documentId
        )
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: docDir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let sorted = contents
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
            .prefix(maxVersions)

        return sorted.map { url in
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = values?.fileSize ?? 0
            let date = Self.parseTimestamp(from: url.lastPathComponent)
                ?? values?.contentModificationDate
                ?? Date()
            return DocumentBackupEntry(fileURL: url, createdAt: date, byteSize: size)
        }
    }

    private func pruneOldVersions(in docDir: URL) {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: docDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        let sorted = contents
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }

        if sorted.count > maxVersions {
            for obsoleteURL in sorted.dropFirst(maxVersions) {
                try? fm.removeItem(at: obsoleteURL)
            }
        }
    }

    private func ensureSecureDirectoryHierarchy(through targetDir: URL) {
        let fm = FileManager.default
        let appSupportRoot = baseURL.deletingLastPathComponent()
        let dirs = [
            appSupportRoot,
            baseURL,
            targetDir.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent(),
            targetDir.deletingLastPathComponent().deletingLastPathComponent(),
            targetDir.deletingLastPathComponent(),
            targetDir
        ]
        for dir in dirs {
            if !fm.fileExists(atPath: dir.path) {
                try? fm.createDirectory(
                    at: dir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            }
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        }
    }

    private static func formatFilenameTimestamp(_ date: Date) -> String {
        filenameLock.lock()
        defer { filenameLock.unlock() }
        return filenameDateFormatter.string(from: date)
    }

    private static func parseTimestamp(from filename: String) -> Date? {
        // Expect prefix yyyyMMdd-HHmmss-SSS (19 ASCII characters)
        guard filename.count >= 19 else { return nil }
        let prefix = String(filename.prefix(19))
        filenameLock.lock()
        defer { filenameLock.unlock() }
        return filenameDateFormatter.date(from: prefix)
    }

    private static func safeComponent(_ raw: String, fallback: String) -> String {
        let sanitized = String(raw.prefix(32).map { ch -> Character in
            if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "-") {
                return ch
            }
            return "_"
        }).trimmingCharacters(in: CharacterSet(charactersIn: "._-"))

        let base = sanitized.isEmpty ? fallback : sanitized
        let digest = SHA256.hash(data: Data(raw.utf8))
        let suffix = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
        return "\(base)_\(suffix)"
    }

    private static func documentIdHash(_ idValue: BSONValue) -> String {
        let encoded = BSONCoder.encode(BSONDocument(elements: [BSONElement(key: "_id", value: idValue)]))
        let digest = SHA256.hash(data: encoded)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
