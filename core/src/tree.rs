//! A workspace's tree of folders, projects, worlds and documents, held in the
//! workspace doc's `LoroTree`. The rules of the domain model are enforced
//! here, so no client can build a tree they forbid.

use std::sync::Arc;

use loro::{LoroMap, LoroTree, LoroValue, TreeID, TreeParentId, ValueOrContainer};

use crate::db::{self, DocKind};
use crate::doc::PersistedDoc;
use crate::error::{CoreError, Result};
use crate::store::new_id;
use crate::worker;

/// The `LoroTree` in a workspace doc.
const NODES: &str = "nodes";

const KIND: &str = "kind";
const TITLE: &str = "title";
const DOC_ID: &str = "doc_id";
const IN_MANUSCRIPT: &str = "in_manuscript";
const WORLD: &str = "world";
const CREATED_AT: &str = "created_at";

/// What a node is. See the domain model in docs/ARCHITECTURE.md.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum NodeKind {
    /// Plain grouping. Inside a project it can be left out of the manuscript.
    Folder,
    /// A story, with a manuscript. Never inside a project or a world.
    Project,
    /// Reference material shared by projects. Never inside a project or a world.
    World,
    /// A piece of writing: the only kind with text, and never a parent.
    Document,
}

impl NodeKind {
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            NodeKind::Folder => "folder",
            NodeKind::Project => "project",
            NodeKind::World => "world",
            NodeKind::Document => "document",
        }
    }

    fn parse(s: &str) -> Option<Self> {
        Some(match s {
            "folder" => NodeKind::Folder,
            "project" => NodeKind::Project,
            "world" => NodeKind::World,
            "document" => NodeKind::Document,
            _ => return None,
        })
    }

    /// Projects and worlds: the kinds that can't be nested in each other.
    fn is_container(self) -> bool {
        matches!(self, NodeKind::Project | NodeKind::World)
    }
}

/// One node, as the sidebar shows it.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct Node {
    /// The node's tree ID. Stable for the node's life, across moves.
    pub id: String,
    /// The parent's tree ID, or `None` at the top level.
    pub parent: Option<String>,
    pub kind: NodeKind,
    pub title: String,
    /// The content doc to open, for a document.
    pub doc_id: Option<String>,
    /// The stored flag, on folders and documents. It only matters inside a project.
    pub in_manuscript: bool,
    /// Whether this document is part of its project's manuscript: it is inside a
    /// project, and it and every folder between it and the project have the flag.
    pub manuscript: bool,
    /// A project's world, if it links to one that still exists.
    pub world: Option<String>,
}

/// A workspace's tree. Edits save themselves, like a `Document`'s.
///
/// Every method takes and returns tree IDs as strings. A tree ID that names a
/// deleted node is treated as unknown.
#[derive(uniffi::Object)]
pub struct WorkspaceTree {
    pub(crate) doc: Arc<PersistedDoc>,
    pub(crate) tree: LoroTree,
}

impl WorkspaceTree {
    pub fn new(doc: Arc<PersistedDoc>) -> Self {
        let tree = doc.loro.get_tree(NODES);
        // Ordered siblings. A per-load setting: Loro doesn't store it.
        tree.enable_fractional_index(0);
        Self { doc, tree }
    }
}

#[uniffi::export]
impl WorkspaceTree {
    pub fn workspace_id(&self) -> String {
        self.doc.workspace_id.clone()
    }

    /// Every node, parents before children, siblings in order.
    pub fn nodes(&self) -> Vec<Node> {
        let mut out = Vec::new();
        self.collect(TreeParentId::Root, &mut out);
        out
    }

