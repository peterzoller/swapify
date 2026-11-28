import AppKit

final class ListViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let store: Store
    private var added = 0
    private var table: NSTableView!
    private var badge: BadgeView!

    init(store: Store) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 420))
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let title = NSTextField(labelWithString: "Notes")
        title.font = .boldSystemFont(ofSize: 18)
        badge = BadgeView(count: added)
        let add = NSButton(title: "Add", target: self, action: #selector(add(_:)))
        table = NSTableView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("note"))
        column.width = 260
        table.addTableColumn(column)
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        let stack = NSStackView(views: [title, badge, add, scroll])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
        ])
    }

    func numberOfRows(in tableView: NSTableView) -> Int { store.notes.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        NSTextField(labelWithString: store.notes[row])
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        store.selected = table.selectedRow >= 0 ? table.selectedRow : nil
    }

    @objc private func add(_ sender: Any?) {
        added += 1
        badge.count = added
        store.notes.append("Note \(added)")
        table.reloadData()
    }
}
