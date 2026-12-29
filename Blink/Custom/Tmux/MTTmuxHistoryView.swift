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

import SwiftUI
import UIKit

/// 画面の履歴（スクロール・コピー）。tmux の履歴を文字で取ってきて、iOS のふつうの
/// テキスト画面で見せる。スクロール・範囲選択・コピー・検索は iOS 標準の動き。
/// 取得は `MTTmuxHistory`。色（ANSI）は付けない（v1）。
struct MTTmuxHistoryView: View {
  let alias: String
  let sessionName: String

  @Environment(\.dismiss) private var dismiss
  @ObservedObject private var themeStore = MTThemeStore.shared

  private enum Phase: Equatable {
    case loading
    case loaded(String)
    case failed(String)
  }

  @State private var phase: Phase = .loading
  /// 取り直すたびに増やす。テキスト画面はこれが変わったときだけ末尾へ送る
  @State private var generation = 0
  @State private var copied = false
  /// 検索バーを出すために、中の UITextView を掴んでおく
  @StateObject private var textBox = MTHistoryTextBox()

  private var theme: MTTheme { themeStore.currentTheme }

  private var loadedText: String? {
    if case .loaded(let text) = phase { return text }
    return nil
  }

  var body: some View {
    NavigationView {
      content
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.bg.color.ignoresSafeArea())
        .navigationTitle("履歴 · \(sessionName)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("閉じる") { dismiss() }
          }
          ToolbarItemGroup(placement: .primaryAction) {
            Button { textBox.showFind() } label: {
              Label("検索", systemImage: "magnifyingglass")
            }
            .disabled(loadedText?.isEmpty ?? true)
            Button { Task { await load() } } label: {
              Label("更新", systemImage: "arrow.clockwise")
            }
            .disabled(phase == .loading)
          }
          ToolbarItem(placement: .bottomBar) {
            Button {
              guard let text = loadedText else { return }
              UIPasteboard.general.string = text
              copied = true
              Task {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                copied = false
              }
            } label: {
              // 下のバーは Label だとアイコンだけになり、何のボタンか分からないので文字で出す
              Text(copied ? "コピーしました" : "すべてコピー")
            }
            .disabled(loadedText?.isEmpty ?? true)
          }
        }
    }
    .navigationViewStyle(.stack)
    .task { await load() }
  }

  @ViewBuilder
  private var content: some View {
    switch phase {
    case .loading:
      VStack(spacing: 12) {
        ProgressView()
        Text("履歴を取得しています…")
          .font(MTFont.ui(14))
          .foregroundColor(theme.sub.color)
      }
    case .failed(let reason):
      VStack(spacing: 16) {
        Text("履歴を取得できませんでした")
          .font(MTFont.ui(16, .medium))
          .foregroundColor(theme.text.color)
        Text(reason)
          .font(MTFont.ui(14))
          .foregroundColor(theme.sub.color)
          .multilineTextAlignment(.center)
        Button("もう一度") { Task { await load() } }
          .buttonStyle(.borderedProminent)
      }
      .padding(24)
    case .loaded(let text):
      if text.isEmpty {
        Text("履歴はまだありません")
          .font(MTFont.ui(14))
          .foregroundColor(theme.sub.color)
      } else {
        MTHistoryTextView(text: text, generation: generation, theme: theme, box: textBox)
          .ignoresSafeArea(.container, edges: .bottom)
      }
    }
  }

  private func load() async {
    phase = .loading
    do {
      let text = try await MTTmuxHistory.fetch(alias: alias, sessionName: sessionName)
      generation += 1
      phase = .loaded(text)
    } catch {
      phase = .failed(error.localizedDescription)
    }
  }
}

/// 中の UITextView への参照（検索バーを出すため）
final class MTHistoryTextBox: ObservableObject {
  weak var textView: UITextView?

  func showFind() {
    textView?.findInteraction?.presentFindNavigator(showingReplace: false)
  }
}

/// 読み取り専用・選択できる等幅のテキスト画面。開いたとき（と取り直したとき）は
/// 末尾＝いまの画面を表示する。
private struct MTHistoryTextView: UIViewRepresentable {
  let text: String
  let generation: Int
  let theme: MTTheme
  let box: MTHistoryTextBox

  final class Coordinator {
    var shownGeneration = -1
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeUIView(context: Context) -> UITextView {
    let view = UITextView()
    view.isEditable = false
    view.isSelectable = true
    view.isFindInteractionEnabled = true
    view.alwaysBounceVertical = true
    view.textContainerInset = UIEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
    view.adjustsFontForContentSizeCategory = true
    view.font = UIFontMetrics(forTextStyle: .body)
      .scaledFont(for: MTFont.monoFont(size: 12))
    box.textView = view
    return view
  }

  func updateUIView(_ view: UITextView, context: Context) {
    view.backgroundColor = theme.bg.uiColor
    view.textColor = theme.term.uiColor
    view.tintColor = theme.accent.uiColor
    guard context.coordinator.shownGeneration != generation else { return }
    context.coordinator.shownGeneration = generation
    view.text = text
    // レイアウトが済んでから末尾へ送る（直後だと contentSize がまだ古い）
    DispatchQueue.main.async {
      view.layoutIfNeeded()
      let bottom = view.contentSize.height - view.bounds.height + view.adjustedContentInset.bottom
      view.setContentOffset(CGPoint(x: 0, y: max(-view.adjustedContentInset.top, bottom)),
                            animated: false)
    }
  }
}
