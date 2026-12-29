////////////////////////////////////////////////////////////////////////////////
//
// MoshTerm — Blink Shell フォークへの追加コード（GPL-3.0）
//
// This file is part of a fork of Blink.
//
// Blink is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// Blink is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License
// along with Blink. If not, see <http://www.gnu.org/licenses/>.
//
////////////////////////////////////////////////////////////////////////////////

import Citadel
import Foundation

/// 履歴の取得に失敗した理由（画面にそのまま出す）
enum MTTmuxHistoryError: LocalizedError {
  case sessionNotFound(String)

  var errorDescription: String? {
    switch self {
    case .sessionNotFound(let name):
      return "tmux セッション「\(name)」がサーバーに見つかりません。"
    }
  }
}

/// サーバーの tmux から、画面の履歴（スクロールバック）をまとめて取ってくる。
///
/// Mosh は見えている画面だけを送るので、過去の出力はアプリ側に無い。端末の上で
/// なぞる動きはホイールの信号にして tmux へ送っているが、1 回ごとにサーバーとの
/// 往復が挟まり、tmux は 1 回で 5 行動かすのでカクカクする。画面を丸ごと使うアプリ
/// （alternate screen）のペインでは戻れないこともある。
/// そこで履歴は文字としてまとめて取り、iOS のふつうのテキスト画面で見せる
/// （`MTTmuxHistoryView`）。スクロール・選択・コピー・検索は iOS 標準の動きになる。
///
/// 接続は一覧・削除と同じ使い捨ての Citadel 接続（本接続の Mosh/SSH には触らない）。
enum MTTmuxHistory {
  /// 取ってくる行数の既定値
  static let defaultLines = 3000

  /// セッションが無い（または tmux が失敗した）ときにスクリプトが出す目印
  static let notFoundMarker = "__MT_NO_SESSION__"

  /// サーバーで実行するスクリプト。
  ///
  /// - `-u`：SSH の非対話実行はロケールが無く、付けないと日本語が `_` に化ける
  /// - `-J`：端末の幅で折り返された行を 1 行に戻す（コピーしたとき途中で切れない）
  /// - `-S -<行数>`：履歴をさかのぼる行数
  /// - `-t "=名前:"`：名前の完全一致。末尾の `:` があるので、`.` 入りの名前でも
  ///   「セッション a のペイン b」とは読まれない（tmux 3.7b で実測）。
  ///   そのセッションで表示中のウィンドウ・ペインが対象になる
  ///
  /// 失敗時は目印を出して終了コードを 0 に揃える（Citadel は非ゼロ終了で throw し、
  /// 理由が分からなくなる）。
  static func captureScript(sessionName: String, lines: Int = defaultLines) -> String {
    // シングルクォートで囲み、含まれ得る ' を '\'' でエスケープする
    let quoted = "'" + sessionName.replacingOccurrences(of: "'", with: "'\\''") + "'"
    return "n=\(quoted); "
      + "tmux -u capture-pane -p -J -S -\(max(1, lines)) -t \"=$n:\" 2>/dev/null "
      + "|| echo \(notFoundMarker)"
  }

  /// 取ってきた文字を表示用に整える：末尾の空行（画面の下の余白）を落とす。
  /// 途中の空行と行頭の空白はそのまま残す。
  static func tidy(_ raw: String) -> String {
    var lines = raw.replacingOccurrences(of: "\r\n", with: "\n")
      .split(separator: "\n", omittingEmptySubsequences: false)
    while let last = lines.last, last.allSatisfy({ $0 == " " || $0 == "\t" }) {
      lines.removeLast()
    }
    return lines.joined(separator: "\n")
  }

  /// スクリプトの出力を読む。目印だけならセッション無しとして throw する。
  static func parse(_ raw: String, sessionName: String) throws -> String {
    if raw.trimmingCharacters(in: .whitespacesAndNewlines) == notFoundMarker {
      throw MTTmuxHistoryError.sessionNotFound(sessionName)
    }
    return tidy(raw)
  }

  /// 履歴を取得する。接続・実行の失敗、時間切れ、セッション無しは throw する。
  static func fetch(alias: String, sessionName: String,
                    lines: Int = defaultLines,
                    timeout: Double = MTTmuxLister.defaultTimeout) async throws -> String {
    try await MTTmuxLister.withTimeout(timeout) {
      let client = try await MTTmuxLister.connectClient(alias: alias)
      defer { Task { try? await client.close() } }
      // 時間切れが接続中に起きていたら、張れてしまった接続を畳んで終わる
      try Task.checkCancellation()
      let buffer = try await client.executeCommand(
        captureScript(sessionName: sessionName, lines: lines))
      let raw = buffer.getString(at: buffer.readerIndex, length: buffer.readableBytes) ?? ""
      return try parse(raw, sessionName: sessionName)
    }
  }
}
