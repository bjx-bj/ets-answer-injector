import Foundation
import SQLite3

/// 本地库直改（`paperQuest` / `homeworkQuest`）。
///
/// 注意语义：`isSync = 0` 是「待同步」，服务端评测结果回来后会覆盖 `score/result`。
/// 所以这里的改分是**本地显示 + 触发重新上传**用的，真正决定分数的仍是提交上去的
/// 作答内容（见 AnswerWriter）。
final class DBPatcher {

    private let documents: String
    private let dryRun: Bool

    init(documents: String, dryRun: Bool) {
        self.documents = documents
        self.dryRun = dryRun
    }

    func databaseFiles() -> [String] {
        let fm = FileManager.default
        var result: [String] = []
        if let children = try? fm.contentsOfDirectory(atPath: documents) {
            for child in children {
                let path = documents + "/" + child
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: path, isDirectory: &isDir) else { continue }
                if isDir.boolValue {
                    if let inner = try? fm.contentsOfDirectory(atPath: path) {
                        for file in inner where file.hasSuffix(".db") || file.hasSuffix(".sqlite") {
                            result.append(path + "/" + file)
                        }
                    }
                } else if child.hasSuffix(".db") || child.hasSuffix(".sqlite") {
                    result.append(path)
                }
            }
        }
        return result
    }

    func listTables(in dbPath: String) -> [String] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db = db else {
            return []
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        var tables: [String] = []
        if sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type='table'", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let c = sqlite3_column_text(stmt, 0) { tables.append(String(cString: c)) }
            }
        }
        sqlite3_finalize(stmt)
        return tables.sorted()
    }

    /// 把指定表的 score 拉满，并置为待同步。
    @discardableResult
    func forceFullScore(in dbPath: String, tables: [String] = ["paperQuest", "homeworkQuest", "paperHistory", "homeworkHistory"]) -> Int {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db = db else {
            log("打不开数据库：\(dbPath)")
            return 0
        }
        defer { sqlite3_close(db) }

        if !dryRun { backup(dbPath) }

        var changed = 0
        let existing = Set(listTables(in: dbPath))
        for table in tables where existing.contains(table) {
            let sql = """
            UPDATE \(table)
               SET score = maxScore,
                   result = 'injected',
                   isSync = 0
             WHERE score IS NOT NULL
               AND maxScore IS NOT NULL
               AND score < maxScore
            """
            if dryRun {
                log("[dry-run] \(table): UPDATE score=maxScore, isSync=0")
                continue
            }
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_DONE {
                changed += Int(sqlite3_changes(db))
                logf("%@: %ld 行改分", table, Int(sqlite3_changes(db)))
            } else {
                log("\(table) 改分失败：\(String(cString: sqlite3_errmsg(db)))")
            }
            sqlite3_finalize(stmt)
        }
        return changed
    }

    /// 把 result 字段指向标准答案（部分题型直接以 result 字段上报作答）。
    @discardableResult
    func injectResults(in dbPath: String, index: AnswerIndex) -> Int {
        guard !index.answers.isEmpty else { return 0 }
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db = db else { return 0 }
        defer { sqlite3_close(db) }

        let tables = Set(listTables(in: dbPath))
        var total = 0
        for table in ["paperQuest", "homeworkQuest"] where tables.contains(table) {
            for (questID, answer) in index.answers {
                if dryRun {
                    log("[dry-run] \(table).\(questID) -> \(answer.prefix(20))")
                    continue
                }
                let sql = "UPDATE \(table) SET result = ?, isSync = 0 WHERE questId = ?"
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { continue }
                sqlite3_bind_text(stmt, 1, answer, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, questID, -1, SQLITE_TRANSIENT)
                if sqlite3_step(stmt) == SQLITE_DONE {
                    total += Int(sqlite3_changes(db))
                }
                sqlite3_finalize(stmt)
            }
        }
        return total
    }

    private func backup(_ path: String) {
        let fm = FileManager.default
        let stamp = Int(Date().timeIntervalSince1970)
        let root = documents + "/.injector_backup/\(stamp)"
        try? fm.createDirectory(atPath: root, withIntermediateDirectories: true)
        let dest = root + "/" + (path as NSString).lastPathComponent
        if !fm.fileExists(atPath: dest) {
            try? fm.copyItem(atPath: path, toPath: dest)
            log("已备份数据库 → \(dest)")
        }
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
