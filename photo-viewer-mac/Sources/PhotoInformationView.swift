import AppKit

final class PhotoInformationView: NSView {
    static let width: CGFloat = 246
    private static let padding: CGFloat = 16

    private let captureHeading = NSTextField(labelWithString: "拍摄参数")
    private let fileHeading = NSTextField(labelWithString: "文件信息")
    private let message = NSTextField(wrappingLabelWithString: "")
    private let captureRows = InformationRows(["相机", "镜头", "光圈", "快门", "ISO", "焦距", "等效焦距", "曝光补偿", "拍摄时间"])
    private let fileRows = InformationRows(["格式", "尺寸", "大小"])

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 0.092, green: 0.100, blue: 0.113, alpha: 1).cgColor

        let title = NSTextField(labelWithString: "照片信息")
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        for heading in [captureHeading, fileHeading] {
            heading.font = .systemFont(ofSize: 12, weight: .semibold)
        }
        message.font = .systemFont(ofSize: 12)
        message.textColor = .secondaryLabelColor

        let content = NSStackView(views: [title, captureHeading, captureRows.grid, message, fileHeading, fileRows.grid])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 8
        content.setCustomSpacing(16, after: title)
        content.setCustomSpacing(16, after: captureRows.grid)
        content.setCustomSpacing(16, after: message)

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay

        let document = InformationDocumentView()
        scroll.documentView = document
        document.addSubview(content)
        addSubview(scroll)
        let divider = NSView()
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor(srgbRed: 0.174, green: 0.185, blue: 0.207, alpha: 1).cgColor
        addSubview(divider)
        for view in [scroll, document, content, divider] { view.translatesAutoresizingMaskIntoConstraints = false }
        let padding = Self.padding
        let contentWidth = Self.width - 2 * padding - 1
        NSLayoutConstraint.activate([
            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.topAnchor.constraint(equalTo: topAnchor),
            divider.bottomAnchor.constraint(equalTo: bottomAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),
            scroll.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            content.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: padding),
            content.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -padding),
            content.topAnchor.constraint(equalTo: document.topAnchor, constant: padding),
            content.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -padding),
            captureRows.grid.widthAnchor.constraint(equalToConstant: contentWidth),
            fileRows.grid.widthAnchor.constraint(equalToConstant: contentWidth),
            message.widthAnchor.constraint(equalToConstant: contentWidth)
        ])
        show(nil)
    }

    required init?(coder: NSCoder) { nil }

    func show(_ photo: PhotoFile?, information: PhotoInformation? = nil, loading: Bool = false) {
        captureHeading.isHidden = photo == nil
        fileHeading.isHidden = photo == nil
        let capture = information?.capture
        captureRows.show([
            information?.metadata.camera, capture?.lens, capture?.aperture, capture?.shutter,
            capture?.iso.map { String($0) }, capture?.focalLength, capture?.equivalentFocalLength,
            capture?.exposureBias, capture?.dateTaken
        ])
        message.isHidden = !captureRows.grid.isHidden
        if photo == nil {
            message.stringValue = "选择一张照片以查看参数。"
        } else if loading {
            message.stringValue = "正在读取拍摄参数…"
        } else if information == nil {
            message.stringValue = "无法读取拍摄参数。"
        } else {
            message.stringValue = "这张照片没有拍摄参数。"
        }

        let dimensions: String?
        if let metadata = information?.metadata, metadata.width > 0, metadata.height > 0 {
            dimensions = "\(metadata.width) × \(metadata.height) px"
        } else {
            dimensions = nil
        }
        fileRows.show([
            photo?.url.pathExtension.uppercased(), dimensions,
            photo.map { ByteCountFormatter.string(fromByteCount: Int64($0.size), countStyle: .file) }
        ])
    }
}

private final class InformationDocumentView: NSView {
    override var isFlipped: Bool { true }
}

private final class InformationRows {
    let grid: NSGridView
    private let values: [NSTextField]

    init(_ titles: [String]) {
        values = titles.map { _ in
            let value = NSTextField(wrappingLabelWithString: "")
            value.font = .systemFont(ofSize: 12)
            value.lineBreakMode = .byCharWrapping
            value.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return value
        }
        grid = NSGridView(views: zip(titles, values).map { title, value in
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 12)
            label.textColor = .secondaryLabelColor
            return [label, value]
        })
        grid.rowAlignment = .firstBaseline
        grid.rowSpacing = 7
        grid.columnSpacing = 8
        grid.column(at: 0).width = 58
        grid.column(at: 0).xPlacement = .leading
        grid.column(at: 1).xPlacement = .fill
    }

    func show(_ text: [String?]) {
        grid.isHidden = text.allSatisfy { $0 == nil }
        for (index, value) in values.enumerated() {
            value.stringValue = text[index] ?? ""
            grid.row(at: index).isHidden = text[index] == nil
        }
    }
}
