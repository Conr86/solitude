import AppKit
import SolitudeCore
import SwiftUI

/// The workspace tree. An `NSOutlineView`, because SwiftUI's `List` can't drag
/// between levels of a tree.
struct SidebarView: NSViewRepresentable {
    let model: AppModel
    // Read here, not in the controller, so SwiftUI updates the view when they change.
    let outline: Outline
    let selection: String?
    let renaming: String?
    let project: String?

    init(model: AppModel) {
        self.model = model
        outline = model.outline
        selection = model.selection
        renaming = model.renaming
        project = model.project
    }

    func makeCoordinator() -> SidebarController { SidebarController(model: model) }

    func makeNSView(context: Context) -> NSScrollView { context.coordinator.scrollView }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.update(outline: outline, selection: selection, renaming: renaming, project: project)
    }
}

/// One row: a node, and the rows under it. Reused across reloads, so the
/// outline view keeps each row's expanded state.
final class SidebarItem: NSObject {
    let id: String
    var node: Node
    var children: [SidebarItem] = []

    init(node: Node) {
        id = node.id
        self.node = node
    }
}

/// A heading over part of an open project: its manuscript, its notes or its world.
final class SidebarSection: NSObject {
    let title: String
    /// The node its rows are children of.
    let parent: String
    /// For a project's own sections: whether rows here are in the manuscript.
    let inManuscript: Bool?
    var children: [SidebarItem]

    init(title: String, parent: String, inManuscript: Bool?, children: [SidebarItem]) {
        self.title = title
        self.parent = parent
        self.inManuscript = inManuscript
        self.children = children
    }
}

extension NSPasteboard.PasteboardType {
    static let sidebarNode = NSPasteboard.PasteboardType("au.conr.solitude.node")
}

@MainActor
final class SidebarController: NSObject {
    let model: AppModel
    let scrollView = NSScrollView()
    let outlineView = SidebarOutlineView()

    private var outline = Outline(nodes: [])
    /// The project that fills the sidebar, if one is open.
    private var project: String?
    /// The top rows: sections when a project is open, and otherwise nodes.
    private var roots: [NSObject] = []
    private var items: [String: SidebarItem] = [:]
    /// The nodes whose rows are expanded, in the whole tree or in a project.
    /// Kept here because the outline view forgets rows that aren't showing.
    private var expanded = Set(UserDefaults.standard.stringArray(forKey: expandedKey) ?? [])
    private static let expandedKey = "expandedNodes"
    private var hasAppeared = false
    /// Set while the controller changes the rows or the selection itself.
    private var syncingSelection = false

    init(model: AppModel) {
        self.model = model
        super.init()

        let column = NSTableColumn(identifier: .init("node"))
        column.isEditable = true
        outlineView.addTableColumn(column)
        outlineView.outlineTableColumn = column
        outlineView.headerView = nil
        outlineView.style = .sourceList
        outlineView.rowSizeStyle = .default
        outlineView.floatsGroupRows = false
        outlineView.allowsEmptySelection = true
        outlineView.dataSource = self
        outlineView.delegate = self
        outlineView.controller = self
        outlineView.target = self
        outlineView.doubleAction = #selector(doubleClicked)
        outlineView.registerForDraggedTypes([.sidebarNode])
        outlineView.setDraggingSourceOperationMask(.move, forLocal: true)
        outlineView.draggingDestinationFeedbackStyle = .sourceList

        let menu = NSMenu()
        menu.delegate = self
        outlineView.menu = menu

        scrollView.documentView = outlineView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
    }

    func update(outline: Outline, selection: String?, renaming: String?, project: String?) {
        if outline != self.outline || project != self.project {
            self.outline = outline
            self.project = project
            rebuild()
            if !hasAppeared {
                hasAppeared = true
                // Keys go to the sidebar until an editor takes them, as when a
                // folder is selected at launch.
                DispatchQueue.main.async { [outlineView] in
                    guard let window = outlineView.window, window.firstResponder === window else { return }
                    window.makeFirstResponder(outlineView)
                }
            }
        }
        syncSelection(selection)
        if let renaming {
            beginRenaming(renaming)
            DispatchQueue.main.async { [model] in model.renaming = nil }
        }
    }

