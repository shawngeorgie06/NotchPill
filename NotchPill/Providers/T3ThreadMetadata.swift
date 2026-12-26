import Foundation
import SQLite3

/// T3 projects its thread title and provider binding into a local SQLite store.
/// Query exact thread/session identities without reading conversation records.
struct T3ThreadMetadata: Equatable {
    let threadID: String
    let title: String
    let isSubagent: Bool
    static let hostBundleID = "com.t3tools.t3code"
    static let localDatabase = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".t3/userdata/statev2.sqlite")

    enum ResolveResult: Equatable {
        case found(T3ThreadMetadata)
        case notFound
        case unavailable
    }

    enum MCPApprovalState: Equatable {
        case pending
        case resolved
        case absent
        case unavailable
    }

    static func resolveState(sessionID: String?, agent: DevReadyAlert.KnownAgent?,
                             database: URL = localDatabase) -> ResolveResult {
        guard let sessionID, !sessionID.isEmpty else { return .notFound }
        let sql: String
        let parameters: [String]
        if sessionID.hasPrefix("thread:delegated-task:") || sessionID.hasPrefix("mcp:launch:") {
            sql = """
                SELECT thread_id, title,
                    CASE WHEN json_valid(payload_json)
                        THEN json_extract(payload_json, '$.lineage.relationshipToParent') END
                FROM orchestration_v2_projection_threads
                WHERE thread_id = ? AND deleted_at IS NULL
                """
            parameters = [sessionID]
        } else {
            let driver: String
            switch agent {
            case .codex: driver = "codex"
            case .claudeCode: driver = "claudeAgent"
            case .cursor: driver = "cursor"
            default: return .notFound
            }
            sql = """
                SELECT DISTINCT t.thread_id, t.title,
                    CASE WHEN json_valid(t.payload_json)
                        THEN json_extract(t.payload_json, '$.lineage.relationshipToParent') END
                FROM orchestration_v2_projection_provider_threads p
                JOIN orchestration_v2_projection_threads t ON t.thread_id = p.thread_id
                WHERE p.driver = ? AND t.deleted_at IS NULL AND
                    CASE WHEN json_valid(p.payload_json)
                        THEN json_extract(p.payload_json, '$.nativeThreadRef.nativeId') END = ?
                LIMIT 2
                """
            parameters = [driver, sessionID]
        }
        guard let rows = query(sql, parameters: parameters, database: database) else {
            return .unavailable
        }
        guard rows.count == 1, let row = rows.first else { return .notFound }
        return .found(Self(threadID: row[0], title: row[1], isSubagent: row[2] == "subagent"))
    }

    static func resolve(sessionID: String?, agent: DevReadyAlert.KnownAgent?,
                        database: URL = localDatabase) -> Self? {
        if case .found(let metadata) = resolveState(sessionID: sessionID, agent: agent, database: database) {
            return metadata
        }
        return nil
    }

    /// A tool permission hook can run before T3 decides whether a human must
    /// answer. Its runtime request is the record of an actual pending prompt.
    func mcpApprovalState(turnID: String?, receivedAt: TimeInterval?,
                          database: URL = localDatabase) -> MCPApprovalState {
        let sql = """
            SELECT r.status FROM orchestration_v2_projection_runtime_requests r
            LEFT JOIN orchestration_v2_projection_provider_turns p USING (provider_turn_id)
            WHERE r.thread_id = ?
                AND r.kind = 'mcp-elicitation'
                AND (? = '' OR r.provider_turn_id IS NULL OR
                    CASE WHEN json_valid(p.payload_json)
                        THEN json_extract(p.payload_json, '$.nativeTurnRef.nativeId') END = ?)
                AND (? = '0.0' OR (julianday(r.created_at) - 2440587.5) * 86400 >= CAST(? AS REAL) - 3)
            ORDER BY CASE WHEN r.status = 'pending' THEN 0 ELSE 1 END
            LIMIT 1
            """
        let turn = turnID ?? ""
        let stamp = String(receivedAt ?? 0)
        guard let rows = Self.query(sql, parameters: [threadID, turn, turn, stamp, stamp], database: database) else {
            return .unavailable
        }
        guard let status = rows.first?.first else { return .absent }
        return status == "pending" ? .pending : .resolved
    }

    func pendingMCPApproval(turnID: String?, receivedAt: TimeInterval?,
                            database: URL = localDatabase) -> Bool? {
        switch mcpApprovalState(turnID: turnID, receivedAt: receivedAt, database: database) {
        case .pending: return true
        case .resolved, .absent: return false
        case .unavailable: return nil
        }
    }

    private static func query(_ sql: String, parameters: [String], database: URL) -> [[String]]? {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            return nil
        }
        sqlite3_busy_timeout(db, 25)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        for (index, value) in parameters.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        var rows: [[String]] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                rows.append((0..<sqlite3_column_count(statement)).map { column in
                    sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
                })
            case SQLITE_DONE: return rows
            default: return nil
            }
        }
    }
}
