import Foundation
import KanaKanjiConverterModuleWithDefaultDictionary

/// 画面に出す1つの候補
public struct Suggestion: Equatable {
    public let text: String
    public let isEnglish: Bool
    let source: Source

    enum Source: Equatable {
        /// 変換エンジンの候補（日本語・英語とも）
        case candidate(Candidate)
        /// 打った英字そのもの（辞書にない英単語や固有名詞のため）
        case raw
        /// 診断表示（"zzstats" と打つと出る）
        case diagnostics
    }
}

/// プロセスに1つだけ作る。辞書は必要になった時に読み込まれ、待機中は何も計算しない。
/// どのメソッドもメインスレッドから呼ぶこと。
public final class IMEEngine {
    let converter: KanaKanjiConverter
    let history: LanguageHistory
    let storageDirectory: URL
    private let versionString: String
    public internal(set) var latency = LatencyStats()
    private var commitsSinceFlush = 0

    /// - Parameter storageDirectory: 学習データを置くフォルダ（無ければ作る）
    public init(storageDirectory: URL, versionString: String) {
        try? FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        self.storageDirectory = storageDirectory
        self.versionString = versionString
        self.converter = KanaKanjiConverter.withDefaultDictionary(preloadDictionary: false)
        self.history = LanguageHistory(fileURL: storageDirectory.appendingPathComponent("language_history.json"))
    }

    public func makeSession() -> CompositionSession {
        CompositionSession(engine: self)
    }

    var options: ConvertRequestOptions {
        ConvertRequestOptions(
            N_best: 10,
            // 予測は変換候補と混ぜず、別枠（最大3件）で受け取る
            requireJapanesePrediction: .manualMix,
            requireEnglishPrediction: .disabled,
            keyboardLanguage: .ja_JP,
            // ローマ字入力中にも英単語候補を出す（並び順は LanguageArbiter で決める）
            englishCandidateInRoman2KanaInput: true,
            fullWidthRomanCandidate: false,
            halfWidthKanaCandidate: false,
            learningType: .inputAndOutput,
            memoryDirectoryURL: storageDirectory,
            sharedContainerURL: storageDirectory,
            textReplacer: .withDefaultEmojiDictionary(),
            specialCandidateProviders: KanaKanjiConverter.defaultSpecialCandidateProviders,
            metadata: .init(versionString: versionString)
        )
    }

    func didCommit() {
        commitsSinceFlush += 1
        if commitsSinceFlush >= 20 {
            flushLearning()
        }
    }

    /// 学習内容をファイルに書き出す。キーボードを閉じる時などに呼ぶ。
    public func flushLearning() {
        converter.commitUpdateLearningData()
        history.save()
        commitsSinceFlush = 0
    }

    /// 学習内容をすべて消す
    public func resetLearning() {
        converter.resetMemory()
        history.reset()
    }

    public var diagnosticsText: String {
        let p50 = latency.percentile(0.5).map { String(format: "%.1fms", $0) } ?? "-"
        let p99 = latency.percentile(0.99).map { String(format: "%.1fms", $0) } ?? "-"
        let mem = MemoryFootprint.currentMB().map { String(format: "%.0fMB", $0) } ?? "-"
        return "p50 \(p50) / p99 \(p99) / mem \(mem) / n=\(latency.count)"
    }
}

/// 入力欄ごとの「入力中の文字」の状態
public final class CompositionSession {
    private let engine: IMEEngine
    private var composing = ComposingText()
    /// 入力を始めた時点での、カーソルより前の文章（英語/日本語の判定に使う）
    private var leftContext = ""
    /// 入力中の部分の打鍵（そのままの英字）。変換エンジンの入力記録から毎回求める
    private var rawInput: String {
        var result = ""
        for element in composing.input {
            switch element.piece {
            case .character(let c): result.append(c)
            case .key(_, let input, _): result.append(input)
            case .compositionSeparator: break
            }
        }
        return result
    }

    /// 変換候補（スペースで選ぶ一覧）
    public private(set) var suggestions: [Suggestion] = []
    /// 入力中に出す予測（最大3件）
    public private(set) var typingPredictions: [Suggestion] = []
    /// ライブ変換で表示する候補の位置（nil ならひらがなのまま表示）
    public private(set) var liveIndex: Int?
    private var justDeleted = false
    /// 英語を最優先にしている（スペースで英単語＋空白を確定してよい）
    public private(set) var englishFirst = false
    public private(set) var englishScore: Double = 0

