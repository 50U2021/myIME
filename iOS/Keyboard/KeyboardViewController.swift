import UIKit
import MyIMEEngine

/// iPhone用キーボード（ローマ字QWERTY）。
/// キーが押された時だけ計算し、辞書はエンジンが必要な分だけ読み込む。
final class KeyboardViewController: UIInputViewController {
    private lazy var engine: IMEEngine = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        return IMEEngine(storageDirectory: base.appendingPathComponent("MyIME", isDirectory: true),
                         versionString: "MyIME for iPhone \(version)")
    }()
    private lazy var session = engine.makeSession()

    private let candidateBar = CandidateBar()
    private let keysContainer = UIStackView()
    private var selection: Int?
    private var shiftOn = false
    private var numberLayer = false
    private var deleteTimer: Timer?
    private weak var spaceButton: UIButton?
    private weak var returnButton: UIButton?

    // MARK: - 画面

    override func viewDidLoad() {
        super.viewDidLoad()
        guard let inputView else { return }
        inputView.allowsSelfSizing = true

        let root = UIStackView(arrangedSubviews: [candidateBar, keysContainer])
        root.axis = .vertical
        root.spacing = 4
        root.translatesAutoresizingMaskIntoConstraints = false
        inputView.addSubview(root)

        keysContainer.axis = .vertical
        keysContainer.spacing = 8
        keysContainer.distribution = .fillEqually

        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: inputView.leadingAnchor, constant: 3),
            root.trailingAnchor.constraint(equalTo: inputView.trailingAnchor, constant: -3),
            root.topAnchor.constraint(equalTo: inputView.topAnchor, constant: 4),
            root.bottomAnchor.constraint(equalTo: inputView.bottomAnchor, constant: -4),
            candidateBar.heightAnchor.constraint(equalToConstant: 40),
            keysContainer.heightAnchor.constraint(equalToConstant: 206)
        ])

        candidateBar.onTap = { [weak self] index in self?.tapCandidate(index) }
        buildKeys()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        commitComposingText()
        engine.flushLearning()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // 別の入力欄に来たら、前の文脈からの「次の候補」は出さない
        session.resetContext()
        updateKeyTitles()
        updateBar()
    }

    // MARK: - キー配列

    private func buildKeys() {
        keysContainer.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let rows: [[String]]
        if numberLayer {
            rows = [
                Array("1234567890").map(String.init),
                ["-", "/", ":", ";", "(", ")", "¥", "&", "@", "\""],
                [".", ",", "?", "!", "'", "・"]
            ]
        } else {
            rows = [
                Array("qwertyuiop").map(String.init),
                Array("asdfghjkl").map(String.init),
                Array("zxcvbnm").map(String.init)
            ]
        }
        for (i, row) in rows.enumerated() {
            let rowView = makeRow()
            var keys: [UIButton] = []
            for key in row {
                let label = (shiftOn && !numberLayer) ? key.uppercased() : key
                keys.append(characterKey(label))
            }
            if i < 2 {
                // 1・2段目: 文字キーを中央に（両端の余白は同じ幅）
                let left = UIView(), right = UIView()
                rowView.addArrangedSubview(left)
                keys.forEach { rowView.addArrangedSubview($0) }
                rowView.addArrangedSubview(right)
                left.widthAnchor.constraint(equalTo: right.widthAnchor).isActive = true
            } else {
                // 3段目: [⇧] 文字キー [⌫]（⇧ と ⌫ が残りの幅を分け合う）
                let shift: UIView
                if numberLayer {
                    shift = UIView()
                } else {
                    shift = functionKey(shiftOn ? "⇧" : "⇪", width: nil) { [weak self] in
                        guard let self else { return }
                        self.shiftOn.toggle()
                        self.buildKeys()
                    }
                }
                let delete = deleteKey()
                rowView.addArrangedSubview(shift)
                keys.forEach { rowView.addArrangedSubview($0) }
                rowView.addArrangedSubview(delete)
                shift.widthAnchor.constraint(equalTo: delete.widthAnchor).isActive = true
            }
            // 文字キーの幅 = 1段目に10キー並ぶ幅（優先度を少し下げて、端数で崩れないようにする）
            for key in keys {
                let width = key.widthAnchor.constraint(equalTo: keysContainer.widthAnchor, multiplier: 0.1, constant: -rowSpacing * 0.9)
                width.priority = .init(999)
                width.isActive = true
            }
            keysContainer.addArrangedSubview(rowView)
        }

        // 最下段: [123] [🌐] [、] [空白] [。] [ー] [改行]
        let bottom = makeRow()
        bottom.addArrangedSubview(functionKey(numberLayer ? "あ" : "123", width: 44) { [weak self] in
            self?.numberLayer.toggle()
            self?.buildKeys()
        })
        if needsInputModeSwitchKey {
            let globe = makeKeyButton(title: "🌐", isFunction: true)
            globe.widthAnchor.constraint(equalToConstant: 40).isActive = true
            globe.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
            bottom.addArrangedSubview(globe)
        }
        let comma = characterKey("、", inserts: ",")
        let space = spaceKey()
        let period = characterKey("。", inserts: ".")
        let longVowel = characterKey("ー", inserts: "-")
        for key in [comma, period, longVowel] {
            key.widthAnchor.constraint(equalToConstant: 34).isActive = true
        }
        spaceButton = space
        let returnKey = functionKey("改行", width: 64) { [weak self] in
            self?.tapReturn()
        }
        returnButton = returnKey
        [comma, space, period, longVowel, returnKey].forEach { bottom.addArrangedSubview($0) }
        keysContainer.addArrangedSubview(bottom)
        updateKeyTitles()
    }

    private let rowSpacing: CGFloat = 5

    /// 空白キーと改行キーの表示だけを入力状態に合わせて変える（キー全体は作り直さない）
    private func updateKeyTitles() {
        let spaceTitle: String
        if session.isComposing {
            spaceTitle = session.englishFirst && selection == nil ? "space" : "変換"
        } else {
            spaceTitle = "空白"
        }
        spaceButton?.configuration?.title = spaceTitle
        returnButton?.configuration?.title = session.isComposing ? "確定" : "改行"
    }

    private func makeRow() -> UIStackView {
        let row = UIStackView()
        row.axis = .horizontal
        row.spacing = rowSpacing
        row.distribution = .fill
        return row
    }

    private func makeKeyButton(title: String, isFunction: Bool) -> UIButton {
        var config = UIButton.Configuration.filled()
        config.title = title
        config.baseForegroundColor = .label
        config.baseBackgroundColor = isFunction ? .systemGray3 : .systemBackground
        config.cornerStyle = .medium
        config.contentInsets = .init(top: 0, leading: 0, bottom: 0, trailing: 0)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFont.systemFont(ofSize: isFunction ? 16 : 22)
            return attributes
        }
        let button = UIButton(configuration: config)
        button.layer.shadowColor = UIColor.black.cgColor
        button.layer.shadowOpacity = 0.25
        button.layer.shadowOffset = CGSize(width: 0, height: 1)
        button.layer.shadowRadius = 0
        return button
    }

    /// 文字キー。label は表示、inserts は実際に入力する文字（ローマ字変換で「、」「。」「ー」になる）
    private func characterKey(_ label: String, inserts: String? = nil) -> UIButton {
        let button = makeKeyButton(title: label, isFunction: false)
        let character = inserts ?? label
        button.addAction(UIAction { [weak self] _ in self?.typeCharacter(character) }, for: .touchUpInside)
        return button
    }

    private func functionKey(_ title: String, width: CGFloat?, action: @escaping () -> Void) -> UIButton {
        let button = makeKeyButton(title: title, isFunction: true)
        if let width {
            button.widthAnchor.constraint(equalToConstant: width).isActive = true
        }
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        return button
    }

    private func spaceKey() -> UIButton {
        let button = makeKeyButton(title: "空白", isFunction: false)
        button.setContentHuggingPriority(.defaultLow, for: .horizontal)
        button.addAction(UIAction { [weak self] _ in self?.tapSpace() }, for: .touchUpInside)
        return button
    }

    private func deleteKey() -> UIButton {
        let button = makeKeyButton(title: "⌫", isFunction: true)
        // 長押しで連続削除
        button.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.tapDelete()
            self.deleteTimer?.invalidate()
            self.deleteTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
                self?.deleteTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
                    self?.tapDelete()
                }
            }
        }, for: .touchDown)
        // 指を離したら止める（イベントごとに別のUIActionを登録する）
        for event in [UIControl.Event.touchUpInside, .touchUpOutside, .touchCancel] {
            button.addAction(UIAction { [weak self] _ in
                self?.deleteTimer?.invalidate()
                self?.deleteTimer = nil
            }, for: event)
        }
        return button
    }

    // MARK: - キー操作

    private func typeCharacter(_ character: String) {
        if let selection {
            // 候補を選んでいる途中なら、その候補で確定してから続ける
            commit(selection)
        }
        // 句読点: 表示中の変換で確定して、句読点をそのまま入れる（候補は出さない）
        if session.isComposing, let text = session.commitWithPunctuation(character, leftContext: "") {
            finishMarkedText(text)
            updateKeyTitles()
            updateBar()
            return
        }
        if !session.isComposing,
           let mark = session.commitWithPunctuation(character, leftContext: textDocumentProxy.documentContextBeforeInput ?? "") {
            textDocumentProxy.insertText(mark)
            updateBar()
            return
        }
        session.clearPredictions()
        let leftContext = textDocumentProxy.documentContextBeforeInput ?? ""
        let direct = character.contains(where: { $0.isUppercase })
        session.insert(character, leftContext: leftContext, direct: direct)
        if shiftOn {
            shiftOn = false
            buildKeys()
        }
        updateComposing()
    }

    private func tapDelete() {
        if session.isComposing {
            if selection != nil {
                selection = nil
            } else {
                session.deleteBackward()
            }
            updateComposing()
        } else {
            session.clearPredictions()
            textDocumentProxy.deleteBackward()
            updateBar()
        }
    }

    private func tapSpace() {
        guard session.isComposing else {
            // 直前が日本語なら全角空白、英語なら半角空白
            let context = textDocumentProxy.documentContextBeforeInput ?? ""
            textDocumentProxy.insertText(LanguageArbiter.contextLanguage(of: context) < 0 ? "\u{3000}" : " ")
            session.clearPredictions()
            updateBar()
            return
        }
        if selection == nil && session.englishFirst {
            // 英語と判定: 英単語を確定して空白を入れる
            commit(0)
            textDocumentProxy.insertText(" ")
            session.clearPredictions()
            updateBar()
            return
        }
        if selection == nil {
            // 変換を始める時だけ、打ち間違いの直し案を探して候補に加える
            session.addTypoCorrections()
        }
        // 候補バーに出ている範囲（最大20件）で順に選ぶ
        let count = min(session.suggestions.count, CandidateBar.maxItems)
        guard count > 0 else { return }
        selection = ((selection ?? -1) + 1) % count
        updateComposing()
    }

    private func tapReturn() {
        guard session.isComposing else {
            textDocumentProxy.insertText("\n")
            session.clearPredictions()
            updateBar()
            return
        }
        if let selection {
            commit(selection)
        } else {
            // 表示中のライブ変換のまま確定
            finishMarkedText(session.commitLive())
            if session.isComposing {
                updateComposing()
            } else {
                afterCommit()
            }
        }
    }

    private func tapCandidate(_ index: Int) {
        if session.isComposing {
            commit(index)
        } else {
            // 確定後の「次の候補」
            textDocumentProxy.insertText(session.commitPrediction(at: index))
            updateBar()
        }
    }

    // MARK: - 確定

    private func commit(_ index: Int) {
        let text = session.commit(at: index)
        selection = nil
        finishMarkedText(text)
        if session.isComposing {
            updateComposing()
        } else {
            afterCommit()
        }
    }

    private func afterCommit() {
        selection = nil
        session.updatePredictions()
        updateKeyTitles()
        updateBar()
    }

    private func commitComposingText() {
        guard session.isComposing else { return }
        if let selection {
            commit(selection)
        }
        if session.isComposing {
            finishMarkedText(session.commitLive())
        }
        selection = nil
    }

    /// 入力中の文字（下線つき）を確定文字に置き換える
    private func finishMarkedText(_ text: String) {
        textDocumentProxy.setMarkedText(text, selectedRange: NSRange(location: (text as NSString).length, length: 0))
        textDocumentProxy.unmarkText()
    }

    // MARK: - 表示更新

    private func updateComposing() {
        if session.isComposing {
            let shown: String
            if let selection, session.suggestions.indices.contains(selection) {
                shown = session.suggestions[selection].text
            } else {
                shown = session.liveText
            }
            textDocumentProxy.setMarkedText(shown, selectedRange: NSRange(location: (shown as NSString).length, length: 0))
        } else {
            textDocumentProxy.setMarkedText("", selectedRange: NSRange(location: 0, length: 0))
            textDocumentProxy.unmarkText()
        }
        updateKeyTitles()
        updateBar()
    }

    private func updateBar() {
        if session.isComposing {
            candidateBar.show(session.suggestions.map(\.text), selected: selection,
                              highlightFirst: session.englishFirst)
        } else {
            candidateBar.show(session.predictions, selected: nil, highlightFirst: false)
        }
    }
}