    /// Creates a node at `index` among `parent`'s children (`None`: the top
    /// level). An index past the end puts it last. A document also gets a new,
    /// empty content doc. Returns the new node's tree ID.
    pub async fn create(
        &self,
        kind: NodeKind,
        title: String,
        parent: Option<String>,
        index: u64,
    ) -> Result<String> {
        let parent = parent.map(|p| self.live(&p)).transpose()?;
        self.check_parent(kind, false, parent)?;

        let doc_id = if kind == NodeKind::Document {
            let (id, ws) = (new_id(), self.doc.workspace_id.clone());
            let row = id.clone();
            worker::run(&self.doc.tx, move |w| {
                db::insert_doc(&w.conn, &row, &ws, DocKind::Content)
            })
            .await?;
            Some(id)
        } else {
            None
        };
        // The tree may have changed while the row was written.
        let node = self
            .check_parent(kind, false, parent)
            .and_then(|()| self.insert(kind, &title, parent, index, doc_id.as_deref()));
        if let (Err(_), Some(id)) = (&node, doc_id) {
            // Don't leave a content doc that nothing names.
            let _ = worker::run(&self.doc.tx, move |w| db::delete_doc(&w.conn, &id)).await;
        }
        node.map(|id| id.to_string())
    }

    pub fn rename(&self, id: String, title: String) -> Result<()> {
        let id = self.live(&id)?;
        self.meta(id)?.insert(TITLE, title).map_err(loro_err)?;
        self.edited();
        Ok(())
    }

    /// Includes a folder or document in its project's manuscript, or leaves it out.
    pub fn set_in_manuscript(&self, id: String, in_manuscript: bool) -> Result<()> {
        let id = self.live(&id)?;
        match self.kind(id) {
            NodeKind::Folder | NodeKind::Document => {}
            _ => return not_allowed("only folders and documents can be in a manuscript"),
        }
        self.meta(id)?
            .insert(IN_MANUSCRIPT, in_manuscript)
            .map_err(loro_err)?;
        self.edited();
        Ok(())
    }

    /// Links a project to a world, or unlinks it (`None`).
    pub fn set_world(&self, project: String, world: Option<String>) -> Result<()> {
        let project = self.live(&project)?;
        if self.kind(project) != NodeKind::Project {
            return not_allowed("only a project can link to a world");
        }
        let meta = self.meta(project)?;
        match world {
            Some(world) => {
                let world = self.live(&world)?;
                if self.kind(world) != NodeKind::World {
                    return not_allowed("a project can only link to a world");
                }
                meta.insert(WORLD, world.to_string()).map_err(loro_err)?;
            }
            None => meta.delete(WORLD).map_err(loro_err)?,
        }
        self.edited();
        Ok(())
    }

    /// Whether `create(kind, …, parent, …)` would be allowed.
    pub fn can_create(&self, kind: NodeKind, parent: Option<String>) -> bool {
        match parent.map(|p| self.live(&p)).transpose() {
            Ok(parent) => self.check_parent(kind, false, parent).is_ok(),
            Err(_) => false,
        }
    }

    /// Whether `move_node(id, parent, …)` would be allowed.
    pub fn can_move(&self, id: String, parent: Option<String>) -> bool {
        self.check_move(&id, parent.as_deref()).is_ok()
    }

    /// Moves a node to `index` among `parent`'s children, counted as if it had
    /// already left its old place: `index` is where it ends up. An index past
    /// the end puts it last.
    pub fn move_node(&self, id: String, parent: Option<String>, index: u64) -> Result<()> {
        let (id, parent) = self.check_move(&id, parent.as_deref())?;
        let parent_id = TreeParentId::from(parent);
        let mut siblings = self.tree.children(parent_id).unwrap_or_default();
        siblings.retain(|&s| s != id);
        let index = (index as usize).min(siblings.len());
        self.tree.mov_to(id, parent, index).map_err(loro_err)?;
        self.edited();
        Ok(())
    }

    /// Deletes a node and everything under it. Their content docs are kept,
    /// so history can bring them back.
    pub fn delete(&self, id: String) -> Result<()> {
        let id = self.live(&id)?;
        self.tree.delete(id).map_err(loro_err)?;
        self.edited();
        Ok(())
    }

