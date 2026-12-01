import Foundation
import OracleNIO

/// Oracle tablespace usage, and the storage changes (grow a datafile, add a datafile). Reading needs the DBA views
/// (SELECT_CATALOG_ROLE is enough); changing needs ALTER DATABASE / ALTER TABLESPACE (or SYSDBA).
extension OracleDirect {
    static let storageGrantHint = "This Oracle user cannot read the DBA views the Tablespaces screen needs. Grant it: "
        + "GRANT SELECT_CATALOG_ROLE TO <user>;  (or SELECT on dba_tablespaces, dba_data_files, dba_free_space, dba_temp_files, "
        + "dba_temp_free_space and v_$temp_space_header)."

    /// Permanent and undo tablespaces from the data files and free space, temporary ones from the tempfiles.
    /// "Max" counts autoextend headroom, so a tablespace that can still grow is not reported as full.
    static let tablespacesSQL = """
    SELECT t.tablespace_name AS TS, t.contents AS CONTENTS, t.status AS STATUS, t.block_size AS BLOCK_SIZE, t.bigfile AS BIGFILE,
           NVL(f.alloc, 0) AS ALLOC, NVL(f.maxb, 0) AS MAXB, NVL(fr.free, 0) AS FREEB
      FROM dba_tablespaces t
      LEFT JOIN (SELECT tablespace_name, SUM(bytes) alloc,
                        SUM(CASE WHEN autoextensible = 'YES' THEN GREATEST(maxbytes, bytes) ELSE bytes END) maxb
                   FROM dba_data_files GROUP BY tablespace_name) f ON f.tablespace_name = t.tablespace_name
      LEFT JOIN (SELECT tablespace_name, SUM(bytes) free FROM dba_free_space GROUP BY tablespace_name) fr
             ON fr.tablespace_name = t.tablespace_name
     WHERE t.contents <> 'TEMPORARY'
    UNION ALL
    SELECT t.tablespace_name, t.contents, t.status, t.block_size, t.bigfile, NVL(f.alloc, 0), NVL(f.maxb, 0), NVL(tf.free, 0)
      FROM dba_tablespaces t
      LEFT JOIN (SELECT tablespace_name, SUM(bytes) alloc,
                        SUM(CASE WHEN autoextensible = 'YES' THEN GREATEST(maxbytes, bytes) ELSE bytes END) maxb
                   FROM dba_temp_files GROUP BY tablespace_name) f ON f.tablespace_name = t.tablespace_name
      LEFT JOIN (SELECT tablespace_name, SUM(bytes_free) free FROM v$temp_space_header GROUP BY tablespace_name) tf
             ON tf.tablespace_name = t.tablespace_name
     WHERE t.contents = 'TEMPORARY'
    """

    static func tablespaces(_ db: DirectDatabase, password: String) async throws -> [TablespaceInfo] {
        do {
            return try await withConnection(db, password: password) { conn in
                try await rows(conn, tablespacesSQL).map { r in
                    TablespaceInfo(name: try r["TS"].decode(String.self), contents: try r["CONTENTS"].decode(String.self),
                                   status: try r["STATUS"].decode(String.self), blockSize: try r["BLOCK_SIZE"].decode(Int.self),
                                   bigfile: try r["BIGFILE"].decode(String.self) == "YES",
                                   allocatedBytes: try r["ALLOC"].decode(Int64.self), maxBytes: try r["MAXB"].decode(Int64.self),
                                   freeBytes: try r["FREEB"].decode(Int64.self))
                }
            }
        } catch where isMissingPrivilege(error) {
            throw BackendError.invalid(storageGrantHint)
        }
    }

    static func datafiles(_ db: DirectDatabase, password: String, tablespace: String) async throws -> [DataFileInfo] {
        do {
            return try await withConnection(db, password: password) { conn in
                let data: OracleStatement = """
                SELECT f.file_id AS FILE_ID, f.file_name AS FILE_NAME, f.bytes AS BYTES, f.maxbytes AS MAXBYTES,
                       f.autoextensible AS AUTOEXT, f.increment_by * t.block_size AS NEXT_BYTES, f.status AS STATUS, NVL(fr.free, 0) AS FREEB
                  FROM dba_data_files f
                  JOIN dba_tablespaces t ON t.tablespace_name = f.tablespace_name
                  LEFT JOIN (SELECT file_id, SUM(bytes) free FROM dba_free_space GROUP BY file_id) fr ON fr.file_id = f.file_id
                 WHERE f.tablespace_name = \(tablespace)
                 ORDER BY f.file_id
                """
                let temp: OracleStatement = """
                SELECT f.file_id AS FILE_ID, f.file_name AS FILE_NAME, f.bytes AS BYTES, f.maxbytes AS MAXBYTES,
                       f.autoextensible AS AUTOEXT, f.increment_by * t.block_size AS NEXT_BYTES, f.status AS STATUS, NVL(h.free, 0) AS FREEB
                  FROM dba_temp_files f
                  JOIN dba_tablespaces t ON t.tablespace_name = f.tablespace_name
                  LEFT JOIN (SELECT file_id, SUM(bytes_free) free FROM v$temp_space_header GROUP BY file_id) h ON h.file_id = f.file_id
                 WHERE f.tablespace_name = \(tablespace)
                 ORDER BY f.file_id
                """
                var out: [DataFileInfo] = []
                for (statement, isTemp) in [(data, false), (temp, true)] {
                    for try await row in try await conn.execute(statement, logger: logger) {
                        let r = row.makeRandomAccess()
                        let bytes = try r["BYTES"].decode(Int64.self)
                        let auto = try r["AUTOEXT"].decode(String.self) == "YES"
                        out.append(DataFileInfo(id: try r["FILE_ID"].decode(Int.self), name: try r["FILE_NAME"].decode(String.self), isTemp: isTemp,
                                                bytes: bytes, maxBytes: auto ? try r["MAXBYTES"].decode(Int64.self) : bytes, autoextend: auto,
                                                nextBytes: auto ? try r["NEXT_BYTES"].decode(Int64.self) : 0,
                                                freeBytes: try r["FREEB"].decode(Int64.self), status: try r["STATUS"].decode(String.self)))
                    }
                }
                return out
            }
        } catch where isMissingPrivilege(error) {
            throw BackendError.invalid(storageGrantHint)
        }
    }

    /// Runs one validated storage statement and returns it. Nothing else is ever executed here.
    static func apply(_ db: DirectDatabase, password: String, change: StorageChange) async throws -> String {
        guard change.isWellFormed else { throw BackendError.invalid("That statement is not one this screen builds, so it was not run.") }
        return try await withConnection(db, password: password) { conn in
            _ = try await rows(conn, change.sql)
            return change.script
        }
    }
}
