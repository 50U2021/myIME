import Cocoa

/// カーソルの下に出す候補ウィンドウ。必要な時だけ表示し、描画は文字列1つだけの軽い作り。
final class CandidatePanel {
    private let panel: NSPanel
    private let label: NSTextField
    /// 1ページの件数（多いと見づらいので5件）
    static let maxRows = 5
    /// 1件の最大文字数（長い候補は「…」で省略）
    static let maxLength = 24

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 40),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.level = .popUpMenu
        panel.hasShadow = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hidesOnDeactivate = false

        let background = NSVisualEffectView()
        background.material = .menu
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 6
        background.layer?.masksToBounds = true

        label = NSTextField(labelWithString: "")
        label.translatesAutoresizingMaskIntoConstraints = false
        label.maximumNumberOfLines = 0
        background.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -8),
            label.topAnchor.constraint(equalTo: background.topAnchor, constant: 5),
            label.bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -5)
        ])
        panel.contentView = background
    }

    /// - Parameters:
    ///   - items: 表示する候補
    ///   - selected: 選択中の行（なければ nil）
    ///   - footer: 最下行の小さな説明
    ///   - cursorRect: 入力位置（画面座標）
    func show(items: [String], selected: Int?, footer: String?, cursorRect: NSRect, numbered: Bool = true) {
        guard !items.isEmpty else {
            hide()
            return
        }
        // 選択中の行が見えるように、9件ずつのページで表示する
        let page = (selected ?? 0) / Self.maxRows
        let start = page * Self.maxRows
        let visible = items[start..<min(items.count, start + Self.maxRows)]

        let text = NSMutableAttributedString()
        let font = NSFont.systemFont(ofSize: 15)
        let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        for (offset, item) in visible.enumerated() {
            let index = start + offset
            let isSelected = index == selected
            if offset > 0 { text.append(NSAttributedString(string: "\n")) }
            if numbered {
                text.append(NSAttributedString(string: "\(offset + 1) ", attributes: [
                    .font: numberFont,
                    .foregroundColor: NSColor.secondaryLabelColor
                ]))
            }
            var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
            if isSelected {
                attributes[.backgroundColor] = NSColor.selectedContentBackgroundColor
                attributes[.foregroundColor] = NSColor.alternateSelectedControlTextColor
            }
            let shown = item.count > Self.maxLength ? String(item.prefix(Self.maxLength - 1)) + "…" : item
            text.append(NSAttributedString(string: " \(shown) ", attributes: attributes))
        }
        if let footer {
            text.append(NSAttributedString(string: "\n\(footer)", attributes: [
                .font: NSFont.systemFont(ofSize: 10),
                .foregroundColor: NSColor.tertiaryLabelColor
            ]))
        }
        label.attributedStringValue = text
        let size = label.fittingSize
        let frameSize = NSSize(width: max(80, size.width + 16), height: size.height + 10)

        // カーソルの下に出す。画面の下にはみ出すなら上に出す
        var origin = NSPoint(x: cursorRect.minX, y: cursorRect.minY - frameSize.height - 4)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(cursorRect.origin) }) ?? NSScreen.main {
            let visibleFrame = screen.visibleFrame
            if origin.y < visibleFrame.minY {
                origin.y = cursorRect.maxY + 4
            }
            origin.x = min(origin.x, visibleFrame.maxX - frameSize.width)
        }
        panel.setFrame(NSRect(origin: origin, size: frameSize), display: true)
        panel.orderFrontRegardless()
    }

    func hide() {
        panel.orderOut(nil)
    }
}
