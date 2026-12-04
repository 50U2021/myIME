#!/bin/bash
# MyIME のセットアップ（Macで実行）
#   ./setup_mac.sh update   … GitHubから最新版を取ってきて、Mac版を作り直す（普段はこれだけ）
#   ./setup_mac.sh          … Mac版をビルドしてインストール
#   ./setup_mac.sh ios      … iPhone版をビルドして、USB接続中のiPhoneに入れる
#   ./setup_mac.sh test     … 共通エンジンのテストを実行
#   ./setup_mac.sh project  … Xcodeのプロジェクトを作り直すだけ
#   ./setup_mac.sh agent    … ログイン時の自動起動だけ設定する
#   ./setup_mac.sh uninstall … Mac版を削除する
# macOS標準の bash 3.2 で動くように書いている（日本語の隣の変数は必ず ${...} で囲む）
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${ROOT}"
MODE="${1:-mac}"

# update: GitHubから最新版を取得して、Mac版を作り直す（スクリプト自体も新しくなるので取り直してから実行）
if [ "${MODE}" = "update" ]; then
    printf '\n==> %s\n' "GitHubから最新版を取得"
    git -C "${ROOT}" pull --ff-only
    exec "${ROOT}/setup_mac.sh" mac
fi
TOOLS="${ROOT}/.tools"
DERIVED="${ROOT}/build/DerivedData"

say() { printf '\n==> %s\n' "$1"; }
die() { printf '\n[エラー] %s\n' "$1" >&2; exit 1; }

check_xcode() {
    if [ ! -d "$(xcode-select -p 2>/dev/null)" ] || ! xcode-select -p 2>/dev/null | grep -q "Xcode"; then
        die "Xcode が選ばれていません。App Store から Xcode を入れて一度起動し、次を実行してください: sudo xcode-select -s /Applications/Xcode.app"
    fi
    if ! xcodebuild -license check >/dev/null 2>&1; then
        die "Xcode の利用規約にまだ同意していません。次を実行してから、もう一度このスクリプトを実行してください: sudo xcodebuild -license accept"
    fi
    if ! xcodebuild -checkFirstLaunchStatus >/dev/null 2>&1; then
        die "Xcode の初回セットアップが終わっていません。次を実行してください: sudo xcodebuild -runFirstLaunch"
    fi
    if ! xcodebuild -version >/dev/null 2>&1; then
        die "Xcode が見つかりません。App Store から Xcode を入れて一度起動し、次を実行してください: sudo xcode-select -s /Applications/Xcode.app"
    fi
    local version
    version="$(xcodebuild -version | head -1 | awk '{print $2}')"
    local major="${version%%.*}"
    local rest="${version#*.}"
    local minor="${rest%%.*}"
    if [ "${major}" -lt 16 ] || { [ "${major}" -eq 16 ] && [ "${minor}" -lt 4 ]; }; then
        die "Xcode ${version} は古すぎます（16.4 以上が必要）。App Store で更新してください。"
    fi
    echo "Xcode ${version}"
}

ensure_xcodegen() {
    if command -v xcodegen >/dev/null 2>&1; then
        XCODEGEN="$(command -v xcodegen)"
        return
    fi
    if [ -x "${TOOLS}/xcodegen/bin/xcodegen" ]; then
        XCODEGEN="${TOOLS}/xcodegen/bin/xcodegen"
        return
    fi
    say "XcodeGen をダウンロードします（このフォルダの .tools に置くだけで、Macには何もインストールしません）"
    mkdir -p "${TOOLS}"
    curl -fL --retry 3 -o "${TOOLS}/xcodegen.zip" https://github.com/yonaskolb/XcodeGen/releases/latest/download/xcodegen.zip
    (cd "${TOOLS}" && rm -rf xcodegen && unzip -q xcodegen.zip && rm xcodegen.zip)
    XCODEGEN="${TOOLS}/xcodegen/bin/xcodegen"
}

