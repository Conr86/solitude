//! Import from an Obsidian vault whose stories are Longform projects, as
//! described in PLAN.md (Milestone 6) and docs/MARKDOWN.md.
//!
//! Import happens in three steps. The vault is read into memory, then
//! arranged into the nodes it will become (both pure, and tested without a
//! store), then written: every content doc in one transaction, and every tree
//! node in one commit.

use std::cmp::Ordering;
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::Path;
use std::thread;

use loro::TreeID;
use yaml_rust2::{Yaml, YamlLoader};

use crate::db;
use crate::doc::content_snapshot;
use crate::error::{CoreError, Result};
use crate::store::new_id;
use crate::tree::{NodeKind, WorkspaceTree};
use crate::worker;

/// What's in a vault, for choosing how to import it.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct VaultScan {
    /// The vault folder's name.
    pub name: String,
    /// Its top-level folders, in Obsidian's order.
    pub folders: Vec<VaultFolder>,
    /// Every Longform project in the vault, in Obsidian's order.
    pub projects: Vec<VaultProject>,
}

/// A top-level folder of a vault.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct VaultFolder {
    pub name: String,
    /// The Markdown files directly inside it, by name (without `.md`).
    pub notes: Vec<String>,
    pub has_subfolders: bool,
    /// How many Longform projects it is or holds.
    pub projects: u64,
}

/// A Longform project found in a vault.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct VaultProject {
    /// The vault-relative path of its index file, or of the file itself for a
    /// single-file project. It names the project in an `ImportPlan`.
    pub path: String,
    pub title: String,
    /// The top-level folder it is or is in, or `None` if it's a file at the
    /// top of the vault.
    pub folder: Option<String>,
}

/// How to import a vault. Folders are named as in `VaultFolder.name`.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ImportPlan {
    /// The vault folder.
    pub path: String,
    /// Top-level folders that become worlds.
    pub worlds: Vec<String>,
    /// The top-level folder of outlines, if there is one. Each Markdown file
    /// directly inside it is moved into a project.
    pub outlines: Option<String>,
    /// Which project each outline goes in. An outline that isn't listed, or
    /// is listed without a project, becomes a project of its own.
    pub outline_projects: Vec<OutlineChoice>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct OutlineChoice {
    /// The outline's name, as in `VaultFolder.notes`.
    pub outline: String,
    /// A `VaultProject.path`, or `None` for a project of its own.
    pub project: Option<String>,
}

/// What an import made.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ImportSummary {
    pub projects: u64,
    pub worlds: u64,
    pub folders: u64,
    pub documents: u64,
    /// What the user should know about: files left out, scenes not found.
    pub warnings: Vec<String>,
}

/// Reads a vault and reports what's in it. Reads the disk on its own thread.
#[uniffi::export]
pub async fn scan_vault(path: String) -> Result<VaultScan> {
    off_thread(move || scan(Path::new(&path))).await?
}

#[uniffi::export]
impl WorkspaceTree {
    /// Imports a vault at the end of the top level. Nothing is imported if
    /// this fails.
    pub async fn import_vault(&self, plan: ImportPlan) -> Result<ImportSummary> {
        let (nodes, docs, summary) = off_thread(move || prepare(&plan)).await??;
        let ws = self.doc.workspace_id.clone();
        let doc_ids: Vec<String> = docs.iter().map(|(id, _)| id.clone()).collect();
        worker::run(&self.doc.tx, move |w| {
            db::insert_content_docs(&mut w.conn, &ws, &docs)
        })
        .await?;

        let mut top = Vec::new();
        let written = nodes.iter().try_for_each(|node| {
            top.push(self.write(node, None)?);
            Ok(())
        });
        if let Err(e) = written {
            // Undo what was written: the tree first, so no node names a missing doc.
            for id in top {
                let _ = self.tree.delete(id);
            }
            self.edited();
            let _ = worker::run(&self.doc.tx, move |w| {
                db::delete_docs(&mut w.conn, &doc_ids)
            })
            .await;
            return Err(e);
        }
        self.edited();
        Ok(summary)
    }
}

impl WorkspaceTree {
    fn write(&self, node: &NewNode, parent: Option<TreeID>) -> Result<TreeID> {
        self.check_parent(node.kind, false, parent)?;
        let id = self.insert_uncommitted(
            node.kind,
            &node.title,
            parent,
            u64::MAX,
            node.doc_id.as_deref(),
            node.in_manuscript,
        )?;
        for child in &node.children {
            self.write(child, Some(id))?;
        }
        Ok(id)
    }
}

