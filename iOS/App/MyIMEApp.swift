import SwiftUI

@main
struct MyIMEApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

/// キーボードの追加方法と、試し打ち用の入力欄だけのアプリ
struct ContentView: View {
    @State private var text = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("キーボードの追加") {
                    Text("1. 設定 → 一般 → キーボード → キーボード → 新しいキーボードを追加")
                    Text("2. 「他社製キーボード」の中の MyIME を選ぶ")
                    Text("3. 入力中に 🌐 キーを長押しして MyIME に切り替える")
                    Button("設定を開く") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                }
                Section("試し打ち") {
                    TextField("ここで試せます", text: $text, axis: .vertical)
                        .lineLimit(3...8)
                }
                Section("使い方") {
                    Text("ローマ字で打つと日本語と英語の候補が混ざって出ます。英語と判定された時はスペースで英単語＋空白を確定します。")
                    Text("「zzstats」と打つと、1打鍵の処理時間（p50 / p99）とメモリ使用量が候補に出ます。")
                    Text("打った内容はiPhoneの外に送りません（ネットワークを使いません）。")
                }
            }
            .navigationTitle("MyIME")
        }
    }
}