detect_team() {
    # キーチェーンにある Apple Development 証明書から Team ID を探す
    security find-certificate -a -c "Apple Development" -p 2>/dev/null \
        | openssl x509 -noout -subject 2>/dev/null \
        | sed -n 's/.*OU *= *\([A-Z0-9]\{10\}\).*/\1/p' | head -1 || true
}

ensure_local_config() {
    if [ -f "${ROOT}/Local.xcconfig" ]; then
        return
    fi
    say "初回設定"
    local user_part
    user_part="$(whoami | tr -cd 'A-Za-z0-9' | tr 'A-Z' 'a-z')"
    [ -n "${user_part}" ] || user_part="me"
    local prefix="dev.myime.${user_part}"
    local team
    team="$(detect_team)"
    if [ -n "${team}" ]; then
        echo "Team ID を見つけました: ${team}"
    else
        echo "iPhone版にはApple IDのTeam IDが要ります（Mac版だけなら空欄でOK）。"
        echo "確認方法: Xcode → Settings → Accounts → Apple IDを追加 → Personal Team の Team ID"
        printf 'Team ID（10文字。分からなければそのまま Enter）: '
        read -r team || true
    fi
    cat > "${ROOT}/Local.xcconfig" <<CONFIG
// このMacだけの設定（Gitには入れない）
BUNDLE_ID_PREFIX = ${prefix}
DEVELOPMENT_TEAM = ${team}
CONFIG
    echo "Local.xcconfig を作りました（BUNDLE_ID_PREFIX = ${prefix}）"
}

generate_project() {
    ensure_xcodegen
    ensure_local_config
    say "Xcodeプロジェクトを生成"
    "${XCODEGEN}" generate --spec "${ROOT}/project.yml" --quiet
}

build_mac() {
    say "Mac版をビルド（初回は辞書などのダウンロードで数分かかります）"
    xcodebuild -project MyIME.xcodeproj -scheme MyIMEMac -configuration Release \
        -derivedDataPath "${DERIVED}" -destination 'platform=macOS' build | tail -5
    local app="${DERIVED}/Build/Products/Release/MyIME.app"
    [ -d "${app}" ] || die "ビルド結果が見つかりません: ${app}"

    say "~/Library/Input Methods にインストール"
    mkdir -p "${HOME}/Library/Input Methods"
    pkill -x MyIME 2>/dev/null || true
    rm -rf "${HOME}/Library/Input Methods/MyIME.app"
    ditto "${app}" "${HOME}/Library/Input Methods/MyIME.app"
    echo "インストールしました（バージョン $(defaults read "${HOME}/Library/Input Methods/MyIME.app/Contents/Info.plist" CFBundleShortVersionString)）。"

    say "macOS に入力ソースとして登録"
    xcrun swift "${ROOT}/Tools/register_input_source.swift" "${HOME}/Library/Input Methods/MyIME.app" \
        || echo "（自動登録できませんでした。下の手順で追加してください）"

    install_launch_agent
    cat <<'MSG'

次の手順で有効にしてください（初回だけ）:
  1. メニューバーの入力メニュー（「A」や「あ」のアイコン）に「MyIME（日本語）」があれば、それを選ぶだけです
  2. 無い場合: システム設定 → キーボード → 入力ソース「編集…」→ 左下の「＋」→「日本語」→「MyIME（日本語）」
  3. それでも無い場合: 一度ログアウトしてログインし直してから、もう一度 ./setup_mac.sh

使い方:
  ・ローマ字で打つと、日本語と英語の候補が混ざって出ます
  ・スペース: 変換（英語と判定された時は英単語＋空白で確定）
  ・Tab: 先頭の候補で確定 / ↑↓: 候補を選ぶ / 1〜9: 番号で選ぶ / Enter: 確定
  ・確定後に「次の候補」が出たら Tab で選んで Enter
  ・「zzstats」と打つと、処理時間（p50/p99）とメモリ使用量を表示
MSG
}