    // 確定後の「次の候補」
    private var lastCommitted: Candidate?
    private var predictionCandidates: [PostCompositionPredictionCandidate] = []
    public private(set) var predictions: [String] = []

    init(engine: IMEEngine) {
        self.engine = engine
    }

    public var isComposing: Bool { !composing.isEmpty }
    /// 入力中の文字（ひらがな＋打ちかけのローマ字）
    public var composingText: String { composing.convertTarget }

    /// 入力中に表示する文字列（ライブ変換）。削除した直後や、まとまった変換が無い時はひらがな
    public var liveText: String {
        if let liveIndex, suggestions.indices.contains(liveIndex) {
            return suggestions[liveIndex].text
        }
        return composing.convertTarget
    }

    // MARK: - 入力

    /// 文字を入力する。
    /// - Parameters:
    ///   - leftContext: 入力開始時だけ使う。カーソルより前の文章。
    ///   - direct: true ならローマ字変換せずにそのまま入れる（大文字や記号）
    public func insert(_ text: String, leftContext: String, direct: Bool = false) {
        if composing.isEmpty {
            self.leftContext = String(leftContext.suffix(40))
        }
        clearPredictions()
        justDeleted = false
        if !direct, let japanese = Self.japanesePunctuation[text] {
            // 英語を打っている最中・英語の文脈なら記号はそのまま、そうでなければ「、」「。」「ー」
            let englishNow = isComposing
                ? englishFirst
                : LanguageArbiter.contextLanguage(of: self.leftContext) > 0
            composing.insertAtCursorPosition(englishNow ? text : japanese, inputStyle: .direct)
        } else {
            composing.insertAtCursorPosition(text, inputStyle: direct ? .direct : .roman2kana)
        }
        refresh()
    }

    static let japanesePunctuation: [String: String] = [",": "、", ".": "。", "-": "ー"]

    /// 候補を出さずにすぐ入力する句読点・記号。英語の文脈ならそのまま、日本語なら全角
    static let immediatePunctuation: [String: String] = [",": "、", ".": "。", "!": "！", "?": "？"]

    /// 句読点キーなら、入力すべき文字を返す（入力中の文字は先に確定しておくこと）。句読点でなければ nil
    public func punctuation(for key: String, leftContext: String) -> String? {
        guard let japanese = Self.immediatePunctuation[key] else { return nil }
        return LanguageArbiter.contextLanguage(of: leftContext) > 0 ? key : japanese
    }

    /// 句読点キーなら、入力中の文字をライブ変換のまま確定し、確定した文字＋句読点を返す。句読点でなければ nil
    public func commitWithPunctuation(_ key: String, leftContext: String) -> String? {
        guard Self.immediatePunctuation[key] != nil else { return nil }
        if isComposing {
            let english = englishFirst
            let committed = commitLive()
            let mark = english || LanguageArbiter.isEnglishText(committed) ? key : Self.immediatePunctuation[key]!
            clearPredictions()
            lastCommitted = nil
            return committed + mark
        }
        clearPredictions()
        lastCommitted = nil
        return punctuation(for: key, leftContext: leftContext)
    }

    /// 記号だけの候補（「。」「！」など）は候補に出さない
    static func isOnlySymbols(_ text: String) -> Bool {
        text.allSatisfy { $0.isPunctuation || $0.isSymbol || $0.isWhitespace }
    }

    public func deleteBackward() {
        guard isComposing else { return }
        composing.deleteBackwardFromCursorPosition(count: 1)
        justDeleted = true
        if composing.isEmpty {
            cancel()
        } else {
            refresh()
        }
    }

    /// 入力中の文字を捨てる
    public func cancel() {
        composing.stopComposition()
        engine.converter.stopComposition()
        suggestions = []
        typingPredictions = []
        liveIndex = nil
        englishFirst = false
        englishScore = 0
    }

