import Foundation

/// 「この綴りを打ったとき英語と日本語のどちらを選んだか」の記録。
/// 小さなJSONファイル1つだけで、上限件数を超えたら古いものから捨てる。
public final class LanguageHistory {
    struct Entry: Codable {
        var english: Int
        var japanese: Int
        var lastUsed: TimeInterval
    }

    private var entries: [String: Entry] = [:]
    private let fileURL: URL?
    private let maxEntries: Int
    private var dirty = false

    public init(fileURL: URL?, maxEntries: Int = 3000) {
        self.fileURL = fileURL
        self.maxEntries = maxEntries
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) {
            self.entries = decoded
        }
    }

    static func key(_ raw: String) -> String { raw.lowercased() }

    /// 英語を選んだ回数 − 日本語を選んだ回数
    public func bias(for raw: String) -> Int {
        guard let e = entries[Self.key(raw)] else { return 0 }
        return e.english - e.japanese
    }

    public func record(raw: String, choseEnglish: Bool) {
        let k = Self.key(raw)
        guard !k.isEmpty, k.count <= 40 else { return }
        var e = entries[k] ?? Entry(english: 0, japanese: 0, lastUsed: 0)
        if choseEnglish { e.english += 1 } else { e.japanese += 1 }
        // 古い傾向に縛られすぎないよう、片方が大きくなりすぎたら半分にする
        if e.english + e.japanese > 20 {
            e.english /= 2
            e.japanese /= 2
        }
        e.lastUsed = Date().timeIntervalSince1970
        entries[k] = e
        dirty = true
        if entries.count > maxEntries {
            let overflow = entries.count - maxEntries
            let oldest = entries.sorted { $0.value.lastUsed < $1.value.lastUsed }.prefix(overflow)
            for (key, _) in oldest { entries.removeValue(forKey: key) }
        }
    }

    public func save() {
        guard dirty, let fileURL else { return }
        if let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: fileURL, options: .atomic)
            dirty = false
        }
    }

    public func reset() {
        entries = [:]
        dirty = true
        save()
    }
}
