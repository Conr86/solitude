//! SQLite schema and queries. Only the store's worker thread calls these.

use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

use rusqlite::{Connection, OptionalExtension, params};

use crate::error::{CoreError, Result};

/// Each entry upgrades the schema by one version (`PRAGMA user_version`).
/// Never edit a released entry: append a new one.
const MIGRATIONS: &[&str] = &[r#"
    CREATE TABLE workspaces (
        id          TEXT PRIMARY KEY,
        name        TEXT NOT NULL,
        created_at  INTEGER NOT NULL
    );
    CREATE TABLE docs (
        id            TEXT PRIMARY KEY,
        workspace_id  TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
        kind          TEXT NOT NULL CHECK (kind IN ('workspace', 'content')),
        created_at    INTEGER NOT NULL
    );
    CREATE INDEX docs_workspace ON docs(workspace_id);
    -- The latest compacted state of a doc. It already holds the full history.
    CREATE TABLE doc_snapshots (
        doc_id      TEXT PRIMARY KEY REFERENCES docs(id) ON DELETE CASCADE,
        blob        BLOB NOT NULL,
        created_at  INTEGER NOT NULL
    );
    -- Loro updates since that snapshot, in the order they were saved.
    CREATE TABLE doc_updates (
        seq         INTEGER PRIMARY KEY,
        doc_id      TEXT NOT NULL REFERENCES docs(id) ON DELETE CASCADE,
        blob        BLOB NOT NULL,
        created_at  INTEGER NOT NULL
    );
    CREATE INDEX doc_updates_doc ON doc_updates(doc_id, seq);
"#];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DocKind {
    Workspace,
    Content,
}

impl DocKind {
    fn as_str(self) -> &'static str {
        match self {
            DocKind::Workspace => "workspace",
            DocKind::Content => "content",
        }
    }
}

pub struct WorkspaceRow {
    pub id: String,
    pub name: String,
    pub created_at: i64,
}

/// Milliseconds since the Unix epoch.
pub fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_millis() as i64)
}

pub fn open(path: &Path) -> Result<Connection> {
    let mut conn = Connection::open(path)?;
    // First, so a store this version can't read is left exactly as it was.
    check_version(&conn, MIGRATIONS)?;
    conn.pragma_update(None, "journal_mode", "WAL")?;
    // In WAL mode NORMAL can lose the last commits on power loss, never corrupt the file.
    conn.pragma_update(None, "synchronous", "NORMAL")?;
    conn.pragma_update(None, "foreign_keys", true)?;
    migrate(&mut conn, path, MIGRATIONS)?;
    Ok(conn)
}

/// The store's schema version: how many migrations it has had. Fails if it has
/// had more than this version of the app knows about.
fn check_version(conn: &Connection, migrations: &[&str]) -> Result<i64> {
    let found: i64 = conn.pragma_query_value(None, "user_version", |r| r.get(0))?;
    let supported = migrations.len() as i64;
    if found > supported {
        return Err(CoreError::NewerStore { found, supported });
    }
    Ok(found)
}

/// Brings the store up to date. One that already has writing in it is copied
/// first, to `<store>.v<version>.bak` beside it.
fn migrate(conn: &mut Connection, path: &Path, migrations: &[&str]) -> Result<()> {
    let version = check_version(conn, migrations)?;
    if version > 0 && version < migrations.len() as i64 {
        let mut copy = path.as_os_str().to_owned();
        copy.push(format!(".v{version}.bak"));
        let copy = Path::new(&copy);
        // One is only there if an earlier upgrade from this version failed or
        // was undone. The store may have changed since, so copy it again.
        if copy.exists() {
            std::fs::remove_file(copy).map_err(|e| CoreError::Io {
                path: copy.display().to_string(),
                message: e.to_string(),
            })?;
        }
        back_up(conn, copy)?;
    }
    for (i, sql) in migrations.iter().enumerate().skip(version.max(0) as usize) {
        let tx = conn.transaction()?;
        tx.execute_batch(sql)?;
        tx.pragma_update(None, "user_version", i as i64 + 1)?;
        tx.commit()?;
    }
    Ok(())
}

/// Creates a workspace and its (empty) workspace doc.
pub fn insert_workspace(conn: &mut Connection, ws: &WorkspaceRow, doc_id: &str) -> Result<()> {
    let tx = conn.transaction()?;
    tx.execute(
        "INSERT INTO workspaces (id, name, created_at) VALUES (?1, ?2, ?3)",
        params![ws.id, ws.name, ws.created_at],
    )?;
    insert_doc(&tx, doc_id, &ws.id, DocKind::Workspace)?;
    tx.commit()?;
    Ok(())
}