/// Runs `f` on a thread of its own and waits for it, so disk reads never
/// block the caller.
async fn off_thread<T: Send + 'static>(f: impl FnOnce() -> T + Send + 'static) -> Result<T> {
    let (tx, rx) = oneshot::channel();
    thread::Builder::new()
        .name("solitude-import".into())
        .spawn(move || {
            let _ = tx.send(f());
        })
        .map_err(|e| CoreError::Io {
            path: String::new(),
            message: format!("couldn't start a thread: {e}"),
        })?;
    rx.await.map_err(|_| CoreError::Closed)
}

// MARK: Reading

/// A file or folder of the vault, as read.
#[derive(Debug, Clone)]
enum Item {
    Folder { name: String, items: Vec<Item> },
    Note(Note),
}

#[derive(Debug, Clone)]
struct Note {
    /// The file name without `.md`.
    name: String,
    /// Vault-relative, with `/` separators.
    path: String,
    /// The text after any frontmatter, following the import rules.
    body: String,
    longform: Option<Longform>,
}

/// A note's `longform` frontmatter.
#[derive(Debug, Clone, PartialEq)]
struct Longform {
    /// `format: single`: the note is the whole story. Otherwise it's a
    /// project's index, listing its scenes.
    single: bool,
    title: Option<String>,
    /// Where the scene files are, relative to the index's folder.
    scene_folder: String,
    /// Scene file names, in order. Longform's indented scenes are flattened.
    scenes: Vec<String>,
}

/// Reads every Markdown file under `root`. Hidden files and folders (like
/// `.obsidian`) are left out silently; anything else that isn't Markdown, or
/// can't be read, is left out with a warning.
fn read_vault(root: &Path, warnings: &mut Vec<String>) -> Result<Vec<Item>> {
    let io = |e: std::io::Error| CoreError::Io {
        path: root.display().to_string(),
        message: e.to_string(),
    };
    if !fs::metadata(root).map_err(io)?.is_dir() {
        return Err(CoreError::Io {
            path: root.display().to_string(),
            message: "not a folder".into(),
        });
    }
    read_folder(root, "", warnings).map_err(io)
}

fn read_folder(dir: &Path, rel: &str, warnings: &mut Vec<String>) -> std::io::Result<Vec<Item>> {
    let mut items = Vec::new();
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        let file_name = entry.file_name().to_string_lossy().into_owned();
        if file_name.starts_with('.') {
            continue;
        }
        let path = if rel.is_empty() {
            file_name.clone()
        } else {
            format!("{rel}/{file_name}")
        };
        let file_type = entry.file_type()?;
        if file_type.is_dir() {
            match read_folder(&entry.path(), &path, warnings) {
                Ok(sub) => items.push(Item::Folder {
                    name: file_name,
                    items: sub,
                }),
                Err(e) => warnings.push(format!("Left out “{path}”: couldn't read it ({e}).")),
            }
        } else if !file_type.is_file() {
            warnings.push(format!("Left out “{path}”: links aren't followed."));
        } else if let Some(name) = markdown_name(&file_name) {
            match fs::read(entry.path()) {
                Ok(bytes) => {
                    let text = String::from_utf8(bytes).unwrap_or_else(|e| {
                        warnings.push(format!(
                            "“{path}” isn't valid UTF-8, so some characters were replaced."
                        ));
                        String::from_utf8_lossy(e.as_bytes()).into_owned()
                    });
                    let (body, longform) = parse_note(&text);
                    items.push(Item::Note(Note {
                        name: name.to_owned(),
                        path,
                        body,
                        longform,
                    }));
                }
                Err(e) => warnings.push(format!("Left out “{path}”: couldn't read it ({e}).")),
            }
        } else {
            warnings.push(format!(
                "Left out “{path}”: only Markdown files are imported."
            ));
        }
    }
    items.sort_by(order);
    Ok(items)
}

/// A Markdown file's name without its extension.
fn markdown_name(file_name: &str) -> Option<&str> {
    let (name, ext) = file_name.rsplit_once('.')?;
    ext.eq_ignore_ascii_case("md").then_some(name)
}

/// Obsidian's default order: folders first, then by name, numbers by value.
fn order(a: &Item, b: &Item) -> Ordering {
    let key = |i: &Item| match i {
        Item::Folder { name, .. } => (0, name.clone()),
        Item::Note(n) => (1, n.name.clone()),
    };
    let ((ka, na), (kb, nb)) = (key(a), key(b));
    ka.cmp(&kb).then_with(|| natural_cmp(&na, &nb))
}

