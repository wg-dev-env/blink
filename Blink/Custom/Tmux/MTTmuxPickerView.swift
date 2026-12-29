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

/// 接続時の tmux セッションピッカー（S17）。お手本 MT に準拠。
/// 既存セッションを選んでアタッチ／新規作成／すべて開く／複数選択。Esc（閉じる）で接続中止。
///
/// `@MainActor` は必須。`killSessions` / `load` は `await` を含む async で、isolation が
/// 無いと最初の `await` でメインスレッドを離れる（SE-0338）。離れたまま `@State` を書き、
/// さらに `onWillKill` / `onKilled` 経由で SpaceController の `_mtCloseSession` →
/// `UIPageViewController.setViewControllers` までバックグラウンドで呼んでしまうため、
/// SwiftUI の AttributeGraph と UIKit の両方が壊れる。同じ並行処理を持つ
/// `MTSFTPModel`（MTSFTPBrowserView.swift）や `SpaceController._mtDeleteSession` は
/// 既にメイン固定になっているので、それに揃える。
@MainActor
struct MTTmuxPickerView: View {
  let alias: String
  /// ホスト設定の tmux セッション名（既定 main）。新しく作る名前の候補の元
  let baseName: String
  /// このウィンドウのタブで開いている tmux セッション名（選ぶとそのタブへ切り替わる）
  var openNames: Set<String> = []
  /// 既存セッションへアタッチ（複数可）
  let onAttach: ([String]) -> Void
  /// 新規セッションを、この名前で作成（同じ名前があればそこへつなぐ）
  let onNew: (String) -> Void
  /// サーバーの tmux セッションを kill する**直前**に、その名前を通知する。
  /// 呼び出し側は、同名を焼き込んだ開きっぱなしのローカルタブ（Mosh/SSH）を先に
  /// 終了させ、`tmux new -A -s` による再接続・作り直しの主体を消しておく。
  ///
  /// ゾンビ復活の本命対策：アタッチ中の Mosh タブが生きたままサーバー側のセッションを
  /// kill すると、セッション消滅を「回線断」と誤認した Mosh が自動再接続し、初期コマンド
  /// `-- tmux new -A -s <name>` を再実行して削除直後の同名を作り直してしまう。kill の
  /// 前にローカルを畳んでおけば、作り直す主体がいなくなる（SpaceController 側で処理）。
  var onWillKill: (String) -> Void = { _ in }
  /// サーバーの tmux セッションを削除（kill）できたあとにも、その名前を通知する。
  /// onWillKill の取りこぼし（名前不一致で畳めなかったタブ等）への二重の掃除。
  var onKilled: (String) -> Void = { _ in }

  @Environment(\.dismiss) private var dismiss
  @ObservedObject private var themeStore = MTThemeStore.shared

  @State private var sessions: [MTTmuxSessionInfo] = []
  @State private var loading = true
  @State private var selecting = false
  @State private var selected: Set<String> = []
  /// 削除確認の対象セッション名（nil のときは非表示）。単体スワイプは1件、一括は複数。
  @State private var pendingKill: [String]? = nil
  /// 削除中のセッション名（二重実行・連打防止）
  @State private var killing: Set<String> = []
  /// 削除失敗の通知文（nil のときは非表示）
  @State private var killError: String? = nil
  /// 一覧が取得できなかった理由（nil のときは取得成功）。
  /// 「本当にセッションが無い」と「取れなかった」を取り違えないために持つ。
  @State private var loadError: String? = nil
  /// 取得失敗がホスト鍵の不一致によるものだったか（「鍵を忘れて再試行」導線の表示判定）
  @State private var hostKeyMismatch = false
  /// 新しいセッションの名前を聞いているか
  @State private var namingNew = false
  @State private var newName = ""
  @State private var nameError = false

  private var theme: MTTheme { themeStore.currentTheme }

