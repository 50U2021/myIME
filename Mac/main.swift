import Cocoa
import InputMethodKit
import MyIMEEngine

/// 入力メソッドはこのプロセス1つで全アプリの入力を受け持つ。
/// 変換エンジン（辞書）もプロセスに1つだけ。
enum Shared {
    static let engine: IMEEngine = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        return IMEEngine(
            storageDirectory: base.appendingPathComponent("MyIME", isDirectory: true),
            versionString: "MyIME for Mac \(version)"
        )
    }()
    static let candidatePanel = CandidatePanel()
}

let connectionName = Bundle.main.object(forInfoDictionaryKey: "InputMethodConnectionName") as? String ?? "MyIME_Connection"
let server = IMKServer(name: connectionName, bundleIdentifier: Bundle.main.bundleIdentifier)
withExtendedLifetime(server) {
    NSApplication.shared.run()
}
