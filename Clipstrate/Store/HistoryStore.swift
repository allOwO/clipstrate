import Foundation
import GRDB

struct HistoryFilter: Equatable, Sendable {
    enum Category: CaseIterable, Sendable {
        case all, text, link, image, file
    }
    var category: Category = .all
    var source: String?
    var isActive: Bool { category != .all || source != nil }
}

struct HistoryMergeResult: Equatable, Sendable {
    let insertedCount: Int
    let duplicateCount: Int
}

/// 清理候选：只携带删除决策所需的列（id/容量/资源路径），
/// 避免把可能达 MB 级的 `plain_text` 随全表载入内存（性能预算）。
struct RetentionCandidate: FetchableRecord, Decodable, Sendable {
    var id: Int64
    var byteSize: Int
    var blobPath: String?
    var thumbPath: String?
}

/// 历史库唯一入口（02 §7）。包装 GRDB `DatabasePool`（WAL，内部读写并发）；
/// 对外全 async，写串行、读并行。主线程禁止直接调用其底层——一律 `await`。
///
/// FTS：`item_fts` 用 trigram 分词器做中文子串搜索；由三个触发器与 `item` 同步
/// （见 migration v1）。trigram 查询要求 ≥3 字符，更短查询回退 `LIKE`（02 §4）。
final class HistoryStore: Sendable {
    private let dbPool: DatabasePool

    /// 打开（或创建）指定路径的库并跑迁移。
    init(path: String) throws {
        dbPool = try DatabasePool(path: path)
        try Self.migrator.migrate(dbPool)
    }

    /// 默认库：Application Support/Clipstrate/history.sqlite（带损坏自愈）。
    static func makeDefault() throws -> HistoryStore {
        try open(path: AppPaths.databaseFile().path)
    }

    /// 打开库；若文件损坏（SQLITE_CORRUPT / NOTADB）则隔离损坏文件并重建空库
    /// （T3.3 边界：DB 损坏重建，绝不因损坏而崩溃 / 无法启动）。
    static func open(path: String) throws -> HistoryStore {
        do {
            return try HistoryStore(path: path)
        } catch {
            guard isCorruption(error) else { throw error }
            Log.store.error("history DB corrupt, rebuilding fresh store")
            try quarantineCorruptDatabase(at: path)
            return try HistoryStore(path: path)
        }
    }

    private static func isCorruption(_ error: Error) -> Bool {
        guard let dbError = error as? DatabaseError else { return false }
        return dbError.resultCode == .SQLITE_CORRUPT || dbError.resultCode == .SQLITE_NOTADB
    }

    /// 把损坏的 db（含 -wal/-shm）改名留档，让位给全新空库。孤儿 blob 由后续清理回收。
    private static func quarantineCorruptDatabase(at path: String) throws {
        let fm = FileManager.default
        let stamp = Int(Date().timeIntervalSince1970.rounded())
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        for suffix in ["", "-wal", "-shm"] {
            let source = URL(fileURLWithPath: path + suffix)
            guard fm.fileExists(atPath: source.path) else { continue }
            let destination = directory.appendingPathComponent("history-corrupt-\(stamp).sqlite\(suffix)")
            try? fm.removeItem(at: destination)
            try fm.moveItem(at: source, to: destination)
        }
    }