/// Compares case-insensitively, with runs of digits compared by value, so
/// "Untitled 2" comes before "Untitled 10".
fn natural_cmp(a: &str, b: &str) -> Ordering {
    let (mut a, mut b) = (a.chars().peekable(), b.chars().peekable());
    loop {
        match (a.peek().copied(), b.peek().copied()) {
            (None, None) => return Ordering::Equal,
            (None, Some(_)) => return Ordering::Less,
            (Some(_), None) => return Ordering::Greater,
            (Some(x), Some(y)) if x.is_ascii_digit() && y.is_ascii_digit() => {
                let number = |it: &mut std::iter::Peekable<std::str::Chars>| {
                    let mut digits = String::new();
                    while let Some(d) = it.next_if(char::is_ascii_digit) {
                        digits.push(d);
                    }
                    digits.trim_start_matches('0').to_owned()
                };
                let (x, y) = (number(&mut a), number(&mut b));
                match x.len().cmp(&y.len()).then_with(|| x.cmp(&y)) {
                    Ordering::Equal => {}
                    other => return other,
                }
            }
            (Some(x), Some(y)) => {
                let (lx, ly) = (x.to_lowercase(), y.to_lowercase());
                match lx.cmp(ly) {
                    Ordering::Equal => {
                        a.next();
                        b.next();
                    }
                    other => return other,
                }
            }
        }
    }
}

/// Splits a note into its body, following the import rules, and its
/// Longform settings, if its frontmatter has any.
fn parse_note(text: &str) -> (String, Option<Longform>) {
    let text = normalize_line_endings(text.strip_prefix('\u{feff}').unwrap_or(text));
    let (frontmatter, body) = split_frontmatter(&text);
    (normalize_body(body), frontmatter.and_then(parse_longform))
}

/// `\r\n`, `\r`, U+2028 and U+2029 all become `\n`.
fn normalize_line_endings(text: &str) -> String {
    text.replace("\r\n", "\n")
        .replace(['\r', '\u{2028}', '\u{2029}'], "\n")
}

/// The import rules in docs/MARKDOWN.md: every non-blank line is one block,
/// blank lines are dropped, and trailing spaces and tabs are stripped.
fn normalize_body(text: &str) -> String {
    text.lines()
        .map(|line| line.trim_end_matches([' ', '\t']))
        .filter(|line| !line.is_empty())
        .collect::<Vec<_>>()
        .join("\n")
}

/// YAML frontmatter: a `---` first line, up to a `---` or `...` line. Without
/// a closing line, it's all body.
fn split_frontmatter(text: &str) -> (Option<&str>, &str) {
    let mut lines = text.split_inclusive('\n');
    let Some(first) = lines.next() else {
        return (None, text);
    };
    if first.trim_end() != "---" {
        return (None, text);
    }
    let mut end = first.len();
    for line in lines {
        if matches!(line.trim_end(), "---" | "...") {
            return (Some(&text[first.len()..end]), &text[end + line.len()..]);
        }
        end += line.len();
    }
    (None, text)
}

fn parse_longform(yaml: &str) -> Option<Longform> {
    let docs = YamlLoader::load_from_str(yaml).ok()?;
    let longform = &docs.first()?["longform"];
    if !matches!(longform, Yaml::Hash(_)) {
        return None;
    }
    let mut scenes = Vec::new();
    flatten_scenes(&longform["scenes"], &mut scenes);
    let single = match longform["format"].as_str() {
        Some("single") => true,
        Some("scenes") => false,
        None if matches!(longform["scenes"], Yaml::Array(_)) => false,
        _ => return None,
    };
    Some(Longform {
        single,
        title: scalar(&longform["title"]).filter(|t| !t.trim().is_empty()),
        scene_folder: scalar(&longform["sceneFolder"]).unwrap_or_default(),
        scenes,
    })
}

/// Longform nests a scene's sub-scenes in a list after it. They're kept in
/// order, without the nesting.
fn flatten_scenes(yaml: &Yaml, out: &mut Vec<String>) {
    match yaml {
        Yaml::Array(items) => items.iter().for_each(|i| flatten_scenes(i, out)),
        other => out.extend(scalar(other)),
    }
}

/// A YAML scalar as text: a scene named `1` is read as a number.
fn scalar(yaml: &Yaml) -> Option<String> {
    match yaml {
        Yaml::String(s) | Yaml::Real(s) => Some(s.clone()),
        Yaml::Integer(i) => Some(i.to_string()),
        Yaml::Boolean(b) => Some(b.to_string()),
        _ => None,
    }
}

// MARK: Arranging

/// A node to create.
#[derive(Debug, Clone, PartialEq)]
struct NewNode {
    kind: NodeKind,
    title: String,
    in_manuscript: bool,
    /// A document's text.
    text: String,
    /// The `VaultProject.path` a project came from.
    source: Option<String>,
    /// Filled in just before writing.
    doc_id: Option<String>,
    children: Vec<NewNode>,
}

