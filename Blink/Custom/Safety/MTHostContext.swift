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

import BlinkConfig
import Combine
import Foundation

/// 「このセッションはどのホストに繋がっているか」の対応表。
/// Blink 本体はこれを持たない（MCPParams.initialCommand は永続化されない）ため、
/// 接続コマンドから alias を取り出して自前で保持する。額縁・危険コマンド・
/// 圏外ドラフトの 3 機能が参照する（07 #02/#03/#04）。
final class MTHostContext: ObservableObject {
  static let shared = MTHostContext()

  private static let storeKey = "MTSessionHostAliases"
  private static let commandsKey = "MTSessionConnectCommands"

  /// セッションキー → ホストの alias
  @Published private(set) var aliases: [UUID: String]

  /// セッションキー → 接続コマンド（`mosh host -- tmux new -A -s main-3` など）。
  ///
  /// 復元の最後の頼み。Blink は接続コマンド（MCPParams.initialCommand）を保存しないため、
  /// アプリが落ちた・iOS に終了させられたあとは「Mosh の状態」か「SSH の再接続コマンド」が
  /// 残っているタブしか元の接続に戻れない。どちらも無いタブ（一度も表示していないタブ、
  /// Mosh の状態を保存する前に落ちたタブ、状態ファイルごと無いタブ）は、タブ名がホスト名の
  /// ままローカルのシェルになっていた。接続した時点でここへ書いておき、復元時に何も
  /// 残っていなければこのコマンドでつなぎ直す（tmux 名が入っているので同じ tmux へ戻る）。
  /// リモートを exit した・タブを閉じたときは `clear(for:)` で alias と一緒に消える。
  private var commands: [UUID: String]

  private init() {
    let stored = UserDefaults.standard.dictionary(forKey: Self.storeKey) as? [String: String] ?? [:]
    aliases = Dictionary(uniqueKeysWithValues: stored.compactMap { key, value in
      UUID(uuidString: key).map { ($0, value) }
    })
    let storedCommands = UserDefaults.standard.dictionary(forKey: Self.commandsKey) as? [String: String] ?? [:]
    commands = Dictionary(uniqueKeysWithValues: storedCommands.compactMap { key, value in
      UUID(uuidString: key).map { ($0, value) }
    })
  }

  /// 復元時につなぎ直すための接続コマンド。無ければ nil（ローカルのシェルのタブ）
  func connectCommand(for key: UUID?) -> String? {
    guard let key else { return nil }
    return commands[key]
  }

  func bind(connectCommand: String, to key: UUID) {
    guard !connectCommand.isEmpty, commands[key] != connectCommand else { return }
    commands[key] = connectCommand
    persistCommands()
  }

  private func persistCommands() {
    UserDefaults.standard.set(
      Dictionary(uniqueKeysWithValues: commands.map { ($0.key.uuidString, $0.value) }),
      forKey: Self.commandsKey)
  }

  func alias(for key: UUID?) -> String? {
    guard let key else { return nil }
    return aliases[key]
  }

  func bind(alias: String, to key: UUID) {
    guard !alias.isEmpty, aliases[key] != alias else { return }
    aliases[key] = alias
    persist()
  }

  func clear(for key: UUID) {
    if commands.removeValue(forKey: key) != nil { persistCommands() }
    guard aliases[key] != nil else { return }
    aliases.removeValue(forKey: key)
    persist()
  }

  private func persist() {
    UserDefaults.standard.set(
      Dictionary(uniqueKeysWithValues: aliases.map { ($0.key.uuidString, $0.value) }),
      forKey: Self.storeKey)
  }

  // MARK: - 便利アクセサ

  func environment(for key: UUID?) -> MTEnvironment {
    MTSafety.environment(forAlias: alias(for: key))
  }

  /// 値を取るオプション。この次の 1 語はホスト名ではない。
  /// 取りこぼすと `ssh -p 2222 prod` の "2222" をホスト名と誤認し、
  /// BKHosts が引けずに本番ガード（額縁・長押し確認・覗き見防止・tmux 追跡）が
  /// 無言で全部外れる
  private static let optionsTakingValue: Set<String> = [
    "-b", "-c", "-D", "-E", "-e", "-F", "-I", "-i", "-J", "-L", "-l", "-m",
    "-O", "-o", "-p", "-Q", "-R", "-S", "-W", "-w",
    "--ssh", "--server", "--port", "--predict", "--bind-server", "--local", "--remote",
  ]

  /// 接続コマンド（"mosh macmini" / "ssh macmini -p 22" 等）から alias を取り出す
  static func parseAlias(fromCommand command: String) -> String? {
    let words = command.split(separator: " ").map(String.init)
    guard words.count >= 2, ["mosh", "ssh", "ssh2", "mosh1"].contains(words[0]) else { return nil }
    // オプションを読み飛ばして最初の非オプション語を alias とみなす
    var skipNext = false
    for word in words.dropFirst() {
      if skipNext {
        skipNext = false
        continue
      }
      guard word.hasPrefix("-") else { return word }
      // `--opt=value` と `-p2222` は 1 語で完結するので、次の語は読み飛ばさない
      guard !word.contains("=") else { continue }
      if optionsTakingValue.contains(word) { skipNext = true }
    }
    return nil
  }
}