    // MARK: Tree

    private func rebuild() {
        var next: [String: SidebarItem] = [:]
        func build(_ parent: String?) -> [SidebarItem] {
            outline.children(of: parent).map { node in
                let item = items[node.id] ?? SidebarItem(node: node)
                item.node = node
                next[node.id] = item
                item.children = build(node.id)
                return item
            }
        }
        if let project, let node = outline.node(project) {
            let rows = build(project)
            var sections = [
                SidebarSection(title: "Manuscript", parent: project, inManuscript: true,
                               children: rows.filter(\.node.inManuscript)),
                SidebarSection(title: "Outlines & Notes", parent: project, inManuscript: false,
                               children: rows.filter { !$0.node.inManuscript }),
            ]
            if let world = node.world.flatMap({ outline.node($0) }) {
                sections.append(SidebarSection(title: world.title, parent: world.id, inManuscript: nil,
                                               children: build(world.id)))
            }
            roots = sections
        } else {
            roots = build(nil)
        }
        items = next
        // Reloading can move the selection to whatever row is now in its place.
        syncingSelection = true
        defer { syncingSelection = false }
        outlineView.reloadData()
        for root in roots {
            if root is SidebarSection { outlineView.expandItem(root) }
        }
        restoreExpanded(roots.flatMap { ($0 as? SidebarSection)?.children ?? [$0 as? SidebarItem].compactMap { $0 } })
    }

    /// Expands the rows among `rows` that were expanded before, and then
    /// those inside them (see `outlineViewItemDidExpand`).
    private func restoreExpanded(_ rows: [SidebarItem]) {
        for row in rows where expanded.contains(row.id) {
            if outlineView.isItemExpanded(row) { restoreExpanded(row.children) } else { outlineView.expandItem(row) }
        }
    }

    private func syncSelection(_ id: String?) {
        let current = selectedItem?.id
        guard current != id else { return }
        syncingSelection = true
        defer { syncingSelection = false }
        guard let id, let item = items[id] else {
            outlineView.deselectAll(nil)
            return
        }
        reveal(item)
        let row = outlineView.row(forItem: item)
        if row >= 0 {
            outlineView.selectRowIndexes([row], byExtendingSelection: false)
            outlineView.scrollRowToVisible(row)
        }
    }

    /// Expands every row above `item`.
    private func reveal(_ item: SidebarItem) {
        var ancestors: [SidebarItem] = []
        var parent = item.node.parent
        while let p = parent, let up = items[p] {
            ancestors.insert(up, at: 0)
            parent = up.node.parent
        }
        for up in ancestors { outlineView.expandItem(up) }
    }

    private var selectedItem: SidebarItem? {
        outlineView.item(atRow: outlineView.selectedRow) as? SidebarItem
    }

    fileprivate func item(_ any: Any?) -> SidebarItem? { any as? SidebarItem }

    private func children(of any: Any?) -> [NSObject] {
        switch any {
        case let item as SidebarItem: item.children
        case let section as SidebarSection: section.children
        default: roots
        }
    }

    // MARK: Actions

    func beginRenaming(_ id: String) {
        guard let item = items[id] else { return }
        reveal(item)
        let row = outlineView.row(forItem: item)
        guard row >= 0 else { return }
        outlineView.scrollRowToVisible(row)
        outlineView.editColumn(0, row: row, with: nil, select: true)
    }

    func beginRenamingSelection() {
        if let id = selectedItem?.id { beginRenaming(id) }
    }

    func deleteSelection() {
        if let item = selectedItem { confirmDelete(item) }
    }

    private func confirmDelete(_ item: SidebarItem) {
        let alert = NSAlert()
        let title = item.node.title.isEmpty ? "this" : "“\(item.node.title)”"
        alert.messageText = "Delete \(title)?"
        alert.informativeText = item.children.isEmpty
            ? "There's no way to bring it back yet."
            : "Everything inside it will be deleted too. There's no way to bring it back yet."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        let id = item.id
        let handle = { [model] (response: NSApplication.ModalResponse) in
            if response == .alertFirstButtonReturn { model.delete(id) }
        }
        if let window = outlineView.window {
            alert.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(alert.runModal())
        }
    }

