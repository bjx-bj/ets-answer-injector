import Foundation
import SQLite3

/// 只读诊断 + 受控写入。E听说 的"作答完成"状态在 SQLite 里，
/// 但字段语义得先用真实行确认，所以这里把表结构、行数、样本都打出来。
final class DBInspector {

    private let dbPath: String
    private let dryRun: Bool

    init(dbPath: String, dryRun: Bool) {
        self.dbPath = dbPath
        self.dryRun = dryRun
    }

    private func open(_ flags: Int32) -> OpaquePointer? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, flags, nil) == SQLITE_OK else { return nil }
        return db
    }

    // MARK: - 诊断

    func tables() -> [String] {
        guard let db = open(SQLITE_OPEN_READONLY) else { return [] }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name", -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 0) { out.append(String(cString: c)) }
        }
        return out
    }

    func columns(of table: String) -> [String] {
        guard let db = open(SQLITE_OPEN_READONLY) else { return [] }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table))", -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 1) { out.append(String(cString: c)) }
        }
        return out
    }

    func rowCount(of table: String) -> Int {
        guard let db = open(SQLITE_OPEN_READONLY) else { return -1 }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM \(table)", -1, &stmt, nil) == SQLITE_OK else { return -1 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : -1
    }

    /// 打印前 limit 行，只挑有意义的列
    func dumpRows(_ table: String, columns wanted: [String], limit: Int = 3) {
        guard let db = open(SQLITE_OPEN_READONLY) else { return }
        defer { sqlite3_close(db) }
        let existing = Set(self.columns(of: table))
        let use = wanted.filter { existing.contains($0) }
        guard !use.isEmpty else { return }

        let sql = "SELECT \(use.joined(separator: ",")) FROM \(table) LIMIT \(limit)"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }

        var index = 0
        while sqlite3_step(stmt) == SQLITE_ROW {
            index += 1
            var pairs: [String] = []
            for (i, name) in use.enumerated() {
                let value = sqlite3_column_text(stmt, Int32(i)).map { String(cString: $0) } ?? "NULL"
                pairs.append("\(name)=\(value.prefix(40))")
            }
            log("     [\(index)] " + pairs.joined(separator: " "))
        }
        if index == 0 { log("     （无行）") }
    }

    func report() {
        log("本地库：" + dbPath)
        let names = tables()
        log("表（\(names.count)）：" + names.joined(separator: ", "))
        for table in ["paperFile", "paperQuest", "homework", "homeworkQuest", "paperUserRecord"] where names.contains(table) {
            log("  \(table)：\(rowCount(of: table)) 行")
            switch table {
            case "paperFile":
                dumpRows(table, columns: ["resourceId", "paperId", "fileName", "templateId", "newStruct", "evalStatus", "completion", "score", "maxScore"])
            case "paperQuest", "homeworkQuest":
                dumpRows(table, columns: ["resourceId", "paperId", "questId", "finishTime", "score", "maxScore", "result", "isSync", "xmlName", "recordName"])
            case "homework":
                dumpRows(table, columns: ["homeworkId", "resourceId", "paperId", "fileName", "evalStatus", "completion"])
            default:
                dumpRows(table, columns: columns(of: table).prefix(6).map { $0 })
            }
        }
    }

    // MARK: - 标记完成

    /// 把所有"未完成"的题置为已完成。E听说 的列表/详情主要看 finishTime 与 score，
    /// 这里一起写，并把 isSync 置 0 让 App 自己回传。
    @discardableResult
    func markAllFinished() -> Int {
        var changed = 0
        let statements: [(String, String)] = [
            ("paperQuest", """
             UPDATE paperQuest
                SET finishTime = CAST(strftime('%s','now') AS INTEGER),
                    score = COALESCE(maxScore, 0),
                    result = CASE WHEN result IS NULL OR result = '' THEN 'injected' ELSE result END,
                    isSync = 0
              WHERE finishTime IS NULL OR finishTime = 0
             """),
            ("homeworkQuest", """
             UPDATE homeworkQuest
                SET finishTime = CAST(strftime('%s','now') AS INTEGER),
                    score = COALESCE(maxScore, 0),
                    result = CASE WHEN result IS NULL OR result = '' THEN 'injected' ELSE result END,
                    isSync = 0
              WHERE finishTime IS NULL OR finishTime = 0
             """),
            ("paperFile", "UPDATE paperFile SET completion = 1, evalStatus = 1, score = COALESCE(maxScore, score) WHERE completion IS NULL OR completion < 1"),
            ("homework", "UPDATE homework SET completion = 1, evalStatus = 1, score = COALESCE(maxScore, score) WHERE completion IS NULL OR completion < 1"),
        ]

        let existing = Set(tables())
        guard let db = open(dryRun ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE) else {
            log("打不开数据库（\(dbPath)）")
            return 0
        }
        defer { sqlite3_close(db) }

        for (table, sql) in statements where existing.contains(table) {
            if dryRun {
                let n = rowCount(of: table)
                log("[dry-run] \(table)：将更新未完成行（表内 \(n) 行）")
                continue
            }
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_DONE {
                let n = Int(sqlite3_changes(db))
                changed += n
                logf("%@：更新 %ld 行", table, n)
            } else {
                log("\(table) 更新失败：\(String(cString: sqlite3_errmsg(db)))")
            }
            sqlite3_finalize(stmt)
        }
        return changed
    }
}
