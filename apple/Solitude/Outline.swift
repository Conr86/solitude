import SolitudeCore

/// The workspace tree as a flat list from the core, with lookups.
struct Outline: Equatable {
    let nodes: [Node]
    private let byId: [String: Node]
    private let childrenByParent: [String?: [Node]]

    init(nodes: [Node]) {
        self.nodes = nodes
        byId = Dictionary(nodes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        childrenByParent = Dictionary(grouping: nodes, by: \.parent)
    }

    static func == (a: Outline, b: Outline) -> Bool { a.nodes == b.nodes }

    func node(_ id: String) -> Node? { byId[id] }

    func children(of parent: String?) -> [Node] { childrenByParent[parent] ?? [] }

    /// A node's position among its siblings.
    func index(of id: String) -> Int {
        children(of: node(id)?.parent).firstIndex { $0.id == id } ?? 0
    }

    /// The index to move `id` to so it lands just before `next` among
    /// `parent`'s children, or last if `next` is `nil`. Takes the row below the
    /// drop, not its position, since a sidebar section shows only some of its
    /// parent's children.
    func index(moving id: String, to parent: String?, before next: String?) -> UInt64 {
        guard let next else { return .max }
        let place = index(of: next)
        // That counts the moved node in its old place; the core doesn't.
        let leaves = node(id)?.parent == parent && index(of: id) < place
        return UInt64(leaves ? place - 1 : place)
    }

    /// The project a node is inside, if any.
    func project(containing id: String) -> Node? {
        var parent = node(id)?.parent
        while let p = parent, let n = node(p) {
            if n.kind == .project { return n }
            parent = n.parent
        }
        return nil
    }

    var worlds: [Node] { nodes.filter { $0.kind == .world } }

    /// The manuscript documents before and after this one in its project.
    /// Both are `nil` for a document that isn't in a manuscript.
    func chapters(around id: String) -> (previous: Node?, next: Node?) {
        guard node(id)?.manuscript == true, let project = project(containing: id) else { return (nil, nil) }
        // Nodes come in tree order, which is manuscript order.
        let chapters = nodes.filter { $0.manuscript && self.project(containing: $0.id)?.id == project.id }
        guard let at = chapters.firstIndex(where: { $0.id == id }) else { return (nil, nil) }
        return (at > 0 ? chapters[at - 1] : nil, at + 1 < chapters.count ? chapters[at + 1] : nil)
    }

    /// How many words a project's manuscript has, given each document's count
    /// by document ID.
    func manuscriptWords(of project: String, _ words: [String: Int]) -> Int {
        nodes.reduce(0) { sum, node in
            guard node.manuscript, let docId = node.docId,
                  self.project(containing: node.id)?.id == project else { return sum }
            return sum + (words[docId] ?? 0)
        }
    }

    /// Whether `id` is among what the sidebar shows while `project` is open:
    /// everything inside the project, and inside its world.
    func project(_ project: String, shows id: String) -> Bool {
        let world = node(project)?.world
        var parent = node(id)?.parent
        while let p = parent {
            if p == project || p == world { return true }
            parent = node(p)?.parent
        }
        return false
    }

    /// Where to start in a project that has no document open: its first
    /// chapter, or failing that its first document.
    func firstDocument(in project: String) -> Node? {
        let documents = nodes.filter { $0.kind == .document && self.project(containing: $0.id)?.id == project }
        return documents.first(where: \.manuscript) ?? documents.first
    }
}
