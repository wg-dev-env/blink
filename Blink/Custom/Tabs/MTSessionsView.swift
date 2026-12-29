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

import Combine
import SwiftUI

// MARK: - セッションの手動名の置き場（06 §5.1）

/// 手動で付けたセッション名の置き場。
///
/// 以前は「隠す」（非表示セッション＋Face ID での再表示）の置き場も兼ねていたが、
/// Face ID を通さずに入れる経路が繰り返し見つかったため、機能ごと取り下げた（2026-12-29）。
/// 隠していたセッションは通常のタブとして表示される。
final class MTSessionsStore: ObservableObject {
  static let shared = MTSessionsStore()

  private static let titlesKey = "MTSessionCustomTitles"

  /// 手動で付けたセッション名（シェルの自動タイトルより優先。06 §5.1）
  @Published private(set) var customTitles: [UUID: String]

  private init() {
    // 取り下げた「隠す」の保存値を残さない
    UserDefaults.standard.removeObject(forKey: "MTHiddenSessionKeys")
    let titles = UserDefaults.standard.dictionary(forKey: Self.titlesKey) as? [String: String] ?? [:]
    customTitles = Dictionary(uniqueKeysWithValues: titles.compactMap { key, value in
      UUID(uuidString: key).map { ($0, value) }
    })
  }

  func title(for key: UUID) -> String? {
    customTitles[key]
  }

  /// nil または空文字で手動名を解除する
  func setTitle(_ title: String?, for key: UUID) {
    let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines)
    if let trimmed, !trimmed.isEmpty {
      customTitles[key] = trimmed
    } else {
      customTitles.removeValue(forKey: key)
    }
    UserDefaults.standard.set(
      Dictionary(uniqueKeysWithValues: customTitles.map { ($0.key.uuidString, $0.value) }),
      forKey: Self.titlesKey)
  }
}

// MARK: - セッション一覧（06 §6.2）

struct MTSessionsView: View {
  let items: [MTTabItem]
  let currentKey: UUID?
  let onSelect: (UUID) -> Void
  let onNew: () -> Void
  /// サーバーの tmux セッションごと終了して閉じる（破壊的・元に戻せない）
  let onDelete: (UUID) -> Void

  @ObservedObject private var stateCenter = MTSessionStateCenter.shared
  @ObservedObject private var sessionsStore = MTSessionsStore.shared
  @ObservedObject private var themeStore = MTThemeStore.shared
  @Environment(\.dismiss) private var dismiss

  /// 削除確認アラートの対象（nil のときは非表示）
  @State private var pendingDelete: MTTabItem?

  private var theme: MTTheme { themeStore.currentTheme }

  var body: some View {
    NavigationView {
      List {
        // 集計 3 つ（接続中 / 再接続中 / 保持・切断）
        Section {
          statsRow
        }

        Section {
          ForEach(items) { item in
            row(for: item)
              // フルスワイプで破壊的削除が即発火しないよう無効化（必ずボタンをタップさせる）
              .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button(role: .destructive) {
                  pendingDelete = item
                } label: {
                  Label("削除", systemImage: "trash")
                }
              }
              // スワイプに気付きにくい端末向けに、長押しからも削除に入れる
              // （ホスト一覧・サイドバーと操作を揃える）
              .contextMenu {
                Button("削除（サーバーからも消す）", role: .destructive) {
                  pendingDelete = item
                }
              }
          }
        }
      }
      .navigationTitle("セッション")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .navigationBarLeading) {
          Button("閉じる") { dismiss() }
        }
        ToolbarItem(placement: .navigationBarTrailing) {
          Button {
            // 閉じるのは SpaceController 側（dismiss の completion で次を出す）。
            // ここで dismiss して固定秒数待つやり方だと、閉じ終わる前に次の提示が
            // 走って無音で捨てられることがある
            onNew()
          } label: {
            Label("新規", systemImage: "plus")
          }
        }
      }
    }
    .navigationViewStyle(.stack)
    .alert("セッションを削除", isPresented: Binding(
      get: { pendingDelete != nil },
      set: { if !$0 { pendingDelete = nil } }
    ), presenting: pendingDelete) { item in
      Button("削除", role: .destructive) {
        let key = item.key
        pendingDelete = nil
        onDelete(key)   // 閉じるのは SpaceController 側
      }
      Button("キャンセル", role: .cancel) { pendingDelete = nil }
    } message: { item in
      Text("「\(item.title)」をサーバーの tmux セッションごと終了します。元に戻せません。")
    }
  }

  // MARK: 集計

  private var statsRow: some View {
    let keys = items.map(\.key)
    let connected = keys.filter { [.connected, .restored].contains(stateCenter.state(for: $0)) }.count
    let reconnecting = keys.filter { stateCenter.state(for: $0) == .reconnecting }.count
    let held = keys.filter { stateCenter.state(for: $0) == .held }.count

    return HStack(spacing: 0) {
      stat(label: "接続中", count: connected, color: theme.ok.color)
      stat(label: "再接続中", count: reconnecting, color: theme.warn.color)
      stat(label: "保持・切断", count: held, color: theme.bad.color)
    }
    .padding(.vertical, 4)
  }

  private func stat(label: String, count: Int, color: Color) -> some View {
    VStack(spacing: 2) {
      Text("\(count)")
        .font(MTFont.mono(20, .medium))
        .foregroundColor(color)
      Text(label)
        .font(MTFont.ui(11))
        .foregroundColor(.secondary)
    }
    .frame(maxWidth: .infinity)
  }

  // MARK: 行

  @ViewBuilder
  private func row(for item: MTTabItem) -> some View {
    let state = stateCenter.state(for: item.key)
    let timeline = stateCenter.timeline(for: item.key)

    // List 内の Button はタップに反応しないことがあるため onTapGesture を使う
    HStack(spacing: 10) {
      MTStateBadge(state: state, theme: theme)
      Text("\(item.index)")
        .font(MTFont.mono(12, .medium))
        .foregroundColor(theme.muted.color)
        .frame(minWidth: 14)
      VStack(alignment: .leading, spacing: 2) {
        Text(item.title)
          .font(MTFont.ui(15, item.key == currentKey ? .medium : .regular))
          .foregroundColor(.primary)
          .lineLimit(1)
        Text("開始から \(MTLifelineView.duration(Date().timeIntervalSince(timeline.start))) · 回線切替 \(timeline.switchCount)")
          .font(MTFont.ui(12))
          .foregroundColor(.secondary)
      }
      Spacer()
      Text(state.label)
        .font(MTFont.ui(11, .medium))
        .foregroundColor(pillColor(state))
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().stroke(pillColor(state), lineWidth: 1))
    }
    .padding(.vertical, 6)
    .contentShape(Rectangle())
    .onTapGesture {
      onSelect(item.key)   // 閉じるのは SpaceController 側
    }
    .accessibilityElement(children: .ignore)
    .accessibilityAddTraits(.isButton)
    .accessibilityLabel(Text("\(item.title)。\(state.label)"))
  }

  private func pillColor(_ state: MTSessionState) -> Color {
    switch state {
    case .connected: return theme.ok.color
    case .reconnecting: return theme.warn.color
    case .held: return theme.bad.color
    case .restored: return theme.restore.color
    }
  }
}
