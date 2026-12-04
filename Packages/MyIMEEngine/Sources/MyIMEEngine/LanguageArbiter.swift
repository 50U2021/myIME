import Foundation

/// 「いま打っている文字列は英語か日本語か」を点数で判定する。
/// 言語を「切り替える」のではなく、両方の候補を出したうえで並び順を決めるために使う。
/// 変換エンジンに依存しない純粋な関数なので、単体テストできる。
public enum LanguageArbiter {
    /// この点数以上なら英語を最優先にする（スペースで英単語＋空白を確定）
    public static let englishFirstThreshold: Double = 2.0
    /// この点数以上なら英語候補を2番目に差し込む
    public static let englishSecondThreshold: Double = 0.5

    public struct Features: Equatable {
        /// ローマ字として成り立たない（途中に変換できない英字が残る）
        public var invalidRomaji: Bool
        /// 大文字を含む
        public var hasUppercase: Bool
        /// 打った文字列と完全一致する英単語候補がある
        public var hasExactEnglishWord: Bool
        /// 直前の文脈: +1 英語っぽい / -1 日本語っぽい / 0 不明
        public var contextLanguage: Int
        /// この綴りで過去に英語を選んだ回数 − 日本語を選んだ回数
        public var historyBias: Int

        public init(invalidRomaji: Bool, hasUppercase: Bool, hasExactEnglishWord: Bool, contextLanguage: Int, historyBias: Int) {
            self.invalidRomaji = invalidRomaji
            self.hasUppercase = hasUppercase
            self.hasExactEnglishWord = hasExactEnglishWord
            self.contextLanguage = contextLanguage
            self.historyBias = historyBias
        }
    }

    public static func score(_ f: Features) -> Double {
        var s = 0.0
        if f.invalidRomaji { s += 3.0 }
        if f.hasUppercase { s += 1.5 }
        if f.hasExactEnglishWord { s += 1.0 }
        if f.contextLanguage > 0 { s += 1.5 }
        if f.contextLanguage < 0 { s -= 1.0 }
        // 自分の過去の選択は強く効かせるが、上限をつける
        s += max(-3.0, min(3.0, Double(f.historyBias)))
        return s
    }

    /// ローマ字→かな変換後の文字列に、末尾以外で英字が残っていればローマ字として不成立。
    /// 例: "meeting" → "めえてぃんg"（末尾の g は打ちかけなので許す）, "street" → "sとれえt"
    public static func isInvalidRomaji(convertTarget: String) -> Bool {
        var chars = Array(convertTarget)
        guard chars.count >= 2 else { return false }
        // 末尾の打ちかけ部分（1文字、または "ky" のような許される2文字）を除く
        let tail = String(chars.suffix(2)).lowercased()
        if romajiPendingPairs.contains(tail) {
            chars.removeLast(2)
        } else {
            chars.removeLast(1)
        }
        return chars.contains(where: { $0.isASCII && $0.isLetter })
    }

    /// 打ちかけのローマ字として末尾に残ってよい2文字（"ky" → きゃ行の途中 など）
    static let romajiPendingPairs: Set<String> = [
        "ky", "sh", "ch", "ts", "ny", "hy", "my", "ry", "gy", "zy", "jy", "by", "py",
        "dy", "ty", "th", "dh", "wh", "kw", "gw", "fy", "vy", "sy", "cy", "xy", "ly", "xt", "lt", "xk", "lk"
    ]

    /// 直前の文脈が英語か日本語か。空白は読み飛ばす。
    public static func contextLanguage(of leftContext: String) -> Int {
        guard let c = leftContext.reversed().first(where: { !$0.isWhitespace }) else { return 0 }
        if c.isASCII && (c.isLetter || c == "," || c == "'") { return 1 }
        if isJapaneseCharacter(c) { return -1 }
        return 0
    }

    static func isJapaneseCharacter(_ c: Character) -> Bool {
        for scalar in c.unicodeScalars {
            switch scalar.value {
            case 0x3040...0x30FF, // ひらがな・カタカナ
                 0x3000...0x303F, // 和文の記号（、。など）
                 0x4E00...0x9FFF, // 漢字
                 0xFF01...0xFF60: // 全角記号
                return true
            default:
                continue
            }
        }
        return false
    }

    /// 英単語として扱う候補か（ASCIIのみで英字を含む）
    public static func isEnglishText(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy({ $0.isASCII }) && text.contains(where: { $0.isLetter })
    }
}
