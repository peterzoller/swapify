import AppKit

final class BadgeView: NSView {
    private let label = NSTextField(labelWithString: "")

    var count: Int {
        didSet { update() }
    }

    init(count: Int) {
        self.count = count
        super.init(frame: .zero)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor),
            label.bottomAnchor.constraint(equalTo: bottomAnchor),
            label.leadingAnchor.constraint(equalTo: leadingAnchor),
            label.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        update()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func update() {
        label.stringValue = "Count: \(count)"
    }
}