    // MARK: - 迁移

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.execute(sql: """
                CREATE TABLE item (
                  id            INTEGER PRIMARY KEY AUTOINCREMENT,
                  kind          TEXT    NOT NULL,
                  is_rich       INTEGER NOT NULL DEFAULT 0,
                  plain_text    TEXT,
                  label         TEXT,
                  rich_type     TEXT,
                  blob_path     TEXT,
                  thumb_path    TEXT,
                  file_urls     TEXT,
                  content_hash  TEXT    NOT NULL UNIQUE,
                  app_bundle_id TEXT,
                  app_name      TEXT,
                  byte_size     INTEGER NOT NULL DEFAULT 0,
                  truncated     INTEGER NOT NULL DEFAULT 0,
                  pinned        INTEGER NOT NULL DEFAULT 0,
                  created_at    INTEGER NOT NULL,
                  last_used_at  INTEGER NOT NULL
                );

                CREATE INDEX idx_item_recency ON item(pinned DESC, last_used_at DESC);

                CREATE VIRTUAL TABLE item_fts USING fts5(
                  plain_text, label, app_name,
                  content='item', content_rowid='id', tokenize='trigram'
                );

                -- 外部内容表同步触发器：仅索引 plain_text / label / app_name 三列。
                CREATE TRIGGER item_ai AFTER INSERT ON item BEGIN
                  INSERT INTO item_fts(rowid, plain_text, label, app_name)
                  VALUES (new.id, new.plain_text, new.label, new.app_name);
                END;

                CREATE TRIGGER item_ad AFTER DELETE ON item BEGIN
                  INSERT INTO item_fts(item_fts, rowid, plain_text, label, app_name)
                  VALUES ('delete', old.id, old.plain_text, old.label, old.app_name);
                END;

                -- 仅在被索引的三列真正变化时重建索引（置顶/更新 last_used_at 不触发）。
                CREATE TRIGGER item_au AFTER UPDATE ON item
                WHEN old.plain_text IS NOT new.plain_text
                  OR old.label      IS NOT new.label
                  OR old.app_name   IS NOT new.app_name
                BEGIN
                  INSERT INTO item_fts(item_fts, rowid, plain_text, label, app_name)
                  VALUES ('delete', old.id, old.plain_text, old.label, old.app_name);
                  INSERT INTO item_fts(rowid, plain_text, label, app_name)
                  VALUES (new.id, new.plain_text, new.label, new.app_name);
                END;
                """)
        }
        return migrator
    }

    // MARK: - 写入

    /// 入库或去重置顶（01 §1.3）：命中已有 `content_hash` 则只更新
    /// `last_used_at` 并保留原 `pinned`，不新建行；否则插入新行。返回已存行。
    @discardableResult
    func upsert(
        _ draft: ClipItem, at now: Int64 = HistoryStore.nowMillis(),
        persistAssets: @Sendable @escaping (inout ClipItem) throws -> Void = { _ in }
    ) async throws -> ClipItem {
        try await dbPool.write { db in
            // 与清空共用串行 writer，避免同 hash 的新文件写好后、入库前被清掉。
            var draft = draft
            try persistAssets(&draft)
            if var existing = try ClipItem
                .filter(Column("content_hash") == draft.contentHash)
                .fetchOne(db) {
                existing.lastUsedAt = now
                var columns = ["last_used_at"]
                // T1.6 启用缩略图后，为旧记录/曾生成失败的记录补齐路径，避免新缩略图成为孤儿。
                if existing.thumbPath == nil, let thumbPath = draft.thumbPath {
                    existing.thumbPath = thumbPath
                    columns.append("thumb_path")
                }
                try existing.update(db, columns: columns)
                return existing
            }
            var new = draft
            new.id = nil
            if new.createdAt == 0 { new.createdAt = now }
            new.lastUsedAt = now
            try new.insert(db)
            return new
        }
    }

    // MARK: - 读取

    /// 列表/搜索只取预览长度的 `plain_text`（卡片仅显示数行）；完整全文由 `fullText(id:)`
    /// 按需取。避免大段文本（每条可达 MB 级）随列表全量常驻（性能预算：常驻 <30MB）。
    static let previewTextLength = 512

    /// 列表查询的列投影：`plain_text` 用 `substr` 截到预览长度，其余列原样取。
    /// `prefix` 供带 JOIN 的搜索消歧（如 `item`）。
    private static func listColumns(prefix: String = "") -> String {
        let p = prefix.isEmpty ? "" : prefix + "."
        return """
        \(p)id, \(p)kind, \(p)is_rich, substr(\(p)plain_text, 1, \(previewTextLength)) AS plain_text, \
        \(p)label, \(p)rich_type, \(p)blob_path, \(p)thumb_path, \(p)file_urls, \(p)content_hash, \
        \(p)app_bundle_id, \(p)app_name, \(p)byte_size, \(p)truncated, \(p)pinned, \(p)created_at, \(p)last_used_at
        """
    }

    /// keyset 分页（02 §4）：按 `pinned DESC, last_used_at DESC, id DESC`，
    /// 传上一页最后一条 `after` 取下一页。首页传 nil。
    func page(after cursor: ClipItem? = nil, limit: Int = 50) async throws -> [ClipItem] {
        let interval = Log.signposter.beginInterval("db.page")
        defer { Log.signposter.endInterval("db.page", interval) }
        return try await dbPool.read { db in
            if let cursor, let id = cursor.id {
                return try ClipItem.fetchAll(db, sql: """
                    SELECT \(Self.listColumns()) FROM item
                    WHERE (pinned, last_used_at, id) < (?, ?, ?)
                    ORDER BY pinned DESC, last_used_at DESC, id DESC
                    LIMIT ?
                    """, arguments: [cursor.pinned, cursor.lastUsedAt, id, limit])
            }
            return try ClipItem.fetchAll(db, sql: """
                SELECT \(Self.listColumns()) FROM item
                ORDER BY pinned DESC, last_used_at DESC, id DESC
                LIMIT ?
                """, arguments: [limit])
        }
    }

    func sources() async throws -> [String] {
        try await dbPool.read { db in
            try String.fetchAll(db, sql: """
                SELECT DISTINCT app_name FROM item WHERE trim(app_name) <> ''
                ORDER BY app_name COLLATE NOCASE
                """)
        }
    }

    /// 搜索与筛选共用游标；先在全库应用条件，再分页。命中片段和原始前缀分开返回。
    func search(
        _ query: String, filter: HistoryFilter = HistoryFilter(),
        after cursor: ClipItem? = nil, limit: Int = 50
    ) async throws -> [ClipItem] {
        let interval = Log.signposter.beginInterval("search.keystroke")
        defer { Log.signposter.endInterval("search.keystroke", interval) }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty && !filter.isActive { return try await page(after: cursor, limit: limit) }

        return try await dbPool.read { db in
            var args = StatementArguments()
            var conditions: [String] = []
            var join = ""
            var excerpt = ""
            if filter.category == .link && q.count < 3 {
                // 借用已有的 trigram 索引筛出链接候选，避免类型切换时扫描全库长文本。
                join = "JOIN item_fts ON item_fts.rowid = item.id"
                conditions.append("item_fts MATCH 'plain_text : (http OR www)'")
            }
            if !q.isEmpty {
                // 在 SQLite 内截取命中前后文，长正文不随整页返回。只在正文命中时展示。
                excerpt = ", substr(item.plain_text, max(1, instr(lower(item.plain_text), lower(?)) - 12), 180) AS excerpt"
                args += [q]
                if q.count >= 3 {
                    join = "JOIN item_fts ON item_fts.rowid = item.id"
                    conditions.append("item_fts MATCH ?")
                    args += ["\"" + q.replacingOccurrences(of: "\"", with: "\"\"") + "\""]
                } else {
                    let esc = q.replacingOccurrences(of: "\\", with: "\\\\")
                        .replacingOccurrences(of: "%", with: "\\%")
                        .replacingOccurrences(of: "_", with: "\\_")
                    let pattern = "%\(esc)%"
                    conditions.append("(item.plain_text LIKE ? ESCAPE '\\' OR item.label LIKE ? ESCAPE '\\' OR item.app_name LIKE ? ESCAPE '\\')")
                    args += [pattern, pattern, pattern]
                }
            }
            switch filter.category {
            case .all: break
            case .text: conditions.append("item.kind = 'text'")
            case .image: conditions.append("item.kind = 'image'")
            case .file: conditions.append("item.kind = 'file'")
            case .link:
                conditions.append("item.kind = 'text' AND (item.plain_text LIKE '%https://%' OR item.plain_text LIKE '%http://%' OR item.plain_text LIKE '%www.%')")
            }
            if let source = filter.source {
                conditions.append("item.app_name = ?")
                args += [source]
            }
            if let cursor, let id = cursor.id {
                conditions.append("(item.pinned, item.last_used_at, item.id) < (?, ?, ?)")
                args += [cursor.pinned, cursor.lastUsedAt, id]
            }
            args += [limit]
            let rows = try Row.fetchCursor(db, sql: """
                SELECT \(Self.listColumns(prefix: "item"))\(excerpt) FROM item \(join)
                WHERE \(conditions.joined(separator: " AND "))
                ORDER BY item.pinned DESC, item.last_used_at DESC, item.id DESC LIMIT ?
                """, arguments: args)
            var items: [ClipItem] = []
            while let row = try rows.next() {
                var item = try ClipItem(row: row)
                if !q.isEmpty, let fragment: String = row["excerpt"],
                   let hit = fragment.range(of: q, options: .caseInsensitive) {
                    let before = fragment[..<hit.lowerBound]
                    let start = before.lastIndex(where: { $0.isNewline }).map { fragment.index(after: $0) }
                        ?? fragment.startIndex
                    item.searchExcerpt = String(fragment[start...])
                }
                items.append(item)
            }
            return items
        }
    }

    /// 按 id 取完整 `plain_text`。列表只带预览文本，粘贴/分词前用此补全为全文。
    /// 找不到该行（已被清理）返回 nil，调用方回退到列表所带的预览文本。
    func fullText(id: Int64) async throws -> String? {
        try await dbPool.read { db in
            try String.fetchOne(db, sql: "SELECT plain_text FROM item WHERE id = ?", arguments: [id])
        }
    }

    func count() async throws -> Int {
        try await dbPool.read { db in try ClipItem.fetchCount(db) }
    }

    /// 自动备份去重只关心内容集合；按 hash 排序后交由 BackupService 计算稳定摘要。
    func contentHashesForBackup() async throws -> [String] {
        try await dbPool.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT content_hash FROM item ORDER BY content_hash"
            )
        }
    }

    // MARK: - 清理（RetentionJanitor 用）

    /// 未置顶且 `last_used_at < cutoff` 的条目（超时限）。只取清理决策所需列。
    func expiredUnpinned(olderThan cutoffMs: Int64) async throws -> [RetentionCandidate] {
        try await dbPool.read { db in
            try RetentionCandidate.fetchAll(db, sql: """
                SELECT id, byte_size AS byteSize, blob_path AS blobPath, thumb_path AS thumbPath
                FROM item
                WHERE pinned = 0 AND last_used_at < ?
                """, arguments: [cutoffMs])
        }
    }

    /// 未置顶条目，从旧到新（容量清理的删除顺序）。只取清理决策所需列。
    func unpinnedOldestFirst() async throws -> [RetentionCandidate] {
        try await dbPool.read { db in
            try RetentionCandidate.fetchAll(db, sql: """
                SELECT id, byte_size AS byteSize, blob_path AS blobPath, thumb_path AS thumbPath
                FROM item
                WHERE pinned = 0
                ORDER BY last_used_at ASC, id ASC
                """)
        }
    }

    /// 所有条目 `byte_size` 之和（容量度量）。
    func totalByteSize() async throws -> Int64 {
        try await dbPool.read { db in
            try Int64.fetchOne(db, sql: "SELECT COALESCE(SUM(byte_size), 0) FROM item") ?? 0
        }
    }

    @discardableResult
    func delete(ids: [Int64]) async throws -> Int {
        guard !ids.isEmpty else { return 0 }
        return try await dbPool.write { db in
            try ClipItem.deleteAll(db, keys: ids)
        }
    }

    /// 清空（工具 / 测试用）。
    func deleteAll() async throws {
        _ = try await dbPool.write { db in try ClipItem.deleteAll(db) }
    }

    /// 用户确认清理后才调用。删除提交后再清文件，且在归还 writer 之前完成，
    /// 保证失败回滚不会丢文件，也不误删清理后新捕获的同名资源。
    func clearHistory(blobs: BlobStore) async throws -> Int64 {
        try await dbPool.writeWithoutTransaction { db in
            var paths: [RetentionCandidate] = []
            var lastID: Int64 = 0
            try db.inTransaction {
                lastID = try Int64.fetchOne(db, sql: "SELECT MAX(id) FROM item") ?? 0
                paths = try RetentionCandidate.fetchAll(db, sql: """
                    SELECT id, byte_size AS byteSize, blob_path AS blobPath, thumb_path AS thumbPath
                    FROM item WHERE blob_path IS NOT NULL OR thumb_path IS NOT NULL
                    """)
                try db.execute(sql: "DELETE FROM item")
                return .commit
            }
            for asset in paths {
                if let path = asset.blobPath, Self.isSafeAssetName(path) { blobs.deleteBlob(path) }
                if let path = asset.thumbPath, Self.isSafeAssetName(path) { blobs.deleteThumb(path) }
            }
            return lastID
        }
    }

    // MARK: - 备份

    /// 生成 WAL 安全、紧凑的 SQLite 快照。`VACUUM INTO` 不在事务内执行，
    /// 并放到后台任务，避免阻塞 UI actor。
    func createSnapshot(at destination: URL) async throws {
        try await Task.detached(priority: .utility) { [dbPool] in
            let fileManager = FileManager.default
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            try dbPool.writeWithoutTransaction { db in
                try db.execute(
                    sql: "VACUUM INTO ?",
                    arguments: [destination.path]
                )
            }
        }.value
    }

    /// 合并另一份 Clipstrate 快照。按 `content_hash` 去重，保留本地已有记录，
    /// 新记录沿用原时间戳与置顶状态，并由现有触发器同步 FTS。
    func mergeSnapshot(
        at source: URL, persistAssets: @escaping @Sendable () throws -> Void = {}
    ) async throws -> HistoryMergeResult {
        let importedItems = try await Task.detached(priority: .utility) {
            let sourceQueue = try DatabaseQueue(path: source.path)
            return try sourceQueue.read { db in
                try ClipItem.fetchAll(db)
            }
        }.value

        guard importedItems.allSatisfy(Self.hasSafeAssetPaths) else {
            throw BackupError.invalidArchive
        }

        return try await dbPool.write { db in
            try persistAssets()
            var insertedCount = 0
            var duplicateCount = 0
            for var item in importedItems {
                let exists = try ClipItem
                    .filter(Column("content_hash") == item.contentHash)
                    .fetchCount(db) > 0
                if exists {
                    duplicateCount += 1
                    continue
                }
                item.id = nil
                try item.insert(db)
                insertedCount += 1
            }
            return HistoryMergeResult(
                insertedCount: insertedCount,
                duplicateCount: duplicateCount
            )
        }
    }

    private static func hasSafeAssetPaths(_ item: ClipItem) -> Bool {
        [item.blobPath, item.thumbPath]
            .compactMap { $0 }
            .allSatisfy(isSafeAssetName)
    }

    private static func isSafeAssetName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/")
            && !name.contains("\\") && !name.contains("\0")
    }

    // MARK: - 工具

    static func nowMillis() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000).rounded())
    }
}
