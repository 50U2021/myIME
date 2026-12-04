import XCTest
@testable import MyIMEEngine

final class LanguageArbiterTests: XCTestCase {
    func testInvalidRomaji() {
        XCTAssertTrue(LanguageArbiter.isInvalidRomaji(convertTarget: "めえてぃんgs"))
        XCTAssertTrue(LanguageArbiter.isInvalidRomaji(convertTarget: "sとれえt"))
        // 打ちかけは不成立にしない
        XCTAssertFalse(LanguageArbiter.isInvalidRomaji(convertTarget: "めえてぃんg"))
        XCTAssertFalse(LanguageArbiter.isInvalidRomaji(convertTarget: "とうky"))
        XCTAssertFalse(LanguageArbiter.isInvalidRomaji(convertTarget: "まで"))
        XCTAssertFalse(LanguageArbiter.isInvalidRomaji(convertTarget: "k"))
    }

    func testContextLanguage() {
        XCTAssertEqual(LanguageArbiter.contextLanguage(of: "This is "), 1)
        XCTAssertEqual(LanguageArbiter.contextLanguage(of: "東京"), -1)
        XCTAssertEqual(LanguageArbiter.contextLanguage(of: "今日は、"), -1)
        XCTAssertEqual(LanguageArbiter.contextLanguage(of: ""), 0)
    }

    private func features(invalid: Bool = false, upper: Bool = false, exact: Bool = false, context: Int = 0, history: Int = 0) -> LanguageArbiter.Features {
        .init(invalidRomaji: invalid, hasUppercase: upper, hasExactEnglishWord: exact, contextLanguage: context, historyBias: history)
    }

    func testMadeAfterEnglishIsEnglishFirst() {
        // "This is made" → made
        let s = LanguageArbiter.score(features(exact: true, context: 1))
        XCTAssertGreaterThanOrEqual(s, LanguageArbiter.englishFirstThreshold)
    }

    func testMadeAfterJapaneseStaysJapanese() {
        // "東京made" → まで
        let s = LanguageArbiter.score(features(exact: true, context: -1))
        XCTAssertLessThan(s, LanguageArbiter.englishSecondThreshold)
    }

    func testMadeWithoutContextShowsEnglishSecond() {
        let s = LanguageArbiter.score(features(exact: true))
        XCTAssertGreaterThanOrEqual(s, LanguageArbiter.englishSecondThreshold)
        XCTAssertLessThan(s, LanguageArbiter.englishFirstThreshold)
    }

    func testInvalidRomajiIsEnglishFirst() {
        XCTAssertGreaterThanOrEqual(LanguageArbiter.score(features(invalid: true, context: -1)), LanguageArbiter.englishFirstThreshold)
    }

    func testHistoryCanFlipTheDecision() {
        // 日本語の後でも、いつも英語を選んでいるなら英語を先に
        XCTAssertGreaterThanOrEqual(LanguageArbiter.score(features(exact: true, context: -1, history: 3)), LanguageArbiter.englishFirstThreshold)
    }

    func testHistoryRecordsAndDecays() {
        let history = LanguageHistory(fileURL: nil)
        for _ in 0..<3 { history.record(raw: "Made", choseEnglish: true) }
        history.record(raw: "made", choseEnglish: false)
        XCTAssertEqual(history.bias(for: "made"), 2)
    }

    func testLatencyPercentiles() {
        var stats = LatencyStats()
        for i in 1...100 { stats.add(milliseconds: Double(i)) }
        XCTAssertEqual(stats.percentile(0.5), 50)
        XCTAssertEqual(stats.percentile(0.99), 99)
    }
}

final class OrderingTests: XCTestCase {
    private func s(_ text: String, english: Bool) -> Suggestion {
        Suggestion(text: text, isEnglish: english, source: .raw)
    }

    func testEnglishFirstPutsExactSpellingOnTop() {
        let list = [s("まで", english: false), s("Made", english: true), s("made", english: true)]
        let ordered = CompositionSession.order(list, score: 3, rawInput: "made")
        XCTAssertEqual(ordered.map(\.text), ["made", "Made", "まで"])
    }

    func testAmbiguousPutsEnglishSecond() {
        let list = [s("まで", english: false), s("迄", english: false), s("made", english: true)]
        let ordered = CompositionSession.order(list, score: 1, rawInput: "made")
        XCTAssertEqual(ordered.map(\.text), ["まで", "made", "迄"])
    }

    func testJapaneseFirstMovesEnglishToEnd() {
        let list = [s("made", english: true), s("まで", english: false), s("迄", english: false)]
        let ordered = CompositionSession.order(list, score: -1, rawInput: "made")
        XCTAssertEqual(ordered.map(\.text), ["まで", "迄", "made"])
    }
}

final class PunctuationTests: XCTestCase {
    func testSymbolOnlyCandidatesAreHidden() {
        XCTAssertTrue(CompositionSession.isOnlySymbols("。"))
        XCTAssertTrue(CompositionSession.isOnlySymbols("！"))
        XCTAssertTrue(CompositionSession.isOnlySymbols("、"))
        XCTAssertFalse(CompositionSession.isOnlySymbols("です。"))
        XCTAssertFalse(CompositionSession.isOnlySymbols("ー"))
    }
}

final class TypoCorrectorTests: XCTestCase {
    func testNeighborsComeFromKeyboardLayout() {
        let n = Set(TypoCorrector.neighbors["n"]!.map(\.key))
        XCTAssertEqual(n, ["b", "m", "h", "j"])
        let a = Set(TypoCorrector.neighbors["a"]!.map(\.key))
        XCTAssertEqual(a, ["s", "q", "z"])
        XCTAssertFalse(a.contains("p"))
    }

    func testAdjacentKeyMistype() {
        // お前ら を onaera と打った（n と m は隣）
        XCTAssertTrue(TypoCorrector.variants(of: "onaera").map(\.text).contains("omaera"))
    }

    func testSwapAndExtraLetter() {
        let swapped = TypoCorrector.variants(of: "ohayuo").map(\.text)
        XCTAssertTrue(swapped.contains("ohayou"))
        let extra = TypoCorrector.variants(of: "kyouu").map(\.text)
        XCTAssertTrue(extra.contains("kyou"))
    }

    func testSameRowIsMoreLikelyThanOtherRows() {
        let variants = TypoCorrector.variants(of: "na")
        let m = variants.first { $0.text == "ma" }!
        let h = variants.first { $0.text == "ha" }!
        XCTAssertLessThan(m.cost, h.cost)
        XCTAssertFalse(variants.map(\.text).contains("na"))
    }

    func testOnlyLowercaseLetters() {
        XCTAssertTrue(TypoCorrector.variants(of: "Tokyo").isEmpty)
        XCTAssertTrue(TypoCorrector.variants(of: "a").isEmpty)
        XCTAssertTrue(TypoCorrector.variants(of: "ab,").isEmpty)
    }

    func testReadsAsKana() {
        XCTAssertTrue(TypoCorrector.readsAsKana("おまえら", allowPendingTail: false))
        XCTAssertFalse(TypoCorrector.readsAsKana("おmえら", allowPendingTail: true))
        XCTAssertFalse(TypoCorrector.readsAsKana("おまえk", allowPendingTail: false))
        XCTAssertTrue(TypoCorrector.readsAsKana("おまえk", allowPendingTail: true))
    }
}