pub fn workspaces(conn: &Connection) -> Result<Vec<WorkspaceRow>> {
    let mut stmt =
        conn.prepare("SELECT id, name, created_at FROM workspaces ORDER BY created_at, id")?;
    let rows = stmt.query_map([], |r| {
        Ok(WorkspaceRow {
            id: r.get(0)?,
            name: r.get(1)?,
            created_at: r.get(2)?,
        })
    })?;
    Ok(rows.collect::<Result<_, _>>()?)
}

pub fn workspace_exists(conn: &Connection, id: &str) -> Result<bool> {
    Ok(conn
        .query_row("SELECT 1 FROM workspaces WHERE id = ?1", [id], |_| Ok(()))
        .optional()?
        .is_some())
}

pub fn insert_doc(conn: &Connection, id: &str, workspace_id: &str, kind: DocKind) -> Result<()> {
    conn.execute(
        "INSERT INTO docs (id, workspace_id, kind, created_at) VALUES (?1, ?2, ?3, ?4)",
        params![id, workspace_id, kind.as_str(), now_ms()],
    )?;
    Ok(())
}

/// Creates content docs that start from a snapshot, all or none.
pub fn insert_content_docs(
    conn: &mut Connection,
    workspace_id: &str,
    docs: &[(String, Vec<u8>)],
) -> Result<()> {
    let tx = conn.transaction()?;
    for (id, snapshot) in docs {
        insert_doc(&tx, id, workspace_id, DocKind::Content)?;
        tx.execute(
            "INSERT INTO doc_snapshots (doc_id, blob, created_at) VALUES (?1, ?2, ?3)",
            params![id, snapshot, now_ms()],
        )?;
    }
    tx.commit()?;
    Ok(())
}

/// Deletes docs and everything stored for them, all or none.
pub fn delete_docs(conn: &mut Connection, ids: &[String]) -> Result<()> {
    let tx = conn.transaction()?;
    for id in ids {
        tx.execute("DELETE FROM docs WHERE id = ?1", [id])?;
    }
    tx.commit()?;
    Ok(())
}

/// A workspace's content docs, oldest first.
pub fn content_docs(conn: &Connection, workspace_id: &str) -> Result<Vec<String>> {
    let mut stmt = conn.prepare(
        "SELECT id FROM docs WHERE workspace_id = ?1 AND kind = 'content' ORDER BY created_at, id",
    )?;
    let ids = stmt.query_map([workspace_id], |r| r.get(0))?;
    Ok(ids.collect::<Result<_, _>>()?)
}

/// The workspace a doc of this kind belongs to, or `None` if there's no such doc.
pub fn doc_workspace(conn: &Connection, id: &str, kind: DocKind) -> Result<Option<String>> {
    Ok(conn
        .query_row(
            "SELECT workspace_id FROM docs WHERE id = ?1 AND kind = ?2",
            params![id, kind.as_str()],
            |r| r.get(0),
        )
        .optional()?)
}

/// The ID of a workspace's workspace doc, or `None` if there's no such workspace.
pub fn workspace_doc(conn: &Connection, workspace_id: &str) -> Result<Option<String>> {
    Ok(conn
        .query_row(
            "SELECT id FROM docs WHERE workspace_id = ?1 AND kind = 'workspace'",
            [workspace_id],
            |r| r.get(0),
        )
        .optional()?)
}

/// Deletes a doc and everything stored for it.
pub fn delete_doc(conn: &Connection, id: &str) -> Result<()> {
    conn.execute("DELETE FROM docs WHERE id = ?1", [id])?;
    Ok(())
}

/// Everything needed to rebuild a doc: its snapshot (if any) followed by its
/// updates in order. Also returns how many of the blobs are updates.
pub fn doc_blobs(conn: &Connection, id: &str) -> Result<(Vec<Vec<u8>>, usize)> {
    let mut blobs: Vec<Vec<u8>> = conn
        .query_row(
            "SELECT blob FROM doc_snapshots WHERE doc_id = ?1",
            [id],
            |r| r.get(0),
        )
        .optional()?
        .into_iter()
        .collect();
    let snapshots = blobs.len();
    let mut stmt = conn.prepare("SELECT blob FROM doc_updates WHERE doc_id = ?1 ORDER BY seq")?;
    for blob in stmt.query_map([id], |r| r.get(0))? {
        blobs.push(blob?);
    }
    let updates = blobs.len() - snapshots;
    Ok((blobs, updates))
}

pub fn append_update(conn: &Connection, id: &str, blob: &[u8]) -> Result<()> {
    conn.execute(
        "INSERT INTO doc_updates (doc_id, blob, created_at) VALUES (?1, ?2, ?3)",
        params![id, blob, now_ms()],
    )?;
    Ok(())
}

