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

/// セッションごとの tmux セッション名の対応表と、ホストごとの「最後に使ったセッション名」。
///
/// - タブ → tmux 名（`names`）：どのタブがどの tmux セッションにつないでいるか。開いている
///   セッションを選んだときにそのタブへ切り替える・タブ名に出す・削除でサーバー側を終了する、
///   に使う。
/// - ホスト → 最後に使った tmux 名（`lastNames`）：ホストをタップしたときの行き先。
///   「さっきの続きに戻る」をワンタップにするために覚える。
///
/// 以前は新しい接続のたびに `main-1` `main-2` … と使い回さない連番を振っていた（同じホストへ
/// 複数つないだときの鏡写しを避けるため）。しかしタブを閉じてもサーバーの tmux は残すので
/// 使うほど溜まり、連番では戻る先も分からなかった。今は固定の名前へ `tmux new -A -s` で
/// 戻り、鏡写しは「開いていればそのタブへ切り替える」（SpaceController）で防ぐ。
final class MTTmuxSession: ObservableObject {
  static let shared = MTTmuxSession()

  private static let storeKey = "MTSessionTmuxNames"

  /// セッションキー → そのセッションが使っている tmux セッション名
  @Published private(set) var names: [UUID: String]

  private init() {
    let stored = UserDefaults.standard.dictionary(forKey: Self.storeKey) as? [String: String] ?? [:]
    names = Dictionary(uniqueKeysWithValues: stored.compactMap { key, value in
      UUID(uuidString: key).map { ($0, value) }
    })
  }

  func name(for key: UUID?) -> String? {
    guard let key else { return nil }
    return names[key]
  }

  func store(_ name: String, for key: UUID) {
    guard names[key] != name else { return }
    names[key] = name
    persist()
  }

  func clear(for key: UUID) {
    guard names[key] != nil else { return }
    names.removeValue(forKey: key)
    persist()
  }

  private func persist() {
    UserDefaults.standard.set(
      Dictionary(uniqueKeysWithValues: names.map { ($0.key.uuidString, $0.value) }),
      forKey: Self.storeKey)
  }

  // MARK: - ホストごとの「最後に使ったセッション」

  private static let lastNamesKey = "MTLastTmuxNames"

  /// このホストで最後に使った tmux セッション名。無ければ nil
  func lastName(forAlias alias: String) -> String? {
    let stored = UserDefaults.standard.dictionary(forKey: Self.lastNamesKey) as? [String: String]
    return stored?[alias]
  }

  func noteLastName(_ name: String, forAlias alias: String) {
    var stored = UserDefaults.standard.dictionary(forKey: Self.lastNamesKey) as? [String: String] ?? [:]
    guard stored[alias] != name else { return }
    stored[alias] = name
    UserDefaults.standard.set(stored, forKey: Self.lastNamesKey)
  }

  /// サーバーから消したセッションを、行き先として覚えたままにしない。
  /// 覚えている名前が `name` のときだけ消す（別のセッションを覚えていれば残す）
  func forgetLastName(_ name: String, forAlias alias: String) {
    var stored = UserDefaults.standard.dictionary(forKey: Self.lastNamesKey) as? [String: String] ?? [:]
    guard stored[alias] == name else { return }
    stored.removeValue(forKey: alias)
    UserDefaults.standard.set(stored, forKey: Self.lastNamesKey)
  }

  /// 接続先そのものを消したとき。同じ別名で登録し直したあと、昔のセッション名へ行かない
  func forgetLastName(forAlias alias: String) {
    var stored = UserDefaults.standard.dictionary(forKey: Self.lastNamesKey) as? [String: String] ?? [:]
    guard stored.removeValue(forKey: alias) != nil else { return }
    UserDefaults.standard.set(stored, forKey: Self.lastNamesKey)
  }

  /// ホストをタップしたときの行き先。最後に使った名前、無ければホスト設定の名前（`base`）。
  /// 覚えている名前が接続コマンドに埋め込めない形なら `base` に戻す
  func nameToReturn(forAlias alias: String, base: String) -> String {
    if let last = lastName(forAlias: alias), TmuxAutoAttach.isSafeSessionName(last) {
      return last
    }
    return base
  }

  /// ホストをタップしたときに開く tmux セッションの名前（06 §5.1）。
  /// このウィンドウにそのホストのタブが無ければ `last`（最後に使った名前）へ戻る。
  /// すでに開いていれば、開いていない最小の名前（`base` → `base-2` …）で別に開く
  static func nameForHostTap(base: String, last: String, open: Set<String>) -> String {
    open.isEmpty ? last : suggestNewName(base: base, existing: open)
  }

  /// 新しく作るセッションの名前の候補。`existing`（サーバーにある名前）と重ならない最小のもの
  /// （`base` → `base-2` → `base-3` …）
  static func suggestNewName(base: String, existing: Set<String>) -> String {
    guard existing.contains(base) else { return base }
    var n = 2
    while existing.contains("\(base)-\(n)") { n += 1 }
    return "\(base)-\(n)"
  }
}