    // MARK: Menu actions

    /// What a menu item acts on: a node ID, or a creation request.
    private struct Create {
        let kind: NodeKind
        let place: AppModel.Placement
    }

    @objc private func createFromMenu(_ sender: NSMenuItem) {
        guard let c = sender.representedObject as? Box<Create> else { return }
        Task { await model.create(c.value.kind, at: c.value.place) }
    }

    /// Opens a project, and expands or collapses any other row with
    /// something in it. With Option, everything inside goes the same way, as
    /// with the disclosure triangle.
    @objc private func doubleClicked(_ sender: Any?) {
        guard let item = outlineView.item(atRow: outlineView.clickedRow) as? SidebarItem else { return }
        if item.node.kind == .project {
            model.openProject(item.id)
        } else if outlineView.isExpandable(item) {
            let all = NSEvent.modifierFlags.contains(.option)
            if outlineView.isItemExpanded(item) {
                outlineView.animator().collapseItem(item, collapseChildren: all)
            } else {
                outlineView.animator().expandItem(item, expandChildren: all)
            }
        }
    }

    @objc private func openProjectFromMenu(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { model.openProject(id) }
    }

    @objc private func renameFromMenu(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { beginRenaming(id) }
    }

    @objc private func toggleManuscript(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let node = outline.node(id) else { return }
        model.setInManuscript(id, !node.inManuscript)
    }

    @objc private func setWorld(_ sender: NSMenuItem) {
        guard let link = sender.representedObject as? Box<(project: String, world: String?)> else { return }
        model.setWorld(of: link.value.project, to: link.value.world)
    }

    @objc private func exportManuscript(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { model.exportManuscript(of: id) }
    }

    @objc private func exportFiles(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { model.exportFiles(of: id) }
    }

    @objc private func deleteFromMenu(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String, let item = items[id] { confirmDelete(item) }
    }
}

/// Wraps a Swift value for `NSMenuItem.representedObject`.
private final class Box<T>: NSObject {
    let value: T
    init(_ value: T) { self.value = value }
}

// MARK: - Data source and drag and drop

extension SidebarController: NSOutlineViewDataSource {
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        children(of: item).count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        children(of: item)[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let item = self.item(item) else { return item is SidebarSection }
        return item.node.kind != .document && !item.children.isEmpty
    }

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
        guard let item = self.item(item) else { return nil }
        let pb = NSPasteboardItem()
        pb.setString(item.id, forType: .sidebarNode)
        return pb
    }

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: any NSDraggingInfo,
                     proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        guard let id = draggedId(info) else { return [] }
        var target = item
        // Dropping onto a document means "next to it".
        if let document = self.item(item), document.node.kind == .document {
            target = outlineView.parent(forItem: document)
            outlineView.setDropItem(target, dropChildIndex: outlineView.childIndex(forItem: document) + 1)
        }
        // Between an open project's sections isn't anywhere.
        if target == nil, project != nil { return [] }
        return model.canMove(id, to: nodeId(of: target)) ? .move : []
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: any NSDraggingInfo,
                     item: Any?, childIndex index: Int) -> Bool {
        guard let id = draggedId(info) else { return false }
        let parent = nodeId(of: item)
        let rows = children(of: item)
        let next = index >= 0 && index < rows.count ? self.item(rows[index]) : nil
        let at = outline.index(moving: id, to: parent, before: next?.id)
        model.move(id, to: parent, at: at, inManuscript: (item as? SidebarSection)?.inManuscript)
        if let parent, let up = items[parent] { outlineView.expandItem(up) }
        return true
    }

    /// The node that a row's children belong to, or `nil` for the top level.
    private func nodeId(of any: Any?) -> String? {
        (any as? SidebarSection)?.parent ?? item(any)?.id
    }

    private func draggedId(_ info: any NSDraggingInfo) -> String? {
        guard info.draggingSource as? NSOutlineView === outlineView else { return nil }
        return info.draggingPasteboard.pasteboardItems?.first?.string(forType: .sidebarNode)
    }
}