    /// Gives every content doc in the workspace that no node names (not even
    /// a deleted one) a document node at the end of the top level, titled
    /// "Untitled". Returns how many it adopted.
    pub async fn adopt_orphans(&self) -> Result<u64> {
        let ws = self.doc.workspace_id.clone();
        let docs = worker::run(&self.doc.tx, move |w| db::content_docs(&w.conn, &ws)).await?;
        let named: std::collections::HashSet<String> = self
            .tree
            .nodes()
            .into_iter()
            .filter_map(|id| self.meta(id).ok().and_then(|m| string(&m, DOC_ID)))
            .collect();
        let mut adopted = 0;
        for doc_id in docs.iter().filter(|d| !named.contains(*d)) {
            self.insert(NodeKind::Document, "Untitled", None, u64::MAX, Some(doc_id))?;
            adopted += 1;
        }
        Ok(adopted)
    }
}

impl WorkspaceTree {
    pub(crate) fn edited(&self) {
        self.doc.loro.commit();
        self.doc.edited();
    }

    fn collect(&self, parent: TreeParentId, out: &mut Vec<Node>) {
        let parent_str = match parent {
            TreeParentId::Node(p) => Some(p.to_string()),
            _ => None,
        };
        for id in self.tree.children(parent).unwrap_or_default() {
            let Ok(meta) = self.meta(id) else { continue };
            let kind = self.kind(id);
            let in_manuscript = flag(&meta, IN_MANUSCRIPT);
            let world = (kind == NodeKind::Project)
                .then(|| string(&meta, WORLD))
                .flatten()
                .filter(|w| self.live(w).is_ok_and(|w| self.kind(w) == NodeKind::World));
            let manuscript = kind == NodeKind::Document && self.in_manuscript(id);
            out.push(Node {
                id: id.to_string(),
                parent: parent_str.clone(),
                kind,
                title: string(&meta, TITLE).unwrap_or_default(),
                doc_id: string(&meta, DOC_ID),
                in_manuscript,
                manuscript,
                world,
            });
            self.collect(TreeParentId::Node(id), out);
        }
    }

    /// Whether a node and every folder above it up to a project are flagged.
    fn in_manuscript(&self, id: TreeID) -> bool {
        let mut node = id;
        loop {
            match self.meta(node) {
                Ok(m) if flag(&m, IN_MANUSCRIPT) => {}
                _ => return false,
            }
            match self.tree.parent(node) {
                Some(TreeParentId::Node(p)) if self.kind(p) == NodeKind::Project => return true,
                Some(TreeParentId::Node(p)) => node = p,
                _ => return false,
            }
        }
    }

    /// Inserts a node and saves. Folders and documents inside a project start
    /// in its manuscript.
    fn insert(
        &self,
        kind: NodeKind,
        title: &str,
        parent: Option<TreeID>,
        index: u64,
        doc_id: Option<&str>,
    ) -> Result<TreeID> {
        let in_project = parent.is_some_and(|p| self.enclosing(p) == Some(NodeKind::Project));
        let id = self.insert_uncommitted(kind, title, parent, index, doc_id, in_project)?;
        self.edited();
        Ok(id)
    }

    /// Inserts a node without committing, so a batch of them (an import)
    /// becomes one change.
    pub(crate) fn insert_uncommitted(
        &self,
        kind: NodeKind,
        title: &str,
        parent: Option<TreeID>,
        index: u64,
        doc_id: Option<&str>,
        in_manuscript: bool,
    ) -> Result<TreeID> {
        let count = self
            .tree
            .children_num(TreeParentId::from(parent))
            .unwrap_or(0);
        let id = self
            .tree
            .create_at(parent, (index as usize).min(count))
            .map_err(loro_err)?;
        let meta = self.meta(id)?;
        let set = || -> loro::LoroResult<()> {
            meta.insert(KIND, kind.as_str())?;
            meta.insert(TITLE, title)?;
            meta.insert(CREATED_AT, db::now_ms())?;
            if let Some(doc_id) = doc_id {
                meta.insert(DOC_ID, doc_id)?;
            }
            if matches!(kind, NodeKind::Folder | NodeKind::Document) {
                meta.insert(IN_MANUSCRIPT, in_manuscript)?;
            }
            Ok(())
        };
        set().map_err(loro_err)?;
        Ok(id)
    }

