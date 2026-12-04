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
        /// 打ち間違いの直し案。番号は CompositionSession.correctionInputs の位置
        case correction(Candidate, Int)
        /// 区切りを変えた時の、先頭の区切り（文節）だけの候補
        case clause(Candidate)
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
    /// 打ち間違いの直し案を探すのにかかった時間
    public internal(set) var typoLatency = LatencyStats()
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

    /// 打ち間違いの直し案を調べる時の設定。最上位の候補だけ要るので軽くする
    var correctionOptions: ConvertRequestOptions {
        var o = options
        o.N_best = 3
        o.requireJapanesePrediction = .disabled
        o.englishCandidateInRoman2KanaInput = false
        o.specialCandidateProviders = []
        return o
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
        let typo = typoLatency.percentile(0.99).map { String(format: "%.0fms", $0) } ?? "-"
        return "p50 \(p50) / p99 \(p99) / 直し案p99 \(typo) / mem \(mem) / n=\(latency.count)"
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

    // 区切り（文節）: 先頭から何文字（かな）だけを変換するか。nil なら入力全体
    public private(set) var clauseLength: Int?
    /// 変換エンジンが考えた、先頭の区切りの長さ（←を押した時の最初の区切り）
    private var naturalFirstClauseLength: Int?

    // 打ち間違いの直し案（スペースで変換を始めた時に1回だけ調べる）
    private var correctionInputs: [ComposingText] = []
    private var correctionsChecked = false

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
            return suggestions[liveIndex].text + clauseRemainder
        }
        return composing.convertTarget
    }

    /// 区切りを変えている時の、変換しない残りの部分（ひらがな）。区切っていなければ空
    public var clauseRemainder: String {
        guard let clauseLength else { return "" }
        return String(composing.convertTarget.dropFirst(clauseLength))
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
        clauseLength = nil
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
        clauseLength = nil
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
        correctionInputs = []
        correctionsChecked = false
        clauseLength = nil
        naturalFirstClauseLength = nil
    }

    // MARK: - 区切り（文節）

    /// 先頭の区切りを縮める（delta < 0）・伸ばす（delta > 0）。
    /// 縮めると、先頭の部分だけの候補（例: よんだい → 四大）が出る。確定すると残りが入力中に残る。
    /// - Returns: 区切りが変わったら true
    @discardableResult
    public func resizeClause(by delta: Int) -> Bool {
        guard isComposing, !englishFirst else { return false }
        let total = composing.convertTarget.count
        guard total >= 2 else { return false }
        let next: Int
        if let clauseLength {
            next = clauseLength + delta
        } else if delta < 0 {
            // 最初の1回は、変換エンジンが考えた区切りから始める
            if let natural = naturalFirstClauseLength, natural < total {
                next = natural
            } else {
                next = total + delta
            }
        } else {
            return false
        }
        let clamped = max(1, min(total, next))
        let newLength: Int? = clamped >= total ? nil : clamped
        guard newLength != clauseLength else { return false }
        clauseLength = newLength
        refresh()
        return true
    }

    /// 区切った先頭部分だけを変換して候補にする
    private func refreshClause(_ length: Int) {
        var head = composing
        head.deleteBackwardFromCursorPosition(count: composing.convertTarget.count - length)
        let result = engine.converter.requestCandidates(head, options: engine.options)
        var seen = Set<String>()
        var list: [Suggestion] = []
        for candidate in result.mainResults where !candidate.text.isEmpty && !Self.isOnlySymbols(candidate.text) {
            guard Self.covers(candidate, head), seen.insert(candidate.text).inserted else { continue }
            list.append(Suggestion(text: candidate.text, isEnglish: false, source: .clause(candidate)))
        }
        // ひらがなのままも選べるように
        let kana = head.convertTarget
        if !seen.contains(kana) {
            let candidate = Candidate(text: kana, value: -100, composingCount: .surfaceCount(kana.count),
                                      lastMid: 0, data: [])
            list.append(Suggestion(text: kana, isEnglish: false, source: .clause(candidate)))
        }
        suggestions = list
        typingPredictions = []
        liveIndex = list.isEmpty ? nil : 0
        englishFirst = false
        // 変換エンジンの状態を入力全体に戻しておく（確定時のずれを防ぐ）
        _ = engine.converter.requestCandidates(composing, options: engine.options)
    }

    private func refresh() {
        correctionInputs = []
        correctionsChecked = false
        if let clauseLength {
            refreshClause(clauseLength)
            return
        }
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
        naturalFirstClauseLength = result.firstClauseResults.first.map { candidate in
            var rest = composing
            rest.prefixComplete(composingCount: candidate.composingCount)
            return composing.convertTarget.count - rest.convertTarget.count
        }
        for candidate in result.mainResults.prefix(60) where !candidate.text.isEmpty {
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
        Self.covers(candidate, composing)
    }

    private static func covers(_ candidate: Candidate, _ input: ComposingText) -> Bool {
        var copy = input
        copy.prefixComplete(composingCount: candidate.composingCount)
        return copy.isEmpty
    }

    // MARK: - 打ち間違いの直し案

    /// 1か所の打ち間違いにかける重み（変換エンジンの点数の単位）。起こりやすさ(cost)に掛けて使う
    static let typoPenalty: Float = 4
    /// これ以上はっきり自然なら、直し案を候補の先頭に置く
    static let strongCorrectionMargin: Float = 6
    /// 直し案を探すのに使ってよい時間（秒）。長い文でも変換が遅くならないように打ち切る
    static let typoTimeBudget: Double = 0.08

    /// 打ち間違いの直し案を探して、候補に加える。スペースで変換を始める時に呼ぶ。
    /// 単語ごとのルールは使わない。キーボードで隣のキー・入れ替わり・余計な1文字を考え、
    /// 変換した結果が打った通りより明らかに自然な時だけ候補に出す。
    /// - Returns: 直し案を加えたら true
    @discardableResult
    public func addTypoCorrections() -> Bool {
        guard isComposing, !correctionsChecked, !englishFirst, clauseLength == nil else { return false }
        correctionsChecked = true
        // ローマ字で打った入力だけが対象（大文字・記号・かなを含むなら調べない）
        let allRoman = composing.input.allSatisfy { element in
            if case .roman2kana = element.inputStyle { return true }
            return false
        }
        guard allRoman else { return false }
        // 打った通りに変換した時の、入力全体をまとめた最上位の候補
        let literal = suggestions.lazy.compactMap { suggestion -> Candidate? in
            guard !suggestion.isEnglish, case .candidate(let candidate) = suggestion.source,
                  self.coversWholeInput(candidate) else { return nil }
            return candidate
        }.first
        guard let literal else { return false }

        let raw = rawInput
        let hasPendingTail = composing.convertTarget.last.map { $0.isASCII && $0.isLetter } ?? false
        let options = engine.correctionOptions
        let start = DispatchTime.now()
        var found: [(candidate: Candidate, input: ComposingText, gain: Float)] = []
        for variant in TypoCorrector.variants(of: raw) {
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000_000
            if elapsed > Self.typoTimeBudget { break }
            var input = ComposingText()
            input.insertAtCursorPosition(variant.text, inputStyle: .roman2kana)
            // ローマ字として読めない綴りは変換するまでもなく捨てる
            guard TypoCorrector.readsAsKana(input.convertTarget, allowPendingTail: hasPendingTail) else { continue }
            let result = engine.converter.requestCandidates(input, options: options)
            guard let best = result.mainResults.first(where: { candidate in
                !LanguageArbiter.isEnglishText(candidate.text) && Self.covers(candidate, input)
            }) else { continue }
            let gain = Float(best.value) - Float(literal.value) - Float(variant.cost) * Self.typoPenalty
            if gain > 0, best.text != literal.text {
                found.append((best, input, gain))
            }
        }
        // 変換エンジンの状態を、いま入力中の文字に戻す
        _ = engine.converter.requestCandidates(composing, options: engine.options)
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
        engine.typoLatency.add(milliseconds: elapsed)

        var seenText = Set<String>()
        let best = found.sorted { $0.gain > $1.gain }
            .filter { seenText.insert($0.candidate.text).inserted }
            .prefix(2)
        guard let top = best.first else { return false }

        let liveTextBefore = liveIndex.map { suggestions[$0].text }
        var list = suggestions.filter { !seenText.contains($0.text) }
        var insertAt = top.gain >= Self.strongCorrectionMargin ? 0 : min(1, list.count)
        for item in best {
            correctionInputs.append(item.input)
            let suggestion = Suggestion(text: item.candidate.text, isEnglish: false,
                                        source: .correction(item.candidate, correctionInputs.count - 1))
            list.insert(suggestion, at: insertAt)
            insertAt += 1
        }
        suggestions = list
        if let liveTextBefore {
            liveIndex = suggestions.firstIndex { $0.text == liveTextBefore }
        }
        return true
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
        if clauseLength != nil, let liveIndex, suggestions.indices.contains(liveIndex) {
            // 区切っている時は、先頭の区切りを確定してから残りもそのまま確定する
            let head = commit(at: liveIndex)
            return isComposing ? head + commitLive() : head
        }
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
        case .clause(let candidate):
            guard let length = clauseLength else { return commitAsIs() }
            if !candidate.data.isEmpty {
                engine.converter.updateLearningData(candidate)
            }
            composing.prefixComplete(composingCount: .surfaceCount(length))
            clauseLength = nil
            // 区切り直した後は、変換エンジンの途中経過を使わずに計算し直す
            engine.converter.stopComposition()
            engine.didCommit()
            if composing.isEmpty {
                cancel()
                lastCommitted = candidate.data.isEmpty ? nil : candidate
            } else {
                leftContext = String((leftContext + candidate.text).suffix(40))
                refresh()
            }
            return candidate.text
        case .correction(let candidate, let index):
            guard correctionInputs.indices.contains(index) else { return commitAsIs() }
            // 直した綴りを入力中の文字にしてから、普通の候補と同じように確定する
            composing = correctionInputs[index]
            _ = engine.converter.requestCandidates(composing, options: engine.options)
            let fixed = Suggestion(text: candidate.text, isEnglish: false, source: .candidate(candidate))
            return commit(fixed, replacesWholeInput: true)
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