// MARK: - Rows

extension SidebarController: NSOutlineViewDelegate, NSTextFieldDelegate {
    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        if let section = item as? SidebarSection {
            let cell = outlineView.makeView(withIdentifier: SectionCell.identifier, owner: nil) as? SectionCell
                ?? SectionCell()
            cell.textField?.stringValue = section.title
            return cell
        }
        guard let item = self.item(item) else { return nil }
        let cell = outlineView.makeView(withIdentifier: NodeCell.identifier, owner: nil) as? NodeCell
            ?? NodeCell()
        cell.textField?.delegate = self
        cell.configure(item.node, dimmed: isOutsideManuscript(item.node))
        return cell
    }

    // Sections are headings: always open, never selected.

    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool { item is SidebarSection }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool { item is SidebarItem }

    func outlineView(_ outlineView: NSOutlineView, shouldCollapseItem item: Any) -> Bool { item is SidebarItem }

    func outlineView(_ outlineView: NSOutlineView, shouldShowOutlineCellForItem item: Any) -> Bool {
        item is SidebarItem
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        guard let item = notification.userInfo?["NSObject"] as? SidebarItem else { return }
        setExpanded(item, true)
        restoreExpanded(item.children)
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        if let item = notification.userInfo?["NSObject"] as? SidebarItem { setExpanded(item, false) }
    }

    private func setExpanded(_ item: SidebarItem, _ value: Bool) {
        guard expanded.contains(item.id) != value else { return }
        if value { expanded.insert(item.id) } else { expanded.remove(item.id) }
        UserDefaults.standard.set(expanded.sorted(), forKey: Self.expandedKey)
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !syncingSelection else { return }
        model.select(selectedItem?.id)
    }

    /// A folder or document inside a project that isn't part of its manuscript.
    private func isOutsideManuscript(_ node: Node) -> Bool {
        guard outline.project(containing: node.id) != nil else { return false }
        switch node.kind {
        case .document: return !node.manuscript
        case .folder: return !node.inManuscript
        default: return false
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        let row = outlineView.row(for: field)
        guard let item = outlineView.item(atRow: row) as? SidebarItem else { return }
        let title = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty || title == item.node.title {
            field.stringValue = item.node.title
        } else {
            model.rename(item.id, to: title)
        }
        outlineView.window?.makeFirstResponder(outlineView)
    }
}

/// An icon and an editable title.
final class NodeCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("NodeCell")

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        let image = NSImageView()
        let field = NSTextField(labelWithString: "")
        field.isEditable = true
        field.lineBreakMode = .byTruncatingTail
        field.cell?.sendsActionOnEndEditing = true
        for view in [image, field] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            image.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            image.centerYAnchor.constraint(equalTo: centerYAnchor),
            image.widthAnchor.constraint(equalToConstant: 18),
            field.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 5),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        imageView = image
        textField = field
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ node: Node, dimmed: Bool) {
        let symbol = switch node.kind {
        case .project: "book.closed"
        case .world: "globe.americas"
        case .folder: "folder"
        case .document: "doc.text"
        }
        imageView?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        imageView?.contentTintColor = dimmed ? .tertiaryLabelColor : nil
        textField?.stringValue = node.title
        textField?.textColor = dimmed ? .secondaryLabelColor : .labelColor
        toolTip = dimmed ? "Not in the manuscript" : nil
    }
}

/// A section's heading. The outline view gives it the source list's heading style.
final class SectionCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("SectionCell")

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        let field = NSTextField(labelWithString: "")
        field.lineBreakMode = .byTruncatingTail
        field.translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        textField = field
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// Return renames the selected row; ⌘⌫ deletes it.
final class SidebarOutlineView: NSOutlineView {
    weak var controller: SidebarController?

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch (event.keyCode, flags) {
        case (36, []), (76, []): // Return, Enter
            controller?.beginRenamingSelection()
        case (51, .command): // ⌘⌫
            controller?.deleteSelection()
        default:
            super.keyDown(with: event)
        }
    }
}