  var body: some View {
    NavigationView {
      List {
        Section {
          Button {
            // 名前を付けて作る。候補はサーバーにも、開いているタブにも無い最小の名前
            // （main → main-2 …）。一覧を取得できなかったときは `sessions` が空なので、
            // サーバーの名前だけを見ると候補が開いているタブの名前（main）になり、
            // 「作成」を押しても新しく作られず、そのタブへ戻るだけになっていた
            newName = MTTmuxSession.suggestNewName(
              base: baseName, existing: Set(sessions.map(\.name)).union(openNames))
            namingNew = true
          } label: {
            Label("新しいセッションを作成", systemImage: "plus.circle")
          }
          // 取得が終わるまでは押せない。待ちきれずに押すと、既存のセッションが
          // あるのに新しく作ってしまう（取得は最長 8 秒で、失敗しても押せるようになる）
          .disabled(loading)
          if !sessions.isEmpty {
            Button {
              onAttach(openable.map(\.name))   // 閉じるのは SpaceController 側
            } label: {
              Label("すべて開く（\(openable.count)）", systemImage: "square.on.square")
            }
            .disabled(openable.isEmpty)
          }
        } footer: {
          if loading {
            Text("サーバーの tmux セッションを取得中…")
          } else if let loadError {
            // 取得できなかったときに「ありません」と出すと、サーバーに既存セッションが
            // あるのに新規作成へ誘導してしまう。必ず区別して伝える。
            Text("一覧を取得できませんでした（\(loadError)）。既存のセッションがあっても表示されていません。")
          } else if sessions.isEmpty {
            Text("既存の tmux セッションはありません。新規作成で接続します。")
          } else {
            Text("セッションを選んでアタッチします。「選択」で複数まとめて開けます。")
          }
        }

        if !loading, loadError != nil {
          Section {
            Button {
              Task { await load() }
            } label: {
              Label("もう一度取得する", systemImage: "arrow.clockwise")
            }
            if hostKeyMismatch {
              // 正当な鍵変更（サーバー再構築など）からの復旧導線。
              // 心当たりがない場合に押してはいけないことを文言で伝える
              Button(role: .destructive) {
                MTTofuHostKeyValidator.reset(hostID: alias)
                Task { await load() }
              } label: {
                Label("サーバーを作り直した場合：以前の鍵を忘れて再試行",
                      systemImage: "key.slash")
              }
            }
          }
        }

        if !sessions.isEmpty {
          Section("既存のセッション") {
            ForEach(Array(sessions.enumerated()), id: \.element.id) { index, s in
              row(index: index, session: s)
                // フルスワイプで誤って kill しないよう無効化（必ずボタン＋確認を踏ませる）
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                  Button(role: .destructive) {
                    pendingKill = [s.name]
                  } label: {
                    Label("削除", systemImage: "trash")
                  }
                  .disabled(killing.contains(s.name))
                }
            }
          }
        }
      }
      .overlay { if loading { ProgressView() } }
      .navigationTitle("tmux セッション")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("接続を中止") { dismiss() }
        }
        ToolbarItem(placement: .primaryAction) {
          if !sessions.isEmpty {
            if selecting {
              // 選択モードでは、選んだセッションを「削除（サーバーごと終了）」か「開く（アタッチ）」。
              // 溜まった tmux セッションの掃除は、ここか各行の左スワイプ削除で行う。
              HStack(spacing: 16) {
                Button(role: .destructive) {
                  pendingKill = sessions.map(\.name).filter { selected.contains($0) }
                } label: {
                  Label("削除（\(selected.count)）", systemImage: "trash")
                }
                .disabled(selected.isEmpty)
                Button("開く（\(selected.count)）") {
                  let names = openable.map(\.name).filter { selected.contains($0) }
                  guard !names.isEmpty else { selecting = false; return }
                  onAttach(names)   // 閉じるのは SpaceController 側
                }
                .disabled(selected.isEmpty)
              }
            } else {
              Button("選択") { selecting = true }
            }
          }
        }
      }
    }
    // iPad（regular 幅）で NavigationView が split 表示になり、一覧が左カラムに寄って
    // 右半分が空白になるのを防ぐ。他の MT シート（MTSessionsView 等）と揃える。
    .navigationViewStyle(.stack)
    .task { await load() }
    .alert("tmux セッションを削除", isPresented: Binding(
      get: { pendingKill != nil },
      set: { if !$0 { pendingKill = nil } }
    ), presenting: pendingKill) { names in
      Button("削除", role: .destructive) {
        pendingKill = nil
        Task { await killSessions(names) }
      }
      Button("キャンセル", role: .cancel) { pendingKill = nil }
    } message: { names in
      if names.count == 1 {
        Text("「\(names[0])」をサーバーの tmux セッションごと終了します。元に戻せません。")
      } else {
        Text("選択した \(names.count) 件をサーバーの tmux セッションごと終了します。元に戻せません。")
      }
    }
    .alert("新しいセッション", isPresented: $namingNew) {
      TextField("名前", text: $newName)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled(true)
      Button("作成") {
        let name = newName.trimmingCharacters(in: .whitespaces)
        // 接続コマンドに埋め込めない名前は作らない（別の名前へ置き換えない）
        guard TmuxAutoAttach.isSafeSessionName(name) else {
          nameError = true
          return
        }
        onNew(name)   // 閉じるのは SpaceController 側
      }
      Button("キャンセル", role: .cancel) {}
    } message: {
      Text("名前は英数字と _ - が使えます。同じ名前のセッションがあれば、そこへつなぎます。")
    }
    .alert("この名前は使えません", isPresented: $nameError) {
      Button("OK", role: .cancel) { namingNew = true }
    } message: {
      Text("英数字と _ - だけで付けてください。")
    }
    .alert("削除に失敗", isPresented: Binding(
      get: { killError != nil },
      set: { if !$0 { killError = nil } }
    )) {
      Button("OK", role: .cancel) { killError = nil }
    } message: {
      Text(killError ?? "")
    }
  }

  /// 指定したセッションをサーバーの tmux ごと終了する（破壊的）。
  /// 既存のタブ削除と同じ `MTTmuxKiller.kill` を使う。成功したものは一覧から外す。
  private func killSessions(_ names: [String]) async {
    var failed: [String] = []
    for name in names {
      killing.insert(name)
      defer { killing.remove(name) }
      // kill の前に、この名前を焼き込んだローカルタブ（アタッチ中の Mosh/SSH）を先に畳む。
      // 畳まずにサーバーを kill すると、Mosh が消滅を回線断と誤認して自動再接続し、
      // 初期コマンドの `tmux new -A -s <name>` を再実行して削除直後の同名を作り直す
      // （＝ゾンビ復活）。先にローカルを落とし、再接続の猶予（0.4 秒）を置いてから kill する。
      onWillKill(name)
      try? await Task.sleep(nanoseconds: 400_000_000)
      do {
        let gone = try await MTTmuxKiller.kill(alias: alias, sessionName: name)
        if gone {
          sessions.removeAll { $0.name == name }
          selected.remove(name)
          // 同名を焼き込んだ開きっぱなしのタブを閉じて、再接続・復元での再生成を防ぐ
          onKilled(name)
        } else {
          failed.append(name)
        }
      } catch {
        failed.append(name)
      }
    }
    if !failed.isEmpty {
      killError = "終了できませんでした（サーバーに残っています）：\(failed.joined(separator: ", "))"
    }
    if sessions.isEmpty { selecting = false }
  }

  /// 開けるセッション。名前に英数と _ - 以外を含むものは、接続コマンドに埋め込めない
  /// ので開けない（削除はできる）
  private var openable: [MTTmuxSessionInfo] {
    sessions.filter { TmuxAutoAttach.isSafeSessionName($0.name) }
  }

  @ViewBuilder
  private func row(index: Int, session: MTTmuxSessionInfo) -> some View {
    let isChecked = selected.contains(session.name)
    let canOpen = TmuxAutoAttach.isSafeSessionName(session.name)
    HStack(spacing: 12) {
      Text("\(index + 1)")
        .font(MTFont.mono(13))
        .foregroundColor(theme.accent.color)
        .frame(width: 20, alignment: .trailing)
      VStack(alignment: .leading, spacing: 2) {
        Text(session.name).foregroundColor(canOpen ? .primary : .secondary)
        Text(canOpen ? detail(session)
                     : "名前に使えない文字があるため、ここからは開けません（削除はできます）")
          .font(MTFont.ui(12, relativeTo: .caption)).foregroundColor(.secondary)
      }
      Spacer()
      if canOpen, openNames.contains(session.name) {
        Text("開いています")
          .font(MTFont.ui(11, .medium))
          .foregroundColor(theme.ok.color)
          .padding(.horizontal, 8)
          .padding(.vertical, 3)
          .background(Capsule().stroke(theme.ok.color, lineWidth: 1))
      }
      if selecting {
        Image(systemName: isChecked ? "checkmark.circle.fill" : "circle")
          .foregroundColor(isChecked ? theme.accent.color : .secondary)
      }
    }
    .contentShape(Rectangle())
    .onTapGesture {
      if selecting {
        if isChecked { selected.remove(session.name) } else { selected.insert(session.name) }
      } else if canOpen {
        onAttach([session.name])   // 閉じるのは SpaceController 側
      }
    }
    .onLongPressGesture {
      if !selecting { selecting = true }
      selected.insert(session.name)
    }
    // 行全体を 1 つのボタンとして読ませる（VoiceOver で「押せる」と分かるように）
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(canOpen ? .isButton : [])
    .accessibilityAddTraits(selecting && isChecked ? .isSelected : [])
  }

  /// 行の 2 行目：ウィンドウ数・最後に動いた時刻・ほかの端末がつないでいるか
  private func detail(_ session: MTTmuxSessionInfo) -> String {
    var parts = ["\(session.windows) ウィンドウ"]
    if let last = session.lastActivity {
      let interval = Date().timeIntervalSince(last)
      if interval < 60 {
        parts.append("たった今")
      } else if interval >= 86400 {
        parts.append("\(Int(interval / 86400))日前")
      } else {
        parts.append(MTLifelineView.ago(interval))
      }
    }
    // つないでいる端末の数には、このアプリ自身のタブも入る。開いているタブの分を引いて
    // 残りがあれば、ほかの端末（別の iPhone・Mac のターミナル）がつないでいる
    let others = session.attached - (openNames.contains(session.name) ? 1 : 0)
    if others > 0 {
      parts.append("ほかの端末が接続中")
    }
    return parts.joined(separator: " · ")
  }

  private func load() async {
    loading = true
    loadError = nil
    hostKeyMismatch = false
    switch await MTTmuxLister(alias: alias).list() {
    case .sessions(let list):
      sessions = list
    case .failed(let reason, let mismatch):
      sessions = []
      loadError = reason
      hostKeyMismatch = mismatch
    }
    loading = false
  }
}
