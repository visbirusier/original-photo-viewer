import AppKit

final class PortraitFilterPanel: NSViewController {
    var onChange: ((PortraitAdjustment?) -> Void)?
    var onExport: (() -> Void)?

    private let presets = NSPopUpButton(frame: .zero, pullsDown: false)
    private let strength = NSSlider(value: 50, minValue: 0, maxValue: 100, target: nil, action: nil)
    private let percentage = NSTextField(labelWithString: "")
    private let exportButton = NSButton()

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 170))
        presets.addItems(withTitles: ["原始"] + PortraitPreset.allCases.map(\.title))
        presets.target = self
        presets.action = #selector(presetChanged)
        presets.setAccessibilityLabel("照片滤镜")
        strength.target = self
        strength.action = #selector(strengthChanged)
        strength.isContinuous = true
        strength.setAccessibilityLabel("滤镜强度")
        percentage.alignment = .right
        percentage.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        percentage.widthAnchor.constraint(equalToConstant: 40).isActive = true
        let slider = NSStackView(views: [NSTextField(labelWithString: "强度"), strength, percentage])
        slider.alignment = .centerY
        slider.spacing = 8

        let scope = NSTextField(labelWithString: "此滤镜应用于当前窗口的照片")
        scope.font = .systemFont(ofSize: 11)
        scope.textColor = .secondaryLabelColor
        exportButton.title = "导出所选 JPEG…"
        exportButton.bezelStyle = .rounded
        exportButton.target = self
        exportButton.action = #selector(exportJPEG)

        let stack = NSStackView(views: [presets, slider, scope, exportButton])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -14),
            presets.widthAnchor.constraint(equalTo: stack.widthAnchor),
            slider.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        preferredContentSize = view.frame.size
    }

    func update(_ adjustment: PortraitAdjustment?, canExport: Bool) {
        _ = view
        presets.selectItem(at: adjustment.flatMap { PortraitPreset.allCases.firstIndex(of: $0.preset) }.map { $0 + 1 } ?? 0)
        strength.integerValue = adjustment?.strength ?? 0
        strength.isEnabled = adjustment != nil
        percentage.stringValue = adjustment.map { "\($0.strength)%" } ?? "—"
        exportButton.isEnabled = canExport
        exportButton.toolTip = canExport ? "按当前滤镜导出勾选的照片" : "在缩略图中勾选要导出的照片"
    }

    private var selectedPreset: PortraitPreset? {
        let index = presets.indexOfSelectedItem - 1
        return PortraitPreset.allCases.indices.contains(index) ? PortraitPreset.allCases[index] : nil
    }

    @objc private func presetChanged() { onChange?(selectedPreset.map { PortraitAdjustment($0) }) }
    @objc private func strengthChanged() { onChange?(selectedPreset.map { PortraitAdjustment($0, strength: strength.integerValue) }) }
    @objc private func exportJPEG() { onExport?() }
}