impl NewNode {
    fn new(kind: NodeKind, title: impl Into<String>, children: Vec<NewNode>) -> Self {
        Self {
            kind,
            title: title.into(),
            in_manuscript: false,
            text: String::new(),
            source: None,
            doc_id: None,
            children,
        }
    }

    fn document(title: impl Into<String>, text: String, in_manuscript: bool) -> Self {
        Self {
            text,
            in_manuscript,
            ..Self::new(NodeKind::Document, title, Vec::new())
        }
    }

    fn project(title: impl Into<String>, source: Option<String>, children: Vec<NewNode>) -> Self {
        Self {
            source,
            ..Self::new(NodeKind::Project, title, children)
        }
    }

    fn walk<'a>(&'a self, f: &mut impl FnMut(&'a NewNode)) {
        f(self);
        self.children.iter().for_each(|c| c.walk(f));
    }
}

/// Arranges a vault's items into the nodes they become.
fn arrange(items: Vec<Item>, plan: &ImportPlan, warnings: &mut Vec<String>) -> Vec<NewNode> {
    let worlds: HashSet<&str> = plan.worlds.iter().map(String::as_str).collect();
    let mut out = Vec::new();
    let mut outlines = Vec::new();
    for item in items {
        match item {
            Item::Folder { name, items } if worlds.contains(name.as_str()) => {
                let children = items.into_iter().map(|i| contained(i, "a world", warnings));
                out.push(NewNode::new(NodeKind::World, name, children.collect()));
            }
            Item::Folder { name, items } if plan.outlines.as_deref() == Some(name.as_str()) => {
                let mut rest = Vec::new();
                for item in items {
                    match item {
                        Item::Note(note) => outlines.push(note),
                        folder => rest.push(free(folder, warnings)),
                    }
                }
                if !rest.is_empty() {
                    out.push(NewNode::new(NodeKind::Folder, name, rest));
                }
            }
            item => out.push(free(item, warnings)),
        }
    }
    place_outlines(&mut out, outlines, plan, warnings);
    out
}

/// An item that isn't inside a project or a world, so it can be one.
fn free(item: Item, warnings: &mut Vec<String>) -> NewNode {
    match item {
        Item::Folder { name, mut items } => {
            let index = items
                .iter()
                .position(|i| matches!(i, Item::Note(Note { longform: Some(l), .. }) if !l.single));
            match index.map(|i| items.remove(i)) {
                Some(Item::Note(index)) => project(name, index, items, warnings),
                _ => NewNode::new(
                    NodeKind::Folder,
                    name,
                    items.into_iter().map(|i| free(i, warnings)).collect(),
                ),
            }
        }
        Item::Note(Note {
            name,
            path,
            body,
            longform:
                Some(Longform {
                    single: true,
                    title,
                    ..
                }),
        }) => NewNode::project(
            title.unwrap_or_else(|| name.clone()),
            Some(path),
            vec![NewNode::document(name, body, true)],
        ),
        Item::Note(note) => {
            if note.longform.is_some() {
                warnings.push(format!(
                    "“{}” is a Longform index at the top of the vault, so it was imported as a document.",
                    note.path
                ));
            }
            NewNode::document(note.name, note.body, false)
        }
    }
}

/// An item inside a project or a world: folders stay folders, notes become
/// documents, and none of it is in a manuscript.
fn contained(item: Item, inside: &str, warnings: &mut Vec<String>) -> NewNode {
    match item {
        Item::Folder { name, items } => NewNode::new(
            NodeKind::Folder,
            name,
            items
                .into_iter()
                .map(|i| contained(i, inside, warnings))
                .collect(),
        ),
        Item::Note(note) => {
            if note.longform.is_some() {
                warnings.push(format!(
                    "“{}” is a Longform project inside {inside}, so it was imported as a document.",
                    note.path
                ));
            }
            NewNode::document(note.name, note.body, false)
        }
    }
}

/// A Longform project folder: the scenes its index lists are its manuscript,
/// in order. Everything else in the folder is kept, out of the manuscript.
fn project(name: String, index: Note, mut items: Vec<Item>, warnings: &mut Vec<String>) -> NewNode {
    let longform = index.longform.unwrap_or_else(|| Longform {
        single: false,
        title: None,
        scene_folder: String::new(),
        scenes: Vec::new(),
    });
    let title = longform.title.unwrap_or_else(|| name.clone());
    let mut children = Vec::new();
    for scene in &longform.scenes {
        let parts: Vec<&str> = longform
            .scene_folder
            .split('/')
            .chain(scene.split('/'))
            .filter(|p| !p.is_empty() && *p != ".")
            .collect();
        match take_note(&mut items, &parts) {
            Some(note) => children.push(NewNode::document(note.name, note.body, true)),
            None => warnings.push(format!(
                "“{title}” lists a scene “{scene}” that isn't in its folder, so it was left out."
            )),
        }
    }
    if !index.body.is_empty() {
        children.push(NewNode::document(index.name, index.body, false));
    }
    children.extend(
        items
            .into_iter()
            .map(|i| contained(i, "a project", warnings)),
    );
    NewNode::project(title, Some(index.path), children)
}

