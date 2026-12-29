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
import SwiftUI
import UIKit

/// 入力欄で書いて送る（コンポーザ）。
///
/// 端末は打った文字を 1 つずつ接続先へ送るので、かな変換の未確定文字・カーソル移動・
/// 書き直しが iOS のふつうの入力欄のようには動かない。そこで文章は iOS 標準の
/// テキスト欄で書き上げ、まとめて入力行へ入れる。かな変換・予測変換・音声入力は
/// iOS 標準のものがそのまま使える（アプリ内かな変換とキー列は通らない）。
enum MTComposer {
  /// 押したボタン
  enum Action {
    /// 入力行へ入れて Enter も送る
    case send
    /// 入力行へ入れるだけ
    case insert
  }

  /// 何をするか（判断だけ。実際に書き込むのは SpaceController）
  enum Plan: Equatable {
    /// 何もしない（空）
    case nothing
    /// 端末へ貼り付ける。`pressEnter` なら続けて Enter を送る。
    /// `heldBack` は「送信」を押したが、危険コマンドを含むので Enter を控えたとき
    case paste(String, pressEnter: Bool, heldBack: Bool)
    /// 圏外なので、行ごとに圏外ドラフトへ積む
    case draft([String])
  }

  /// 貼り付けてから Enter を送るまでの間（秒）。
  /// 貼り付けは端末（WKWebView）を経由して非同期に届くので、Enter が追い越さないよう空ける
  static let enterDelay: Double = 0.15

  /// 送る形に整える：改行を `\n` に揃え、前後の空行と末尾の空白を落とす。
  /// 中の改行と行頭の空白（字下げ）はそのまま残す
  static func normalize(_ text: String) -> String {
    var lines = text.replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
      .split(separator: "\n", omittingEmptySubsequences: false)
      .map(String.init)
    let isBlank: (String) -> Bool = { $0.allSatisfy { $0 == " " || $0 == "\t" || $0 == "\u{3000}" } }
    while let first = lines.first, isBlank(first) { lines.removeFirst() }
    while let last = lines.last, isBlank(last) { lines.removeLast() }
    guard var last = lines.popLast() else { return "" }
    while let c = last.last, c == " " || c == "\t" || c == "\u{3000}" { last.removeLast() }
    lines.append(last)
    return lines.joined(separator: "\n")
  }

  /// 圏外ドラフトへ積む行（空行は除く。ドラフトは 1 行ずつ Enter 付きで送られる）
  static func draftLines(_ normalized: String) -> [String] {
    normalized.split(separator: "\n")
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
  }

  /// - Parameters:
  ///   - isHeld: 圏外（保持中）のリモート接続か
  ///   - guardActive: 危険コマンドの長押し確認の対象か
  ///   - isDangerous: 1 行が危険判定に当たるか（テストで差し替えられるよう引数にする）
  static func plan(text: String, action: Action, isHeld: Bool, guardActive: Bool,
                   isDangerous: (String) -> Bool = { MTDangerPatterns.isDangerous($0) }) -> Plan {
    let body = normalize(text)
    guard !body.isEmpty else { return .nothing }
    switch action {
    case .insert:
      return .paste(body, pressEnter: false, heldBack: false)
    case .send:
      if isHeld { return .draft(draftLines(body)) }
      // 打鍵の経路では Return の直前に長押し確認が入るが、貼り付けはそこを通らない。
      // 確認なしで実行されないよう、危険な行があれば Enter は利用者に押してもらう
      if guardActive, body.split(separator: "\n").contains(where: { isDangerous(String($0)) }) {
        return .paste(body, pressEnter: false, heldBack: true)
      }
      return .paste(body, pressEnter: true, heldBack: false)
    }
  }
}

/// 書きかけの文（タブごと。アプリを終了すると消える）
final class MTComposerStore {
  static let shared = MTComposerStore()
  private var texts: [UUID: String] = [:]
  private init() {}

  func text(for key: UUID) -> String { texts[key] ?? "" }

  func set(_ text: String, for key: UUID) {
    if text.isEmpty { texts.removeValue(forKey: key) } else { texts[key] = text }
  }

  func clear(for key: UUID) { texts.removeValue(forKey: key) }
}

// MARK: - 画面

struct MTComposerView: View {
  let sessionKey: UUID
  /// 圏外（保持中）のタブか。「入力行へ」は押せなくし、「送信」は圏外ドラフトへ積む
  let isHeld: Bool
  /// 押されたボタンと本文を渡す。閉じるのはこの画面が行う
  let onSubmit: (String, MTComposer.Action) -> Void

  @Environment(\.dismiss) private var dismiss
  @ObservedObject private var themeStore = MTThemeStore.shared
  @State private var text: String
  @FocusState private var focused: Bool

  init(sessionKey: UUID, isHeld: Bool, onSubmit: @escaping (String, MTComposer.Action) -> Void) {
    self.sessionKey = sessionKey
    self.isHeld = isHeld
    self.onSubmit = onSubmit
    _text = State(initialValue: MTComposerStore.shared.text(for: sessionKey))
  }

  private var theme: MTTheme { themeStore.currentTheme }
  private var isEmpty: Bool { MTComposer.normalize(text).isEmpty }

  var body: some View {
    NavigationView {
      VStack(spacing: 0) {
        ZStack(alignment: .topLeading) {
          TextEditor(text: $text)
            .focused($focused)
            .font(MTFont.mono(16))
            .foregroundColor(theme.text.color)
            .scrollContentBackground(.hidden)
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .accessibilityLabel(Text("送る文"))
          if text.isEmpty {
            Text(isHeld ? "圏外です。書いた文は送信待ちに入ります" : "ここに書いて、送信で端末へ送ります")
              .font(MTFont.ui(15))
              .foregroundColor(theme.sub.color)
              .padding(.horizontal, 17)
              .padding(.top, 16)
              .allowsHitTesting(false)
          }
        }
        Divider()
        HStack(spacing: 12) {
          Button("入力行へ") { submit(.insert) }
            .buttonStyle(.bordered)
            .disabled(isEmpty || isHeld)
          Spacer()
          Button { submit(.send) } label: {
            Label(isHeld ? "送信待ちへ" : "送信", systemImage: "arrow.up.circle.fill")
          }
          .buttonStyle(.borderedProminent)
          .disabled(isEmpty)
          .keyboardShortcut(.return, modifiers: .command)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
      }
      .background(theme.bg.color.ignoresSafeArea())
      .navigationTitle("入力欄")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("閉じる") { dismiss() }
        }
        ToolbarItem(placement: .primaryAction) {
          Button("消去") { text = "" }
            .disabled(text.isEmpty)
        }
      }
    }
    .navigationViewStyle(.stack)
    .onAppear { focused = true }
    // 閉じ方（ボタン・下へ引く）によらず、書きかけを残す。送ったときは submit が先に空にしている
    .onChange(of: text) { _, new in MTComposerStore.shared.set(new, for: sessionKey) }
  }

  private func submit(_ action: MTComposer.Action) {
    let body = text
    text = ""
    MTComposerStore.shared.clear(for: sessionKey)
    onSubmit(body, action)
    dismiss()
  }
}