pub fn update_count(conn: &Connection, id: &str) -> Result<usize> {
    let count: i64 = conn.query_row(
        "SELECT COUNT(*) FROM doc_updates WHERE doc_id = ?1",
        [id],
        |r| r.get(0),
    )?;
    Ok(count as usize)
}

/// Replaces a doc's snapshot and drops the updates it supersedes, atomically.
pub fn replace_snapshot(conn: &mut Connection, id: &str, blob: &[u8]) -> Result<()> {
    let tx = conn.transaction()?;
    tx.execute(
        "INSERT INTO doc_snapshots (doc_id, blob, created_at) VALUES (?1, ?2, ?3)
         ON CONFLICT (doc_id) DO UPDATE SET blob = excluded.blob, created_at = excluded.created_at",
        params![id, blob, now_ms()],
    )?;
    tx.execute("DELETE FROM doc_updates WHERE doc_id = ?1", [id])?;
    tx.commit()?;
    Ok(())
}

/// Copies the whole database to `path`, which must not exist yet. It's
/// written under a temporary name and renamed when complete, so `path` never
/// holds a partial copy.
pub fn back_up(conn: &Connection, path: &Path) -> Result<()> {
    let io = |message: String| CoreError::Io {
        path: path.display().to_string(),
        message,
    };
    if path.exists() {
        return Err(io("a file with that name already exists".into()));
    }
    let mut partial = path.as_os_str().to_owned();
    partial.push(".partial");
    let partial = std::path::PathBuf::from(partial);
    let _ = std::fs::remove_file(&partial); // left by a crash
    let partial_str = partial
        .to_str()
        .ok_or_else(|| io("the path isn't valid UTF-8".into()))?;
    conn.execute("VACUUM INTO ?1", [partial_str])?;
    std::fs::rename(&partial, path).map_err(|e| io(e.to_string()))
}

#[cfg(test)]
mod tests {
    use super::*;

    const UPGRADE: &str = "ALTER TABLE workspaces ADD COLUMN colour TEXT;";

    fn version(conn: &Connection) -> i64 {
        conn.pragma_query_value(None, "user_version", |r| r.get(0))
            .unwrap()
    }

    /// A current store with one workspace, and the folder it's in.
    fn store() -> (tempfile::TempDir, std::path::PathBuf) {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("solitude.db");
        let ws = WorkspaceRow {
            id: "w".into(),
            name: "Novel".into(),
            created_at: 0,
        };
        insert_workspace(&mut open(&path).unwrap(), &ws, "d").unwrap();
        (dir, path)
    }

    fn files(dir: &tempfile::TempDir) -> usize {
        std::fs::read_dir(dir.path()).unwrap().count()
    }

    #[test]
    fn a_newer_store_is_refused_and_left_alone() {
        let (dir, path) = store();
        let newer = MIGRATIONS.len() as i64 + 1;
        Connection::open(&path)
            .unwrap()
            .pragma_update(None, "user_version", newer)
            .unwrap();
        let before = std::fs::read(&path).unwrap();

        let error = open(&path).err().unwrap();
        assert!(matches!(error, CoreError::NewerStore { found, .. } if found == newer));
        assert_eq!(std::fs::read(&path).unwrap(), before);
        assert_eq!(files(&dir), 1);
    }

    #[test]
    fn a_store_is_copied_before_it_is_upgraded() {
        let (dir, path) = store();
        let from = MIGRATIONS.len() as i64;
        let copy = dir.path().join(format!("solitude.db.v{from}.bak"));
        std::fs::write(&copy, "left by a failed upgrade").unwrap();

        let migrations = [MIGRATIONS, &[UPGRADE]].concat();
        let mut conn = open(&path).unwrap();
        migrate(&mut conn, &path, &migrations).unwrap();
        assert_eq!(version(&conn), from + 1);

        let copy = Connection::open(&copy).unwrap();
        assert_eq!(version(&copy), from);
        assert_eq!(workspaces(&copy).unwrap()[0].name, "Novel");
    }

    #[test]
    fn a_failed_upgrade_keeps_the_writing() {
        let (_dir, path) = store();
        let migrations = [MIGRATIONS, &[UPGRADE, "not sql"]].concat();
        let mut conn = open(&path).unwrap();
        assert!(migrate(&mut conn, &path, &migrations[..]).is_err());
        // The step that worked stays; the one that failed is rolled back.
        assert_eq!(version(&conn), MIGRATIONS.len() as i64 + 1);
        assert_eq!(workspaces(&conn).unwrap()[0].name, "Novel");
    }

    #[test]
    fn a_new_or_current_store_is_not_copied() {
        let (dir, path) = store();
        drop(open(&path).unwrap());
        assert_eq!(files(&dir), 1);
    }
}
