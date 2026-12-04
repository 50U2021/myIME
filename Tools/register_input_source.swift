// 入力メソッドを macOS に登録して有効にする（ログインし直さなくても入力メニューに出るようにする）
// 使い方: xcrun swift Tools/register_input_source.swift "<MyIME.app のパス>"
import Carbon
import Foundation

guard CommandLine.arguments.count >= 2 else {
    print("使い方: register_input_source.swift <MyIME.app>")
    exit(1)
}
let appURL = URL(fileURLWithPath: CommandLine.arguments[1])
guard let bundleID = Bundle(url: appURL)?.bundleIdentifier else {
    print("アプリが読めません: \(appURL.path)")
    exit(1)
}

let status = TISRegisterInputSource(appURL as CFURL)
print(status == noErr ? "登録しました: \(bundleID)" : "登録に失敗しました（コード \(status)）")

let filter = [kTISPropertyBundleID as String: bundleID] as CFDictionary
let sources = (TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource]) ?? []
if sources.isEmpty {
    print("入力ソースが見つかりません。一度ログアウトしてログインし直してください。")
    exit(2)
}
for source in sources {
    let idPointer = TISGetInputSourceProperty(source, kTISPropertyInputSourceID)
    let id = idPointer.map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String } ?? "?"
    let result = TISEnableInputSource(source)
    print(result == noErr ? "有効にしました: \(id)" : "有効化に失敗: \(id)（コード \(result)）")
}