/// Removes the note at `path` (folder names, then the note's name), and any
/// folder that leaves empty.
fn take_note(items: &mut Vec<Item>, path: &[&str]) -> Option<Note> {
    let (first, rest) = path.split_first()?;
    if rest.is_empty() {
        let i = items
            .iter()
            .position(|i| matches!(i, Item::Note(n) if n.name == *first))?;
        match items.remove(i) {
            Item::Note(note) => Some(note),
            Item::Folder { .. } => None,
        }
    } else {
        let i = items
            .iter()
            .position(|i| matches!(i, Item::Folder { name, .. } if name == first))?;
        let Item::Folder { items: sub, .. } = &mut items[i] else {
            return None;
        };
        let note = take_note(sub, rest);
        if sub.is_empty() {
            items.remove(i);
        }
        note
    }
}

/// Moves each outline into its project, first and out of the manuscript. An
/// outline without a project becomes one, next to the other projects.
fn place_outlines(
    out: &mut Vec<NewNode>,
    outlines: Vec<Note>,
    plan: &ImportPlan,
    warnings: &mut Vec<String>,
) {
    let chosen: HashMap<&str, &str> = plan
        .outline_projects
        .iter()
        .filter_map(|c| Some((c.outline.as_str(), c.project.as_deref()?)))
        .collect();
    let mut per_project: HashMap<&str, usize> = HashMap::new();
    for note in &outlines {
        if let Some(p) = chosen.get(note.name.as_str()) {
            *per_project.entry(p).or_default() += 1;
        }
    }
    let mut placed: HashMap<&str, usize> = HashMap::new();
    let mut own = Vec::new();
    for note in outlines {
        if let Some(&source) = chosen.get(note.name.as_str()) {
            if let Some(project) = find_project(out, source) {
                // One outline is just "Outline"; several keep their names.
                let title = if per_project[source] == 1 {
                    "Outline".to_owned()
                } else {
                    note.name
                };
                let at = placed.entry(source).or_default();
                project
                    .children
                    .insert(*at, NewNode::document(title, note.body, false));
                *at += 1;
                continue;
            }
            warnings.push(format!(
                "The project chosen for the outline “{}” wasn't imported as a project, so the outline became a project of its own.",
                note.name
            ));
        }
        let outline = NewNode::document("Outline", note.body, false);
        own.push(NewNode::project(note.name, None, vec![outline]));
    }
    if !own.is_empty() {
        projects_home(out).extend(own);
    }
}

fn find_project<'a>(nodes: &'a mut [NewNode], source: &str) -> Option<&'a mut NewNode> {
    for node in nodes {
        if node.kind == NodeKind::Project && node.source.as_deref() == Some(source) {
            return Some(node);
        }
        if node.kind == NodeKind::Folder
            && let Some(found) = find_project(&mut node.children, source)
        {
            return Some(found);
        }
    }
    None
}

/// Where most projects are: the plain folder (or the top level) holding the
/// most of them directly. The top level wins a tie.
fn projects_home(top: &mut Vec<NewNode>) -> &mut Vec<NewNode> {
    fn count(nodes: &[NewNode]) -> usize {
        nodes.iter().filter(|n| n.kind == NodeKind::Project).count()
    }
    /// The path to the folder holding the most projects, and how many.
    fn best(nodes: &[NewNode], path: &mut Vec<usize>, found: &mut (Vec<usize>, usize)) {
        for (i, node) in nodes.iter().enumerate() {
            if node.kind == NodeKind::Folder {
                path.push(i);
                if count(&node.children) > found.1 {
                    *found = (path.clone(), count(&node.children));
                }
                best(&node.children, path, found);
                path.pop();
            }
        }
    }
    let mut found = (Vec::new(), count(top));
    best(top, &mut Vec::new(), &mut found);
    let mut home = top;
    for i in found.0 {
        home = &mut home[i].children;
    }
    home
}

// MARK: Scanning and preparing