    private func refresh() {
        let start = DispatchTime.now()
        let result = engine.converter.requestCandidates(composing, options: engine.options)
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
        engine.latency.add(milliseconds: elapsed)

        // 診断表示
        if rawInput == "zzstats" {
            suggestions = [Suggestion(text: engine.diagnosticsText, isEnglish: false, source: .diagnostics)]
            typingPredictions = suggestions
            liveIndex = nil
            englishFirst = false
            return
        }

        var seen = Set<String>()
        var list: [Suggestion] = []
        let rawIsASCII = rawInput.allSatisfy { $0.isASCII }
        for candidate in result.mainResults.prefix(30) where !candidate.text.isEmpty {
            guard seen.insert(candidate.text).inserted else { continue }
            let english = rawIsASCII && LanguageArbiter.isEnglishText(candidate.text)
            list.append(Suggestion(text: candidate.text, isEnglish: english, source: .candidate(candidate)))
        }

        let invalid = rawIsASCII && LanguageArbiter.isInvalidRomaji(convertTarget: composing.convertTarget)
        let hasExact = list.contains { $0.isEnglish && $0.text.lowercased() == rawInput.lowercased() }
        // 辞書にない英単語でも、打った通りの英字を確定できるようにする
        if rawIsASCII, LanguageArbiter.isEnglishText(rawInput), !seen.contains(rawInput) {
            list.append(Suggestion(text: rawInput, isEnglish: true, source: .raw))
        }

        let features = LanguageArbiter.Features(
            invalidRomaji: invalid,
            hasUppercase: rawInput.contains(where: { $0.isUppercase }),
            hasExactEnglishWord: hasExact,
            contextLanguage: LanguageArbiter.contextLanguage(of: leftContext),
            historyBias: engine.history.bias(for: rawInput)
        )
        let score = rawIsASCII ? LanguageArbiter.score(features) : -10
        englishScore = score
        suggestions = Self.order(list, score: score, rawInput: rawInput)
        englishFirst = score >= LanguageArbiter.englishFirstThreshold && (suggestions.first?.isEnglish ?? false)

        // 入力中の予測（最大3件）
        var predictionSeen = Set<String>()
        typingPredictions = result.predictionResults.compactMap { candidate in
            guard !candidate.text.isEmpty, !Self.isOnlySymbols(candidate.text),
                  predictionSeen.insert(candidate.text).inserted else { return nil }
            return Suggestion(text: candidate.text, isEnglish: false, source: .candidate(candidate))
        }.prefix(3).map { $0 }
        if englishFirst, let english = suggestions.first, !predictionSeen.contains(english.text) {
            typingPredictions.insert(english, at: 0)
            typingPredictions = Array(typingPredictions.prefix(3))
        }

        // ライブ変換: 入力全体をまとめて変換した最上位の候補
        if justDeleted {
            liveIndex = nil
        } else if englishFirst {
            liveIndex = 0
        } else if composing.convertTarget.count > 1 {
            liveIndex = suggestions.firstIndex { suggestion in
                guard !suggestion.isEnglish, case .candidate(let candidate) = suggestion.source else { return false }
                return coversWholeInput(candidate)
            }
        } else {
            liveIndex = nil
        }
    }

    private func coversWholeInput(_ candidate: Candidate) -> Bool {
        var copy = composing
        copy.prefixComplete(composingCount: candidate.composingCount)
        return copy.isEmpty
    }

    /// 英語らしさの点数に応じて候補の並びを決める
    static func order(_ list: [Suggestion], score: Double, rawInput: String) -> [Suggestion] {
        let english = list.filter { $0.isEnglish }
        guard !english.isEmpty else { return list }
        // 打った綴りと完全に同じもの → 大文字小文字だけ違うもの → その他、の順（同順位は元の順のまま）
        func rank(_ text: String) -> Int {
            if text == rawInput { return 0 }
            if text.lowercased() == rawInput.lowercased() { return 1 }
            return 2
        }
        let exactFirst = english.enumerated()
            .sorted { (rank($0.element.text), $0.offset) < (rank($1.element.text), $1.offset) }
            .map(\.element)
        let others = list.filter { !$0.isEnglish }
        if score >= LanguageArbiter.englishFirstThreshold {
            return exactFirst + others
        }
        if score >= LanguageArbiter.englishSecondThreshold, !others.isEmpty {
            var result = others
            result.insert(exactFirst[0], at: 1)
            result.append(contentsOf: exactFirst.dropFirst())
            return result
        }
        // 日本語優先: 英語候補は後ろへ
        return others + exactFirst
    }