// MARK: - Context menu

extension SidebarController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = outlineView.item(atRow: outlineView.clickedRow)
        let clicked = row as? SidebarItem
        let section = row as? SidebarSection

        if let clicked, clicked.node.kind == .project {
            let open = NSMenuItem(title: "Open Project", action: #selector(openProjectFromMenu), keyEquivalent: "")
            open.target = self
            open.representedObject = clicked.id
            menu.addItem(open)
            menu.addItem(.separator())
        }

        // New nodes go inside the clicked container, or next to a clicked document.
        for (title, kind) in [("New Document", NodeKind.document), ("New Folder", .folder),
                              ("New Project", .project), ("New World", .world)] {
            // Projects and worlds are made in the whole tree.
            if project != nil, kind == .project || kind == .world { continue }
            let place = section.map { AppModel.Placement(parent: $0.parent, inManuscript: $0.inManuscript) }
                ?? model.placement(for: kind, near: clicked?.id)
            let item = NSMenuItem(title: title, action: #selector(createFromMenu), keyEquivalent: "")
            item.target = self
            item.representedObject = Box(Create(kind: kind, place: place))
            // Offer only what fits where the click was: inside a clicked container,
            // or beside a clicked document. (The toolbar's + can still make it at the top.)
            if let clicked {
                let natural = clicked.node.kind == .document ? clicked.node.parent : clicked.id
                if place.parent != natural { continue }
            }
            menu.addItem(item)
        }
        guard let clicked else { return }
        let id = clicked.id
        menu.addItem(.separator())

        let rename = NSMenuItem(title: "Rename", action: #selector(renameFromMenu), keyEquivalent: "")
        rename.target = self
        rename.representedObject = id
        menu.addItem(rename)

        if outline.project(containing: id) != nil, clicked.node.kind == .document || clicked.node.kind == .folder {
            let item = NSMenuItem(title: "Include in Manuscript", action: #selector(toggleManuscript), keyEquivalent: "")
            item.target = self
            item.representedObject = id
            item.state = clicked.node.inManuscript ? .on : .off
            menu.addItem(item)
        }

        if clicked.node.kind == .project {
            let worldMenu = NSMenu()
            let none = NSMenuItem(title: "None", action: #selector(setWorld), keyEquivalent: "")
            none.target = self
            none.representedObject = Box((project: id, world: String?.none))
            none.state = clicked.node.world == nil ? .on : .off
            worldMenu.addItem(none)
            let worlds = outline.worlds
            if !worlds.isEmpty { worldMenu.addItem(.separator()) }
            for world in worlds {
                let item = NSMenuItem(title: world.title, action: #selector(setWorld), keyEquivalent: "")
                item.target = self
                item.representedObject = Box((project: id, world: Optional(world.id)))
                item.state = clicked.node.world == world.id ? .on : .off
                worldMenu.addItem(item)
            }
            let item = NSMenuItem(title: "World", action: nil, keyEquivalent: "")
            item.submenu = worldMenu
            menu.addItem(item)
        }

        if clicked.node.kind != .document, !model.exporting {
            menu.addItem(.separator())
            if clicked.node.kind == .project, model.hasManuscript(id) {
                let book = NSMenuItem(title: "Export Manuscript…", action: #selector(exportManuscript), keyEquivalent: "")
                book.target = self
                book.representedObject = id
                menu.addItem(book)
            }
            let files = NSMenuItem(title: "Export as Files…", action: #selector(exportFiles), keyEquivalent: "")
            files.target = self
            files.representedObject = id
            menu.addItem(files)
        }

        menu.addItem(.separator())
        let delete = NSMenuItem(title: "Delete…", action: #selector(deleteFromMenu), keyEquivalent: "")
        delete.target = self
        delete.representedObject = id
        menu.addItem(delete)
    }
}