fn scan(root: &Path) -> Result<VaultScan> {
    let items = read_vault(root, &mut Vec::new())?;
    let folders: Vec<VaultFolder> = items
        .iter()
        .filter_map(|item| match item {
            Item::Folder { name, items } => Some((name, items)),
            Item::Note(_) => None,
        })
        .map(|(name, items)| VaultFolder {
            name: name.clone(),
            notes: items
                .iter()
                .filter_map(|i| match i {
                    Item::Note(n) => Some(n.name.clone()),
                    Item::Folder { .. } => None,
                })
                .collect(),
            has_subfolders: items.iter().any(|i| matches!(i, Item::Folder { .. })),
            projects: 0,
        })
        .collect();
    let names: Vec<Option<String>> = items
        .iter()
        .map(|i| match i {
            Item::Folder { name, .. } => Some(name.clone()),
            Item::Note(_) => None,
        })
        .collect();
    // With no worlds or outlines, each top-level item becomes one node.
    let plain = ImportPlan {
        path: String::new(),
        worlds: Vec::new(),
        outlines: None,
        outline_projects: Vec::new(),
    };
    let nodes = arrange(items, &plain, &mut Vec::new());
    let mut projects = Vec::new();
    for (node, folder) in nodes.iter().zip(names) {
        node.walk(&mut |n| {
            if let (NodeKind::Project, Some(path)) = (n.kind, &n.source) {
                projects.push(VaultProject {
                    path: path.clone(),
                    title: n.title.clone(),
                    folder: folder.clone(),
                });
            }
        });
    }
    let folders = folders
        .into_iter()
        .map(|f| VaultFolder {
            projects: projects
                .iter()
                .filter(|p| p.folder.as_deref() == Some(f.name.as_str()))
                .count() as u64,
            ..f
        })
        .collect();
    Ok(VaultScan {
        name: root
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_default(),
        folders,
        projects,
    })
}

type Prepared = (Vec<NewNode>, Vec<(String, Vec<u8>)>, ImportSummary);