/// キーボード上部の候補バー（横スクロール）
final class CandidateBar: UIScrollView {
    var onTap: ((Int) -> Void)?
    private let stack = UIStackView()
    /// 一度に並べる候補の数（多すぎると描画が重くなるので絞る）
    static let maxItems = 20

    override init(frame: CGRect) {
        super.init(frame: frame)
        showsHorizontalScrollIndicator = false
        stack.axis = .horizontal
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentLayoutGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentLayoutGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: contentLayoutGuide.bottomAnchor),
            stack.heightAnchor.constraint(equalTo: frameLayoutGuide.heightAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show(_ items: [String], selected: Int?, highlightFirst: Bool) {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (index, item) in items.prefix(Self.maxItems).enumerated() {
            var config = UIButton.Configuration.plain()
            // 長い候補は「…」で省略
            config.title = item.count > 20 ? String(item.prefix(19)) + "…" : item
            config.baseForegroundColor = .label
            config.contentInsets = .init(top: 4, leading: 10, bottom: 4, trailing: 10)
            if index == selected || (selected == nil && highlightFirst && index == 0) {
                config.background.backgroundColor = .systemGray4
                config.background.cornerRadius = 6
            }
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var attributes = attributes
                attributes.font = UIFont.systemFont(ofSize: 18)
                return attributes
            }
            let button = UIButton(configuration: config)
            button.addAction(UIAction { [weak self] _ in self?.onTap?(index) }, for: .touchUpInside)
            stack.addArrangedSubview(button)
        }
        if let selected, selected < stack.arrangedSubviews.count {
            layoutIfNeeded()
            scrollRectToVisible(stack.arrangedSubviews[selected].frame, animated: false)
        } else {
            setContentOffset(.zero, animated: false)
        }
    }
}