    /// Parses a tree ID and checks it names a node that isn't deleted.
    pub(crate) fn live(&self, id: &str) -> Result<TreeID> {
        let tree_id = TreeID::try_from(id).map_err(|_| CoreError::InvalidId { id: id.into() })?;
        if self.tree.contains(tree_id) && self.tree.is_node_deleted(&tree_id) == Ok(false) {
            Ok(tree_id)
        } else {
            Err(CoreError::NotFound { id: id.into() })
        }
    }

    fn meta(&self, id: TreeID) -> Result<LoroMap> {
        self.tree.get_meta(id).map_err(loro_err)
    }

    /// A node's kind. One with a missing or unknown kind (from a newer
    /// version, say) is shown as a folder, which can hold anything.
    pub(crate) fn kind(&self, id: TreeID) -> NodeKind {
        self.meta(id)
            .ok()
            .and_then(|m| string(&m, KIND))
            .and_then(|k| NodeKind::parse(&k))
            .unwrap_or(NodeKind::Folder)
    }

    /// The project or world that `id` is, or is inside, if any.
    fn enclosing(&self, id: TreeID) -> Option<NodeKind> {
        let mut node = id;
        loop {
            let kind = self.kind(node);
            if kind.is_container() {
                return Some(kind);
            }
            match self.tree.parent(node) {
                Some(TreeParentId::Node(p)) => node = p,
                _ => return None,
            }
        }
    }

    /// Whether `id`'s subtree (itself included) holds a project or a world.
    fn holds_container(&self, id: TreeID) -> bool {
        self.kind(id).is_container()
            || self
                .tree
                .children(TreeParentId::Node(id))
                .unwrap_or_default()
                .into_iter()
                .any(|c| self.holds_container(c))
    }

    /// Checks that a node of `kind` (holding a project or world if
    /// `holds_container`) may live under `parent`.
    pub(crate) fn check_parent(
        &self,
        kind: NodeKind,
        holds_container: bool,
        parent: Option<TreeID>,
    ) -> Result<()> {
        let Some(parent) = parent else { return Ok(()) };
        if self.kind(parent) == NodeKind::Document {
            return not_allowed("a document can't hold other nodes");
        }
        if (kind.is_container() || holds_container) && self.enclosing(parent).is_some() {
            return not_allowed("projects and worlds can't go inside a project or a world");
        }
        Ok(())
    }

    fn check_move(&self, id: &str, parent: Option<&str>) -> Result<(TreeID, Option<TreeID>)> {
        let id = self.live(id)?;
        let parent = parent.map(|p| self.live(p)).transpose()?;
        if let Some(p) = parent {
            let mut node = Some(p);
            while let Some(n) = node {
                if n == id {
                    return not_allowed("a node can't go inside itself");
                }
                node = match self.tree.parent(n) {
                    Some(TreeParentId::Node(up)) => Some(up),
                    _ => None,
                };
            }
        }
        self.check_parent(self.kind(id), self.holds_container(id), parent)?;
        Ok((id, parent))
    }
}

fn value(map: &LoroMap, key: &str) -> Option<LoroValue> {
    match map.get(key)? {
        ValueOrContainer::Value(v) => Some(v),
        ValueOrContainer::Container(_) => None,
    }
}

fn string(map: &LoroMap, key: &str) -> Option<String> {
    match value(map, key)? {
        LoroValue::String(s) => Some(s.to_string()),
        _ => None,
    }
}

fn flag(map: &LoroMap, key: &str) -> bool {
    matches!(value(map, key), Some(LoroValue::Bool(true)))
}

fn not_allowed<T>(reason: &str) -> Result<T> {
    Err(CoreError::NotAllowed {
        reason: reason.into(),
    })
}

