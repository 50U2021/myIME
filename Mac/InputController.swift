import Cocoa
import Carbon.HIToolbox
import InputMethodKit
import MyIMEEngine

/// 入力欄ごとに1つ作られる。キー入力が来た時だけ動く（待機中は何もしない）。
@objc(MyIMEInputController)
final class MyIMEInputController: IMKInputController {
    private let session = Shared.engine.makeSession()
    private var panel: CandidatePanel { Shared.candidatePanel }

    /// 日本語モード（false なら素通しの英字入力）
    private var japaneseMode = true
    /// 変換候補を選んでいる位置（nil なら選んでいない）
    private var selection: Int?
    /// 確定後の「次の候補」を選んでいる位置
    private var predictionSelection: Int?

    // MARK: - IMK

    override func recognizedEvents(_ sender: Any!) -> Int {
        Int(NSEvent.EventTypeMask.keyDown.rawValue)
    }

    /// 裏で使う英字のキー配列。指定しないと macOS が最後に使った英字配列（カナダ（フランス語）など）を使ってしまう
    static let baseKeyboardLayout = "com.apple.keylayout.ABC"
    private static let bundleID = Bundle.main.bundleIdentifier ?? ""
    private static let japaneseModeID = bundleID + ".Japanese"
    private static let romanModeID = bundleID + ".Roman"

    private func textClient(_ sender: Any?) -> IMKTextInput? {
        if let textInput = sender as? IMKTextInput { return textInput }
        return client()
    }

    override func activateServer(_ sender: Any!) {
        super.activateServer(sender)
        textClient(sender)?.overrideKeyboard(withKeyboardNamed: Self.baseKeyboardLayout)
        // 他のキーボードから戻ってきた時に、前の英字/日本語の状態が残らないよう、
        // macOS で今選ばれているモード（メニューバーの表示）に合わせる
        japaneseMode = Self.currentInputSourceID() != Self.romanModeID
        session.resetContext()
    }