build_ios() {
    grep -q '^DEVELOPMENT_TEAM = [A-Z0-9]\{10\}' "${ROOT}/Local.xcconfig" \
        || die "Local.xcconfig の DEVELOPMENT_TEAM が空です。Team ID を書き込んでから再実行してください。"
    say "iPhone版をビルド"
    xcodebuild -project MyIME.xcodeproj -scheme MyIMEiOS -configuration Release \
        -derivedDataPath "${DERIVED}" -destination 'generic/platform=iOS' \
        -allowProvisioningUpdates build | tail -5
    local app="${DERIVED}/Build/Products/Release-iphoneos/MyIME.app"
    [ -d "${app}" ] || die "ビルド結果が見つかりません: ${app}"

    say "USB接続中のiPhoneを探す"
    local device
    device="$(xcrun devicectl list devices 2>/dev/null | awk '/iPhone/ && /(available|connected)/ {for (i=1;i<=NF;i++) if (length($i) == 36 && $i ~ /^[0-9A-F-]+$/) {print $i; exit}}')"
    if [ -z "${device}" ]; then
        echo "iPhoneが見つかりませんでした。USBで接続して「このコンピュータを信頼」を選んでから再実行するか、"
        echo "Xcodeで MyIME.xcodeproj を開き、スキーム MyIMEiOS・接続中のiPhoneを選んで ▶ を押してください。"
        echo "ビルド済みアプリ: ${app}"
        return
    fi
    xcrun devicectl device install app --device "${device}" "${app}"
    cat <<'MSG'

iPhoneに入れました。初回だけ:
  1. iPhoneの 設定 → 一般 → VPNとデバイス管理 → 自分のApple ID を「信頼」
  2. 設定 → 一般 → キーボード → キーボード → 新しいキーボードを追加 → MyIME
  3. 入力中に 🌐 を長押しして MyIME に切り替え
※ 無料のApple IDだと7日で期限が切れます。切れたら ./setup_mac.sh ios をもう一度実行してください。
MSG
}

# ログイン時にMyIMEを起動し、落ちたら立ち上げ直す（macOSが自動で起動しない場合の対策）
install_launch_agent() {
    say "ログイン時の自動起動を設定"
    local label="dev.myime.MyIME"
    local plist="${HOME}/Library/LaunchAgents/${label}.plist"
    local exe="${HOME}/Library/Input Methods/MyIME.app/Contents/MacOS/MyIME"
    mkdir -p "${HOME}/Library/LaunchAgents"
    cat > "${plist}" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${label}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${exe}</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ProcessType</key>
    <string>Interactive</string>
    <key>LimitLoadToSessionType</key>
    <string>Aqua</string>
</dict>
</plist>
PLIST
    launchctl bootout "gui/$(id -u)/${label}" 2>/dev/null || true
    launchctl bootstrap "gui/$(id -u)" "${plist}"
    sleep 1
    if pgrep -x MyIME >/dev/null; then
        echo "MyIME を起動しました（次回からはログイン時に自動で起動します）"
    else
        echo "MyIME が起動していません。次を実行して出たエラーを教えてください:"
        echo "  ${exe}"
    fi
}

uninstall() {
    say "MyIME を削除"
    launchctl bootout "gui/$(id -u)/dev.myime.MyIME" 2>/dev/null || true
    rm -f "${HOME}/Library/LaunchAgents/dev.myime.MyIME.plist"
    pkill -x MyIME 2>/dev/null || true
    rm -rf "${HOME}/Library/Input Methods/MyIME.app"
    echo "削除しました。入力ソースの一覧から消えない場合は、ログインし直してください。"
}

run_tests() {
    say "共通エンジンのテスト"
    swift test --package-path "${ROOT}/Packages/MyIMEEngine"
}

case "${MODE}" in
    mac|ios|test|project) check_xcode ;;
esac
case "${MODE}" in
    mac) generate_project; build_mac ;;
    ios) generate_project; build_ios ;;
    test) run_tests ;;
    agent) install_launch_agent ;;
    uninstall) uninstall ;;
    project) generate_project; echo "MyIME.xcodeproj を作りました。open MyIME.xcodeproj で開けます。" ;;
    *) die "使い方: ./setup_mac.sh [update|mac|ios|test|project|agent|uninstall]" ;;
esac