fn loro_err(e: loro::LoroError) -> CoreError {
    CoreError::NotAllowed {
        reason: e.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Store;
    use pollster::block_on;
    use std::path::{Path, PathBuf};

    use NodeKind::{Document, Folder, Project, World};

    fn open(path: &Path) -> Arc<Store> {
        block_on(Store::open(path.to_str().unwrap().into())).unwrap()
    }

    /// A store in a temp dir, with one workspace's tree open.
    fn setup() -> (tempfile::TempDir, PathBuf, Arc<Store>, Arc<WorkspaceTree>) {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("solitude.db");
        let store = open(&path);
        let ws = block_on(store.create_workspace("Writing".into())).unwrap();
        let tree = block_on(store.open_workspace(ws.id)).unwrap();
        (dir, path, store, tree)
    }

    fn add(tree: &WorkspaceTree, kind: NodeKind, title: &str, parent: Option<&str>) -> String {
        block_on(tree.create(kind, title.into(), parent.map(Into::into), u64::MAX)).unwrap()
    }

    fn try_add(tree: &WorkspaceTree, kind: NodeKind, parent: &str) -> Result<String> {
        block_on(tree.create(kind, "x".into(), Some(parent.into()), 0))
    }

    /// Titles in tree order, indented by depth.
    fn outline(tree: &WorkspaceTree) -> Vec<String> {
        let nodes = tree.nodes();
        let depth = |n: &Node| {
            let mut d = 0;
            let mut p = n.parent.clone();
            while let Some(id) = p {
                d += 1;
                p = nodes.iter().find(|m| m.id == id).unwrap().parent.clone();
            }
            d
        };
        nodes
            .iter()
            .map(|n| format!("{}{}", "  ".repeat(depth(n)), n.title))
            .collect()
    }

    fn node(tree: &WorkspaceTree, id: &str) -> Node {
        tree.nodes().into_iter().find(|n| n.id == id).unwrap()
    }

    fn is_not_allowed<T: std::fmt::Debug>(r: Result<T>) -> bool {
        matches!(r, Err(CoreError::NotAllowed { .. }))
    }

    #[test]
    fn the_tree_survives_reopening_the_store() {
        let (_dir, path, store, tree) = setup();
        let ws = tree.workspace_id();
        let lighthouse = add(&tree, Project, "The Lighthouse", None);
        add(&tree, Document, "Landfall", Some(&lighthouse));
        add(&tree, Document, "The Long Stair", Some(&lighthouse));
        let outline_id =
            block_on(tree.create(Document, "Outline".into(), Some(lighthouse.clone()), 0)).unwrap();
        let notes = add(&tree, Folder, "Notes", None);
        add(&tree, Document, "Idea", Some(&notes));
        tree.set_in_manuscript(outline_id, false).unwrap();
        block_on(store.flush()).unwrap();
        let before = tree.nodes();

        let store = open(&path);
        let tree = block_on(store.open_workspace(ws)).unwrap();
        assert_eq!(tree.nodes(), before);
        assert_eq!(
            outline(&tree),
            [
                "The Lighthouse",
                "  Outline",
                "  Landfall",
                "  The Long Stair",
                "Notes",
                "  Idea"
            ]
        );
    }

    #[test]
    fn documents_get_their_own_content_doc() {
        let (_dir, _path, store, tree) = setup();
        let id = add(&tree, Document, "Landfall", None);
        let doc_id = node(&tree, &id).doc_id.unwrap();
        let doc = block_on(store.open_document(doc_id.clone())).unwrap();
        doc.splice(0, 0, "The tide came in.".into()).unwrap();
        assert_eq!(doc.workspace_id(), tree.workspace_id());
        let folder = add(&tree, Folder, "Notes", None);
        assert_eq!(node(&tree, &folder).doc_id, None);
    }

    #[test]
    fn projects_and_worlds_never_nest() {
        let (_dir, _path, _store, tree) = setup();
        let project = add(&tree, Project, "The Lighthouse", None);
        let world = add(&tree, World, "The Drowned Coast", None);
        let folder = add(&tree, Folder, "Stories", None);
        let inner = add(&tree, Folder, "Part One", Some(&project));
        let doc = add(&tree, Document, "Landfall", Some(&inner));

        // Projects and worlds can go at the top level or in plain folders.
        add(&tree, Project, "Saltmarsh", Some(&folder));
        for parent in [&project, &world, &inner] {
            assert!(is_not_allowed(try_add(&tree, Project, parent)));
            assert!(is_not_allowed(try_add(&tree, World, parent)));
        }
        // Nothing goes inside a document.
        assert!(is_not_allowed(try_add(&tree, Folder, &doc)));
        assert!(!tree.can_create(Project, Some(inner.clone())));
        assert!(!tree.can_create(Document, Some(doc.clone())));
        assert!(tree.can_create(Document, Some(inner.clone())));
        assert!(tree.can_create(World, None));
        // A folder holding a project can't move into a world, though an empty one can.
        assert!(!tree.can_move(folder.clone(), Some(world.clone())));
        assert!(is_not_allowed(tree.move_node(
            folder.clone(),
            Some(world.clone()),
            0
        )));
        let empty = add(&tree, Folder, "Characters", None);
        assert!(tree.can_move(empty.clone(), Some(world.clone())));
        // A node can't go inside itself or its own descendants.
        assert!(!tree.can_move(project.clone(), Some(project.clone())));
        assert!(!tree.can_move(project.clone(), Some(inner.clone())));
        // Failed attempts left nothing behind.
        assert_eq!(
            outline(&tree),
            [
                "The Lighthouse",
                "  Part One",
                "    Landfall",
                "The Drowned Coast",
                "Stories",
                "  Saltmarsh",
                "Characters"
            ]
        );
        assert!(tree.can_move(project, Some(folder)));
    }

    #[test]
    fn a_failed_create_leaves_no_content_doc() {
        let (_dir, _path, store, tree) = setup();
        let doc = add(&tree, Document, "Landfall", None);
        assert!(is_not_allowed(try_add(&tree, Document, &doc)));
        let docs = block_on(store.documents(tree.workspace_id())).unwrap();
        assert_eq!(docs.len(), 1);
    }

    #[test]
    fn the_manuscript_is_flagged_documents_inside_a_project() {
        let (_dir, _path, _store, tree) = setup();
        let project = add(&tree, Project, "The Ferryman", None);
        let prologue = add(&tree, Document, "Prologue", Some(&project));
        let part = add(&tree, Folder, "Part One", Some(&project));
        let feast = add(&tree, Document, "Feast", Some(&part));
        let research = add(&tree, Folder, "Research", Some(&project));
        let tables = add(&tree, Document, "Tide Tables", Some(&research));
        let loose = add(&tree, Document, "Idea", None);

        // New nodes in a project start in the manuscript; others don't.
        assert!(node(&tree, &prologue).manuscript);
        assert!(node(&tree, &feast).manuscript);
        assert!(!node(&tree, &loose).in_manuscript);
        assert!(!node(&tree, &loose).manuscript);
        // Leaving a folder out leaves out everything in it.
        tree.set_in_manuscript(research.clone(), false).unwrap();
        assert!(node(&tree, &tables).in_manuscript);
        assert!(!node(&tree, &tables).manuscript);
        // A flagged document moved out of its project is no longer in a manuscript.
        tree.move_node(feast.clone(), None, 0).unwrap();
        assert!(!node(&tree, &feast).manuscript);
        // Folders, projects and worlds aren't manuscript documents themselves.
        assert!(!node(&tree, &part).manuscript);
        assert!(is_not_allowed(tree.set_in_manuscript(project, true)));
    }

    #[test]
    fn move_index_is_the_final_position() {
        let (_dir, _path, _store, tree) = setup();
        let p = add(&tree, Project, "P", None);
        let a = add(&tree, Document, "A", Some(&p));
        add(&tree, Document, "B", Some(&p));
        add(&tree, Document, "C", Some(&p));
        tree.move_node(a.clone(), Some(p.clone()), 2).unwrap();
        assert_eq!(outline(&tree), ["P", "  B", "  C", "  A"]);
        tree.move_node(a.clone(), Some(p.clone()), 0).unwrap();
        assert_eq!(outline(&tree), ["P", "  A", "  B", "  C"]);
        tree.move_node(a.clone(), None, 99).unwrap();
        assert_eq!(outline(&tree), ["P", "  B", "  C", "A"]);
        tree.move_node(a, None, 0).unwrap();
        assert_eq!(outline(&tree), ["A", "P", "  B", "  C"]);
    }

    #[test]
    fn a_project_links_to_a_world() {
        let (_dir, _path, _store, tree) = setup();
        let project = add(&tree, Project, "The Lighthouse", None);
        let world = add(&tree, World, "The Drowned Coast", None);
        let folder = add(&tree, Folder, "Notes", None);
        tree.set_world(project.clone(), Some(world.clone()))
            .unwrap();
        assert_eq!(node(&tree, &project).world, Some(world.clone()));
        assert!(is_not_allowed(
            tree.set_world(project.clone(), Some(folder.clone()))
        ));
        assert!(is_not_allowed(tree.set_world(folder, Some(world.clone()))));
        // A deleted world is no longer linked.
        tree.delete(world).unwrap();
        assert_eq!(node(&tree, &project).world, None);
        tree.set_world(project.clone(), None).unwrap();
    }

    #[test]
    fn deleting_removes_the_subtree_but_keeps_content() {
        let (_dir, _path, store, tree) = setup();
        let project = add(&tree, Project, "Driftwood", None);
        let intro = add(&tree, Document, "Intro", Some(&project));
        let doc_id = node(&tree, &intro).doc_id.unwrap();
        add(&tree, Document, "Keep", None);
        tree.delete(project.clone()).unwrap();
        assert_eq!(outline(&tree), ["Keep"]);
        assert!(matches!(
            tree.rename(intro, "x".into()),
            Err(CoreError::NotFound { .. })
        ));
        assert!(matches!(
            tree.rename("not a tree id".into(), "x".into()),
            Err(CoreError::InvalidId { .. })
        ));
        assert!(block_on(store.open_document(doc_id)).is_ok());
    }

    #[test]
    fn orphaned_documents_are_adopted_once() {
        let (_dir, _path, store, tree) = setup();
        let ws = tree.workspace_id();
        let old = block_on(store.create_document(ws.clone())).unwrap();
        add(&tree, Document, "Named", None);
        let gone = add(&tree, Document, "Gone", None);
        tree.delete(gone).unwrap();

        assert_eq!(block_on(tree.adopt_orphans()).unwrap(), 1);
        assert_eq!(block_on(tree.adopt_orphans()).unwrap(), 0);
        assert_eq!(outline(&tree), ["Named", "Untitled"]);
        assert_eq!(tree.nodes()[1].doc_id, Some(old.id()));
    }

    #[test]
    fn opening_a_workspace_twice_shares_one_tree() {
        let (_dir, _path, store, tree) = setup();
        let again = block_on(store.open_workspace(tree.workspace_id())).unwrap();
        add(&tree, Folder, "Notes", None);
        assert_eq!(outline(&again), ["Notes"]);
        assert!(matches!(
            block_on(store.open_workspace(uuid::Uuid::now_v7().to_string())),
            Err(CoreError::NotFound { .. })
        ));
    }

    #[test]
    fn an_unknown_kind_reads_as_a_folder() {
        let (_dir, _path, _store, tree) = setup();
        let id = add(&tree, Document, "From the future", None);
        let tree_id = TreeID::try_from(id.as_str()).unwrap();
        tree.meta(tree_id)
            .unwrap()
            .insert(KIND, "timeline")
            .unwrap();
        assert_eq!(node(&tree, &id).kind, Folder);
    }
}