/// Reads and arranges a vault, and builds a content doc for every document.
fn prepare(plan: &ImportPlan) -> Result<Prepared> {
    let mut warnings = Vec::new();
    let items = read_vault(Path::new(&plan.path), &mut warnings)?;
    let mut nodes = arrange(items, plan, &mut warnings);
    let mut docs = Vec::new();
    fn assign(nodes: &mut [NewNode], docs: &mut Vec<(String, Vec<u8>)>) -> Result<()> {
        for node in nodes {
            if node.kind == NodeKind::Document {
                let id = new_id();
                docs.push((id.clone(), content_snapshot(&id, &node.text)?));
                node.doc_id = Some(id);
            }
            assign(&mut node.children, docs)?;
        }
        Ok(())
    }
    assign(&mut nodes, &mut docs)?;
    let mut summary = ImportSummary {
        projects: 0,
        worlds: 0,
        folders: 0,
        documents: 0,
        warnings,
    };
    for node in &nodes {
        node.walk(&mut |n| match n.kind {
            NodeKind::Project => summary.projects += 1,
            NodeKind::World => summary.worlds += 1,
            NodeKind::Folder => summary.folders += 1,
            NodeKind::Document => summary.documents += 1,
        });
    }
    Ok((nodes, docs, summary))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Node, Store};
    use pollster::block_on;
    use std::path::PathBuf;
    use std::sync::Arc;

    /// Writes files into a temp vault: `(vault-relative path, text)`.
    fn vault(files: &[(&str, &str)]) -> tempfile::TempDir {
        let dir = tempfile::tempdir().unwrap();
        for (path, text) in files {
            let path = dir.path().join(path);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(path, text).unwrap();
        }
        dir
    }

    /// A small copy of a real writing vault.
    fn writing_vault() -> tempfile::TempDir {
        vault(&[
            (".obsidian/app.json", "{}"),
            (
                "Stories/The Lighthouse/Index.md",
                "---\nlongform:\n  format: scenes\n  title: The Lighthouse\n  workflow: Default Workflow\n  sceneFolder: /\n  scenes:\n    - Landfall\n    - The Long Stair\n  ignoredFiles: []\n---\n",
            ),
            (
                "Stories/The Lighthouse/Landfall.md",
                "The boat came in.\r\n\r\nWe walked up.  \n",
            ),
            (
                "Stories/The Lighthouse/The Long Stair.md",
                "# Two\nUp and up.",
            ),
            ("Stories/The Lighthouse/Notes.md", "Remember the gulls."),
            (
                "Stories/The Ferryman.md",
                "---\nlongform:\n  format: single\n  title: The Ferryman\n---\nOne coin.",
            ),
            ("Outlines/The Lighthouse.md", "# Background\nA keeper."),
            ("Outlines/Saltmarsh.md", "Reeds."),
            ("The Drowned Coast/Setting overview.md", "Wet."),
            (
                "The Drowned Coast/Places/Harbour.md",
                "---\ntitle: The Old Harbour\npublished: 1\n---\nBoats [[Ciaguard]].",
            ),
            ("Notes/Untitled 10.md", "ten"),
            ("Notes/Untitled 2.md", "two"),
            ("Notes/picture.png", "not text"),
        ])
    }

    fn plan(dir: &tempfile::TempDir) -> ImportPlan {
        ImportPlan {
            path: dir.path().to_str().unwrap().into(),
            worlds: vec!["The Drowned Coast".into()],
            outlines: Some("Outlines".into()),
            outline_projects: vec![
                OutlineChoice {
                    outline: "The Lighthouse".into(),
                    project: Some("Stories/The Lighthouse/Index.md".into()),
                },
                OutlineChoice {
                    outline: "Saltmarsh".into(),
                    project: None,
                },
            ],
        }
    }

    fn setup() -> (tempfile::TempDir, Arc<Store>, Arc<WorkspaceTree>) {
        let dir = tempfile::tempdir().unwrap();
        let path: PathBuf = dir.path().join("solitude.db");
        let store = block_on(Store::open(path.to_str().unwrap().into())).unwrap();
        let ws = block_on(store.create_workspace("Writing".into())).unwrap();
        let tree = block_on(store.open_workspace(ws.id)).unwrap();
        (dir, store, tree)
    }

    /// `title [kind, *manuscript]`, indented by depth.
    fn outline(nodes: &[Node]) -> Vec<String> {
        let depth = |n: &Node| {
            let (mut d, mut p) = (0, n.parent.clone());
            while let Some(id) = p {
                d += 1;
                p = nodes.iter().find(|m| m.id == id).unwrap().parent.clone();
            }
            d
        };
        nodes
            .iter()
            .map(|n| {
                let kind = match n.kind {
                    NodeKind::Folder => "folder",
                    NodeKind::Project => "project",
                    NodeKind::World => "world",
                    NodeKind::Document if n.manuscript => "*",
                    NodeKind::Document => "doc",
                };
                format!("{}{} [{kind}]", "  ".repeat(depth(n)), n.title)
            })
            .collect()
    }

    #[test]
    fn scanning_reports_folders_and_projects() {
        let dir = writing_vault();
        let scan = block_on(scan_vault(dir.path().to_str().unwrap().into())).unwrap();
        let folders: Vec<(&str, u64)> = scan
            .folders
            .iter()
            .map(|f| (f.name.as_str(), f.projects))
            .collect();
        assert_eq!(
            folders,
            [
                ("Notes", 0),
                ("Outlines", 0),
                ("Stories", 2),
                ("The Drowned Coast", 0)
            ]
        );
        assert_eq!(scan.folders[1].notes, ["Saltmarsh", "The Lighthouse"]);
        assert!(scan.folders[3].has_subfolders);
        assert_eq!(
            scan.projects,
            [
                VaultProject {
                    path: "Stories/The Lighthouse/Index.md".into(),
                    title: "The Lighthouse".into(),
                    folder: Some("Stories".into()),
                },
                VaultProject {
                    path: "Stories/The Ferryman.md".into(),
                    title: "The Ferryman".into(),
                    folder: Some("Stories".into()),
                },
            ]
        );
    }

    #[test]
    fn a_vault_imports_into_projects_worlds_and_folders() {
        let dir = writing_vault();
        let (_db, store, tree) = setup();
        let summary = block_on(tree.import_vault(plan(&dir))).unwrap();
        let nodes = tree.nodes();
        assert_eq!(
            outline(&nodes),
            [
                "Notes [folder]",
                "  Untitled 2 [doc]",
                "  Untitled 10 [doc]",
                "Stories [folder]",
                "  The Lighthouse [project]",
                "    Outline [doc]",
                "    Landfall [*]",
                "    The Long Stair [*]",
                "    Notes [doc]",
                "  The Ferryman [project]",
                "    The Ferryman [*]",
                "  Saltmarsh [project]",
                "    Outline [doc]",
                "The Drowned Coast [world]",
                "  Places [folder]",
                "    Harbour [doc]",
                "  Setting overview [doc]",
            ]
        );
        assert_eq!(
            (
                summary.projects,
                summary.worlds,
                summary.folders,
                summary.documents
            ),
            (3, 1, 3, 10)
        );
        assert_eq!(
            summary.warnings,
            ["Left out “Notes/picture.png”: only Markdown files are imported."]
        );

        let text = |title: &str| {
            let doc_id = nodes
                .iter()
                .find_map(|n| n.doc_id.clone().filter(|_| n.title == title));
            block_on(store.open_document(doc_id.unwrap()))
                .unwrap()
                .text()
        };
        // The import rules: one block per line, no blank lines or trailing spaces.
        assert_eq!(text("Landfall"), "The boat came in.\nWe walked up.");
        // Frontmatter is metadata, not text; wikilinks are kept as typed.
        assert_eq!(text("Harbour"), "Boats [[Ciaguard]].");
        assert_eq!(text("The Ferryman"), "One coin.");
    }

    #[test]
    fn missing_scenes_and_nested_projects_are_reported() {
        let index = "---\nlongform:\n  format: scenes\n  sceneFolder: /Scenes\n  scenes:\n    - One\n    - - Two\n    - Gone\n---\nTo do: everything.";
        let dir = vault(&[
            ("Tale/Index.md", index),
            ("Tale/Scenes/One.md", "1"),
            ("Tale/Scenes/Two.md", "2"),
            ("Tale/Research/Inner/Index.md", index),
            ("World/Old/Index.md", index),
        ]);
        let (_db, _store, tree) = setup();
        let mut plan = plan(&dir);
        plan.outlines = None;
        plan.worlds = vec!["World".into()];
        let summary = block_on(tree.import_vault(plan)).unwrap();
        assert_eq!(
            outline(&tree.nodes()),
            [
                "Tale [project]",
                "  One [*]",
                "  Two [*]",
                "  Index [doc]",
                "  Research [folder]",
                "    Inner [folder]",
                "      Index [doc]",
                "World [world]",
                "  Old [folder]",
                "    Index [doc]",
            ]
        );
        assert_eq!(
            summary.warnings,
            [
                "“Tale” lists a scene “Gone” that isn't in its folder, so it was left out.",
                "“Tale/Research/Inner/Index.md” is a Longform project inside a project, so it was imported as a document.",
                "“World/Old/Index.md” is a Longform project inside a world, so it was imported as a document.",
            ]
        );
    }

    #[test]
    fn an_outline_for_a_project_inside_a_world_becomes_its_own_project() {
        let dir = writing_vault();
        let (_db, _store, tree) = setup();
        let mut plan = plan(&dir);
        plan.worlds.push("Stories".into());
        let summary = block_on(tree.import_vault(plan)).unwrap();
        let titles: Vec<String> = tree
            .nodes()
            .into_iter()
            .filter(|n| n.kind == NodeKind::Project)
            .map(|n| n.title)
            .collect();
        assert_eq!(titles, ["Saltmarsh", "The Lighthouse"]);
        assert!(
            summary
                .warnings
                .iter()
                .any(|w| w.contains("“The Lighthouse” wasn't"))
        );
    }

    #[test]
    fn a_missing_vault_is_an_error() {
        let (_db, store, tree) = setup();
        let mut plan = plan(&tempfile::tempdir().unwrap());
        plan.path = "/no/such/vault".into();
        assert!(matches!(
            block_on(tree.import_vault(plan)),
            Err(CoreError::Io { .. })
        ));
        assert!(tree.nodes().is_empty());
        assert!(
            block_on(store.documents(tree.workspace_id()))
                .unwrap()
                .is_empty()
        );
    }

    #[test]
    fn frontmatter_and_bodies_follow_the_import_rules() {
        assert_eq!(
            split_frontmatter("---\na: 1\n---\nbody\n"),
            (Some("a: 1\n"), "body\n")
        );
        assert_eq!(split_frontmatter("---\nno end\n"), (None, "---\nno end\n"));
        assert_eq!(split_frontmatter("***\n---\n"), (None, "***\n---\n"));
        assert_eq!(
            parse_note(
                "\u{feff}---\r\nlongform:\r\n  format: single\r\n...\r\n\r\nHi\u{2028}there\t\n"
            ),
            (
                "Hi\nthere".into(),
                Some(Longform {
                    single: true,
                    title: None,
                    scene_folder: String::new(),
                    scenes: Vec::new()
                })
            )
        );
        // Scenes named like numbers, and nested scenes.
        let (_, longform) =
            parse_note("---\nlongform:\n  scenes:\n    - 1\n    - - 2.5\n      - Three\n---\n");
        assert_eq!(longform.unwrap().scenes, ["1", "2.5", "Three"]);
        // Frontmatter that isn't Longform, or isn't valid YAML, is just dropped.
        assert_eq!(
            parse_note("---\ntitle: x\n---\nText"),
            ("Text".into(), None)
        );
        assert_eq!(parse_note("---\n: : [\n---\nText"), ("Text".into(), None));
    }

    #[test]
    fn names_sort_like_obsidian() {
        let mut names = vec!["b", "Untitled 10", "a", "Untitled 2", "B 1", "untitled 1"];
        names.sort_by(|a, b| natural_cmp(a, b));
        assert_eq!(
            names,
            ["a", "b", "B 1", "untitled 1", "Untitled 2", "Untitled 10"]
        );
    }
}