    /// macOS で今選ばれている入力ソースのID
    private static func currentInputSourceID() -> String? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let pointer = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
        return Unmanaged<CFString>.fromOpaque(pointer).takeUnretainedValue() as String
    }

    override func deactivateServer(_ sender: Any!) {
        commitComposingText()
        panel.hide()
        Shared.engine.flushLearning()
        super.deactivateServer(sender)
    }

    override func commitComposition(_ sender: Any!) {
        commitComposingText()
        panel.hide()
    }

    override func setValue(_ value: Any!, forTag tag: Int, client sender: Any!) {
        textClient(sender)?.overrideKeyboard(withKeyboardNamed: Self.baseKeyboardLayout)
        if let mode = value as? String {
            let japanese = mode.hasSuffix("Japanese")
            if !japanese { commitComposingText() }
            japaneseMode = japanese
            panel.hide()
        }
        super.setValue(value, forTag: tag, client: sender)
    }

    override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        guard let event, event.type == .keyDown else { return false }
        let keyCode = Int(event.keyCode)

        // 英数 / かな キー: MyIME の中で切り替え、macOS にも知らせる（他のキーボードには移らない）
        if keyCode == kVK_JIS_Eisu {
            commitComposingText()
            panel.hide()
            japaneseMode = false
            textClient(sender)?.selectMode(Self.romanModeID)
            return true
        }
        if keyCode == kVK_JIS_Kana {
            japaneseMode = true
            textClient(sender)?.selectMode(Self.japaneseModeID)
            return true
        }
        guard japaneseMode else { return false }

        // ⌘・⌃・⌥ 付きはアプリに任せる（入力中なら先に確定）
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if !modifiers.intersection([.command, .control, .option]).isEmpty {
            commitComposingText()
            panel.hide()
            return false
        }

        if session.isComposing {
            return handleComposing(event, keyCode: keyCode)
        }
        return handleIdle(event, keyCode: keyCode)
    }

    // MARK: - 入力中でない時

    private func handleIdle(_ event: NSEvent, keyCode: Int) -> Bool {
        // 確定後の「次の候補」が出ている時
        if !session.predictions.isEmpty {
            switch keyCode {
            case kVK_Tab, kVK_DownArrow:
                predictionSelection = ((predictionSelection ?? -1) + 1) % session.predictions.count
                showPredictions()
                return true
            case kVK_UpArrow where predictionSelection != nil:
                predictionSelection = max(0, (predictionSelection ?? 0) - 1)
                showPredictions()
                return true
            case kVK_Return, kVK_ANSI_KeypadEnter:
                if let index = predictionSelection {
                    commitPrediction(index)
                    return true
                }
            case kVK_Escape:
                hidePredictions()
                return true
            default:
                if let index = predictionSelection, let n = digit(event), n >= 1,
                   index / CandidatePanel.maxRows * CandidatePanel.maxRows + n - 1 < session.predictions.count {
                    commitPrediction(index / CandidatePanel.maxRows * CandidatePanel.maxRows + n - 1)
                    return true
                }
            }
            hidePredictions()
        }

        if keyCode == kVK_Space {
            // 直前が日本語なら全角空白、英語なら半角空白
            let context = leftContext()
            let space = LanguageArbiter.contextLanguage(of: context) < 0 ? "\u{3000}" : " "
            insertText(space)
            return true
        }
        guard let text = printableText(event) else { return false }
        let context = leftContext()
        if let mark = session.commitWithPunctuation(text, leftContext: context) {
            insertText(mark)
            panel.hide()
            return true
        }
        startOrContinueComposing(text, leftContext: context)
        return true
    }

    // MARK: - 入力中

    private func handleComposing(_ event: NSEvent, keyCode: Int) -> Bool {
        switch keyCode {
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if let selection {
                commitSuggestion(selection)
            } else {
                // 表示中のライブ変換のまま確定（Mac標準の入力と同じタイミング）
                finishCommit(session.commitLive())
            }
            return true
        case kVK_Space:
            if selection == nil && session.englishFirst {
                // 英語と判定: 英単語を確定して空白を入れる
                commitSuggestion(0, trailingSpace: true)
            } else {
                beginSelectionIfNeeded()
                moveSelection(by: 1)
            }
            return true
        case kVK_Tab:
            if let selection {
                commitSuggestion(selection)
            } else if !session.typingPredictions.isEmpty {
                finishCommit(session.commitTypingPrediction(at: 0))
            } else {
                finishCommit(session.commitLive())
            }
            return true
        case kVK_Delete:
            if selection != nil {
                selection = nil
            } else {
                session.deleteBackward()
            }
            updateComposingDisplay()
            return true
        case kVK_Escape:
            if selection != nil {
                selection = nil
                updateComposingDisplay()
            } else {
                session.cancel()
                setMarkedText("")
                panel.hide()
            }
            return true
        case kVK_DownArrow:
            beginSelectionIfNeeded()
            moveSelection(by: 1)
            return true
        case kVK_UpArrow:
            moveSelection(by: -1)
            return true
        case kVK_LeftArrow, kVK_RightArrow:
            // ← で先頭の区切りを縮め、→ で伸ばす（例: よんだい｜ほうがくは → 四大 を選んで確定 → 残りを変換）
            if session.resizeClause(by: keyCode == kVK_LeftArrow ? -1 : 1) {
                selection = session.suggestions.isEmpty ? nil : 0
                updateComposingDisplay()
            }
            return true
        default:
            break
        }

        // 句読点: 表示中の変換で確定して、句読点をそのまま入れる（候補は出さない）
        if selection == nil, let key = event.characters,
           let text = session.commitWithPunctuation(key, leftContext: "") {
            insertText(text)
            panel.hide()
            return true
        }

        if let selection, let n = digit(event), n >= 1 {
            let index = selection / CandidatePanel.maxRows * CandidatePanel.maxRows + n - 1
            if index < session.suggestions.count {
                commitSuggestion(index)
                return true
            }
        }
        guard let text = printableText(event) else { return true }
        if let selection {
            // 候補を選んでいる途中で次の文字を打ったら、選んでいた候補で確定して続ける
            commitSuggestion(selection)
        }
        startOrContinueComposing(text, leftContext: leftContext())
        return true
    }

    // MARK: - 動作

    private func startOrContinueComposing(_ text: String, leftContext: String) {
        selection = nil
        let direct = text.contains(where: { $0.isUppercase })
        session.insert(text, leftContext: leftContext, direct: direct)
        updateComposingDisplay()
    }

    /// 変換を始める時（まだ候補を選んでいない時）だけ、打ち間違いの直し案を探して候補に加える
    private func beginSelectionIfNeeded() {
        if selection == nil {
            session.addTypoCorrections()
        }
    }

    private func moveSelection(by delta: Int) {
        let count = session.suggestions.count
        guard count > 0 else { return }
        selection = ((selection ?? -1) + delta + count) % count
        updateComposingDisplay()
    }

    private func commitSuggestion(_ index: Int, trailingSpace: Bool = false) {
        let text = session.commit(at: index)
        finishCommit(trailingSpace ? text + " " : text)
    }

    /// 確定した文字を入れて、残りがあれば入力を続け、無ければ「次の候補」を出す
    private func finishCommit(_ text: String) {
        selection = nil
        insertText(text)
        if session.isComposing {
            updateComposingDisplay()
        } else {
            afterCommit()
        }
    }

    private func commitComposingText() {
        guard session.isComposing else { return }
        if let selection {
            commitSuggestion(selection)
        }
        if session.isComposing {
            insertText(session.commitLive())
        }
        selection = nil
        session.clearPredictions()
    }

    private func afterCommit() {
        session.updatePredictions()
        predictionSelection = nil
        if session.predictions.isEmpty {
            panel.hide()
        } else {
            showPredictions()
        }
    }

    private func commitPrediction(_ index: Int) {
        insertText(session.commitPrediction(at: index))
        predictionSelection = nil
        if session.predictions.isEmpty {
            panel.hide()
        } else {
            showPredictions()
        }
    }

    private func hidePredictions() {
        session.clearPredictions()
        predictionSelection = nil
        panel.hide()
    }

    // MARK: - 表示

    private func updateComposingDisplay() {
        guard session.isComposing else {
            setMarkedText("")
            panel.hide()
            return
        }
        if let selection, session.suggestions.indices.contains(selection) {
            // スペースで変換中: 候補一覧（1ページ5件）
            setMarkedText(session.suggestions[selection].text + session.clauseRemainder, thick: true)
            let footer = session.clauseLength == nil ? "←: 区切りを短く" : "←→: 区切りを変える"
            panel.show(items: session.suggestions.map(\.text), selected: selection, footer: footer, cursorRect: cursorRect())
        } else {
            // 入力中: ライブ変換を表示し、短い予測だけ（最大3件）を出す
            setMarkedText(session.liveText)
            let predictions = session.typingPredictions.map(\.text)
            if predictions.isEmpty {
                panel.hide()
            } else {
                let footer = session.englishFirst ? "Tab: 採用 / スペース: 英語で確定" : "Tab: 採用"
                panel.show(items: predictions, selected: nil, footer: footer, cursorRect: cursorRect(), numbered: false)
            }
        }
    }

    private func showPredictions() {
        panel.show(items: session.predictions, selected: predictionSelection, footer: "Tab: 次の候補を選ぶ", cursorRect: cursorRect(), numbered: false)
    }

    // MARK: - クライアント（入力先のアプリ）とのやりとり

    private func insertText(_ text: String) {
        guard let client = self.client(), !text.isEmpty else { return }
        client.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    private func setMarkedText(_ text: String, thick: Bool = false) {
        guard let client = self.client() else { return }
        let style = thick ? NSUnderlineStyle.thick : NSUnderlineStyle.single
        let attributed = NSAttributedString(string: text, attributes: [.underlineStyle: style.rawValue])
        client.setMarkedText(
            attributed,
            selectionRange: NSRange(location: (text as NSString).length, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
    }

    private func leftContext() -> String {
        guard let client = self.client() else { return "" }
        let selected = client.selectedRange()
        guard selected.location != NSNotFound, selected.location > 0 else { return "" }
        let start = max(0, selected.location - 40)
        let range = NSRange(location: start, length: selected.location - start)
        return client.attributedSubstring(from: range)?.string ?? ""
    }

    private func cursorRect() -> NSRect {
        guard let client = self.client() else { return .zero }
        var rect = NSRect.zero
        _ = client.attributes(forCharacterIndex: 0, lineHeightRectangle: &rect)
        return rect
    }

    // MARK: - キーの文字

    /// 入力として扱う文字（英数字・記号）。それ以外は nil。
    private func printableText(_ event: NSEvent) -> String? {
        guard let characters = event.characters, characters.count == 1,
              let scalar = characters.unicodeScalars.first,
              scalar.isASCII, scalar.value >= 0x21, scalar.value < 0x7F else { return nil }
        return characters
    }

    private func digit(_ event: NSEvent) -> Int? {
        guard let characters = event.characters, characters.count == 1 else { return nil }
        return Int(characters)
    }
}