    // MARK: - 確定

    /// 候補を確定する。戻り値は文書に入れる文字列。
    /// 候補が入力の一部だけを変換したもの（最初の文節など）なら、残りは入力中のまま残る。
    public func commit(at index: Int) -> String {
        guard suggestions.indices.contains(index) else { return commitAsIs() }
        return commit(suggestions[index])
    }

    /// 入力中の予測を採用して確定する
    public func commitTypingPrediction(at index: Int) -> String {
        guard typingPredictions.indices.contains(index) else { return commitAsIs() }
        // 予測は入力より長いことがあるので、入力全体を置き換えるものとして扱う
        return commit(typingPredictions[index], replacesWholeInput: true)
    }

    /// 表示中のライブ変換のまま確定する（Enter）
    public func commitLive() -> String {
        if let liveIndex, suggestions.indices.contains(liveIndex) {
            return commit(at: liveIndex)
        }
        return commitAsIs()
    }

    private func commit(_ suggestion: Suggestion, replacesWholeInput: Bool = false) -> String {
        let raw = rawInput
        let ambiguous = suggestions.contains(where: { $0.isEnglish }) && suggestions.contains(where: { !$0.isEnglish })
        switch suggestion.source {
        case .candidate(let candidate):
            engine.converter.setCompletedData(candidate)
            engine.converter.updateLearningData(candidate)
            if replacesWholeInput || coversWholeInput(candidate) {
                composing = ComposingText()
            } else {
                composing.prefixComplete(composingCount: candidate.composingCount)
            }
            if ambiguous { engine.history.record(raw: raw, choseEnglish: suggestion.isEnglish) }
            engine.didCommit()
            if composing.isEmpty {
                engine.converter.stopComposition()
                suggestions = []
                typingPredictions = []
                liveIndex = nil
                englishFirst = false
                lastCommitted = suggestion.isEnglish ? nil : candidate
            } else {
                leftContext = String((leftContext + candidate.text).suffix(40))
                refresh()
            }
            return candidate.text
        case .raw:
            engine.history.record(raw: raw, choseEnglish: true)
            engine.didCommit()
            cancel()
            lastCommitted = nil
            return suggestion.text
        case .diagnostics:
            cancel()
            return ""
        }
    }

    /// 変換せずに、入力中の文字（ひらがな）をそのまま確定する
    public func commitAsIs() -> String {
        let text = composing.convertTarget
        cancel()
        lastCommitted = nil
        return text
    }

    // MARK: - 確定後の「次の候補」

    /// 直前に確定した語に続く候補を計算する（確定直後に呼ぶ）
    public func updatePredictions() {
        guard let last = lastCommitted else {
            clearPredictions()
            return
        }
        let all = engine.converter.requestPostCompositionPredictionCandidates(leftSideCandidate: last, options: engine.options)
        var seen = Set<String>()
        predictionCandidates = all.filter { candidate in
            guard case .additional = candidate.type, !candidate.text.isEmpty,
                  !Self.isOnlySymbols(candidate.text) else { return false }
            return seen.insert(candidate.text).inserted
        }
        predictionCandidates = Array(predictionCandidates.prefix(3))
        predictions = predictionCandidates.map(\.text)
    }

    /// 次の候補を選ぶ。戻り値は文書に入れる文字列。続けて次の候補が出る。
    public func commitPrediction(at index: Int) -> String {
        guard predictionCandidates.indices.contains(index), let last = lastCommitted else { return "" }
        let prediction = predictionCandidates[index]
        engine.converter.updateLearningData(last, with: prediction)
        engine.didCommit()
        lastCommitted = prediction.isTerminal ? nil : prediction.join(to: last)
        updatePredictions()
        return prediction.text
    }

    public func clearPredictions() {
        predictionCandidates = []
        predictions = []
    }

    /// 入力欄を移ったときなど、文脈を断ち切る
    public func resetContext() {
        lastCommitted = nil
        clearPredictions()
    }
}
