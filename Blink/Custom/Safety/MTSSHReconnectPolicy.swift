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


import Foundation

/// SSH の自動再接続（アプリが kill されたあとに `ssh` の行をもう一度実行する）の対象を決める。
/// レビュー M9（2026-12-29）：手で打ったリモートコマンド付きの行（`ssh host 'rm …'` など）を
/// 確認なしで再実行しないよう、再実行してよいのは次の 2 つの形だけにする。
/// - `ssh 接続先`（オプションは可）… ログインシェルに入るだけ
/// - `ssh 接続先 -- tmux new -A -s 名前` … 何度実行しても同じ tmux へ戻るだけ
/// 解釈できない行（引用符を含む・パースに失敗する）は再実行しない側に倒す。
@objc final class MTSSHReconnectPolicy: NSObject {
  @objc static func allowsResume(commandLine: String) -> Bool {
    let words = commandLine.components(separatedBy: " ").filter { !$0.isEmpty }
    guard words.first == "ssh", words.count >= 2 else { return false }
    guard let parsed = try? SSHCommand.parse(Array(words.dropFirst())) else { return false }
    let remote = parsed.command
    if remote.isEmpty { return true }
    return remote.count == 5
      && Array(remote.prefix(4)) == ["tmux", "new", "-A", "-s"]
      && !remote[4].contains("'") && !remote[4].contains("\"")
  }
}
