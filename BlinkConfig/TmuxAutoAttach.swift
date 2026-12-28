//////////////////////////////////////////////////////////////////////////////////
//
// 64_MoshTerm カスタム
//
// tmux 自動アタッチ:
// ホスト設定で有効にすると、接続時に `tmux new -A -s <セッション名>` を実行して
// サーバー側の tmux セッションへ自動アタッチする（Mosh / SSH 共通）。
// 回線断やアプリ kill 後も、再接続すれば同じ tmux セッションに戻れる。
//
// This file is part of a fork of Blink (GPL-3.0).
// 本ファイルも GPL-3.0 で提供される。
//
//////////////////////////////////////////////////////////////////////////////////

import Foundation

public enum TmuxAutoAttach {

  public static let defaultSessionName = "main"

  /// 接続コマンドにそのまま埋め込める tmux セッション名か（英数と _ - だけ）。
  ///
  /// `.` は通さない。tmux は `-s a.b` で作るときは名前をそのまま受け取るが、同じ名前へ
  /// `tmux new -A -s a.b` で戻ろうとすると `a.b` を「セッション a のペイン b」と読み、
  /// `can't find pane: b` で失敗する（tmux 3.x で実測）。作れても二度と戻れない名前になる。
  ///
  /// サーバーに実在する名前を選んで開く場面では、`sanitizedSessionName` ではなくこちらで
  /// 判定する。`sanitizedSessionName` は合わない名前を既定名（main）へ置き換えるため、
  /// 選んだものと別のセッションへつながる（無ければ main を新しく作る）。
  public static func isSafeSessionName(_ name: String) -> Bool {
    !name.isEmpty
      && name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") })
  }

  /// tmux のセッション名として安全な文字だけを許可する。
  /// コマンド文字列としてシェルに渡るため、記号は英数と _ - に限定する。
  /// 合わない名前は既定名に置き換える。ホスト設定で決める「これから作る名前」用で、
  /// サーバーに実在する名前には使わない（`isSafeSessionName` を使う）。
  public static func sanitizedSessionName(_ name: String?) -> String {
    guard
      let name = name?.trimmingCharacters(in: .whitespacesAndNewlines),
      isSafeSessionName(name)
    else {
      return defaultSessionName
    }
    return name
  }

  /// ホストで自動アタッチが有効なときの接続時コマンド。無効なら nil。
  public static func command(for host: BKHosts?) -> String? {
    guard let host, host.tmuxAutoAttach?.boolValue == true else {
      return nil
    }
    return "tmux new -A -s \(sanitizedSessionName(host.tmuxSessionName))"
  }

  /// ssh_config へ注入するエントリ。
  /// 呼び出し側で sshConfigAttachment より後ろに追加すること
  /// （ssh_config は先勝ちのため、ユーザーの明示設定が優先される）。
  public static func sshConfigEntries(for host: BKHosts) -> [(String, Any)] {
    guard let command = command(for: host) else {
      return []
    }
    return [
      ("RemoteCommand", command),
      ("RequestTTY", "yes"),
    ]
  }
}
