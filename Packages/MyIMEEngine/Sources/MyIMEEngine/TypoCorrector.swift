import Foundation

/// 打ち間違いの「直し案」を作る。単語ごとのルールは持たず、キーボードの形だけを使う。
///
/// 打った英字に対して、次の3種類の「1か所だけの打ち間違い」を考える。
/// - 隣のキーを押した（n → m など。キーの位置の距離から隣を求める）
/// - 2文字の順番が入れ替わった（ohayuo → ohayou）
/// - 余計な1文字が入った（kyouu → kyou）
/// どれが正しいかは決めない。変換エンジンで変換して、打った通りより明らかに自然な時だけ候補に出す（判定は Engine 側）。
enum TypoCorrector {
    struct Variant: Equatable {
        let text: String
        /// 打ち間違いとしての起こりにくさ（小さいほど起こりやすい）
        let cost: Double
    }

    /// QWERTY の3段。段ごとのずれ（キー幅単位）は実際のキーボードに合わせる
    private static let rows: [(keys: String, offset: Double)] = [
        ("qwertyuiop", 0),
        ("asdfghjkl", 0.25),
        ("zxcvbnm", 0.75),
    ]

    private static let positions: [Character: (x: Double, y: Double)] = {
        var result: [Character: (x: Double, y: Double)] = [:]
        for (y, row) in rows.enumerated() {
            for (x, key) in row.keys.enumerated() {
                result[key] = (Double(x) + row.offset, Double(y))
            }
        }
        return result
    }()

    /// キーごとの隣のキーと、その起こりやすさ（同じ段の左右が一番起こりやすい）
    static let neighbors: [Character: [(key: Character, cost: Double)]] = {
        var result: [Character: [(key: Character, cost: Double)]] = [:]
        for (key, p) in positions {
            var list: [(key: Character, cost: Double)] = []
            for (other, q) in positions where other != key {
                let dx = q.x - p.x, dy = q.y - p.y
                let distance = (dx * dx + dy * dy).squareRoot()
                guard distance < 1.2 else { continue }
                list.append((other, dy == 0 ? 1.0 : 1.3))
            }
            result[key] = list.sorted { ($0.cost, String($0.key)) < ($1.cost, String($1.key)) }
        }
        return result
    }()

    /// 1か所だけ打ち間違えたと考えた時の、元の綴りの候補。起こりやすい順に並ぶ。
    /// 小文字の英字だけの入力が対象（大文字や記号を含むなら空）
    static func variants(of raw: String) -> [Variant] {
        let chars = Array(raw)
        guard chars.count >= 2, chars.allSatisfy({ $0.isASCII && $0.isLowercase && $0.isLetter }) else { return [] }
        var seen: Set<String> = [raw]
        var result: [Variant] = []
        func add(_ c: [Character], _ cost: Double) {
            let text = String(c)
            if seen.insert(text).inserted {
                result.append(Variant(text: text, cost: cost))
            }
        }
        // 隣のキー
        for i in chars.indices {
            for (key, cost) in neighbors[chars[i]] ?? [] {
                var c = chars
                c[i] = key
                add(c, cost)
            }
        }
        // 入れ替わり
        for i in 0..<(chars.count - 1) where chars[i] != chars[i + 1] {
            var c = chars
            c.swapAt(i, i + 1)
            add(c, 1.2)
        }
        // 余計な1文字（同じ文字の連打や、隣のキーを一緒に押した時に起きやすい）
        for i in chars.indices where chars.count >= 3 {
            var c = chars
            c.remove(at: i)
            let nearby = (i > 0 && isNear(chars[i], chars[i - 1])) || (i + 1 < chars.count && isNear(chars[i], chars[i + 1]))
            add(c, nearby ? 1.3 : 1.8)
        }
        // 安定した順に（同じ起こりやすさなら前の方の打ち間違いから）
        return result.enumerated()
            .sorted { ($0.element.cost, $0.offset) < ($1.element.cost, $1.offset) }
            .map(\.element)
    }

    /// 同じキーか、隣のキー
    static func isNear(_ a: Character, _ b: Character) -> Bool {
        a == b || (neighbors[a]?.contains { $0.key == b } ?? false)
    }

    /// ローマ字としてきれいに読めるか（途中にかなにならない英字が残らない）
    /// 末尾の打ちかけ（「k」「ky」など）は、元の入力にも打ちかけがある時だけ許す
    static func readsAsKana(_ convertTarget: String, allowPendingTail: Bool) -> Bool {
        let latinCount = convertTarget.filter { $0.isASCII && $0.isLetter }.count
        if latinCount == 0 { return true }
        guard allowPendingTail else { return false }
        return !LanguageArbiter.isInvalidRomaji(convertTarget: convertTarget)
    }
}
