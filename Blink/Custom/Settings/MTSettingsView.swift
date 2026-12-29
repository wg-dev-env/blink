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

/// アプリ情報の単一定義（GPL のソース入手先 URL など）
enum MTAppInfo {
  static let sourceCodeURL = URL(string: "https://github.com/wg-dev-env/iroha-terminal")!
  static var sourceCodeDisplay: String {
    sourceCodeURL.absoluteString.replacingOccurrences(of: "https://", with: "")
  }
}

/// MoshTerm の設定画面（06 §6.5）。
/// 既存の Blink 設定と併存し、該当する既存画面へはここからも入れる。
/// AI / エージェントの項目は作らない（要件）。
struct MTSettingsView: View {
  @ObservedObject private var themeStore = MTThemeStore.shared
  @ObservedObject private var shield = MTShieldCenter.shared
  // S17: 接続時に tmux セッションピッカーを出すか（既定 ON。OFF＝即接続）
  @AppStorage("MTTmuxPickerEnabled") private var tmuxPickerEnabled = false
  @AppStorage(MTTmuxPrefix.defaultsKey) private var tmuxPrefix = MTTmuxPrefix.ctrlB.rawValue
  // S24: かな漢字変換をどちらで行うか（既定: iOS。オプトイン — 無自覚に azooKey になる事故を防ぐ）
  @AppStorage(MTKanaIME.engineDefaultsKey) private var kanaEngine = MTKanaIME.Engine.system.rawValue

  private var theme: MTTheme { themeStore.currentTheme }

  var body: some View {
    List {
      // 1. プレビューカード（選択中テーマ・diff・三言語）
      Section {
        MTSettingsPreviewCard(theme: theme, diff: themeStore.diffColors)
          .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
      }

      // 2–3. 配色・外観
      Section("外観") {
        Row {
          Label("配色・外観モード・差分の配色", systemImage: "paintpalette")
        } details: {
          MTAppearanceView()
        }
        Row {
          Label("フォントとスタイル", systemImage: "textformat")
        } details: {
          StyleCustomizationView()
        }
        Row {
          Label("画面表示", systemImage: "display")
        } details: {
          DisplaySettingsView()
        }
      }

      // 4. 入力
      Section("入力") {
        Row {
          Label("キーボード", systemImage: "keyboard")
        } details: {
          KBConfigView(config: KBTracker.shared.loadConfig())
        }
        HStack {
          Label("言語", systemImage: "character.ja")
          Spacer()
          Text("システムのキーボードに従う")
            .foregroundColor(.secondary)
        }
      }

      // S24: かな漢字変換のエンジン選択（iOS の IME か、アプリ内蔵の azooKey か）
      Section {
        Picker(selection: $kanaEngine) {
          ForEach(MTKanaIME.Engine.allCases) { engine in
            Text(engine.label).tag(engine.rawValue)
          }
        } label: {
          Label("かな漢字変換", systemImage: "character.textbox.ja")
        }
        .onChange(of: kanaEngine) { _, newValue in
          // iOS に戻したら、アプリ内 IME は即座に降りる（打鍵を横取りしない）
          if newValue != MTKanaIME.Engine.azooKey.rawValue {
            MTKanaIME.shared.deactivate()
          }
        }
      } header: {
        Text("かな漢字変換")
      } footer: {
        Text("iOS … システムのキーボード（日本語 IME）に任せます。\nazooKey … アプリ内蔵の azooKey で変換します。打つときは iOS の入力ソースを「英語（ABC）」にしてください（日本語をキーボード一覧に入れたままで構いません）。英数とかなの切り替えは Ctrl+Shift+Space、または右下の入力モードピルのタップ。キーボード一覧に日本語が無いときは Ctrl+Space や かな/英数キーでも切り替わります。Space で変換・Enter で確定します。")
      }

      // 4.5 tmux（S17）
      Section {
        Toggle("接続時にセッションを選ぶ", isOn: $tmuxPickerEnabled)
      } header: {
        Text("tmux")
      } footer: {
        Text("OFF（既定）では、ホストをタップすると前回使った tmux セッションへ戻ります。そのホストのタブを開いているときは、別のセッションをもう 1 つ開きます。ON にすると、接続のたびにサーバーのセッション一覧から選びます。OFF のままでも、ホストの長押し「セッションを選ぶ…」で一覧を出せます。")
      }

      // 4.6 キー列の tmux prefix キー
      Section {
        Picker("prefix キー", selection: $tmuxPrefix) {
          ForEach(MTTmuxPrefix.allCases) { prefix in
            Text(prefix.title).tag(prefix.rawValue)
          }
        }
      } footer: {
        Text("キーボードの上のキー列にある tmux のキー（画面を分割した絵）が送るキーです。接続先の tmux の prefix と合わせてください（tmux の既定は Ctrl+B）。その左の矢印のキーは Shift+Tab を送ります。")
      }

      // 5. 同期と通知（エンタイトルメント復活まで無効）
      Section {
        HStack {
          Label("iCloud 同期", systemImage: "icloud")
          Spacer()
          Text("準備中").foregroundColor(.secondary)
        }
        HStack {
          Label("プッシュ通知", systemImage: "bell")
          Spacer()
          Text("準備中").foregroundColor(.secondary)
        }
      } header: {
        Text("同期と通知")
      } footer: {
        Text("iCloud と通知を使えるようにしてから有効になります。")
      }

      // 6. セキュリティ
      Section {
        Row {
          Label("認証情報（鍵と証明書）", systemImage: "key")
        } details: {
          KeyListView()
        }
        // 覗き見防止（07 #08）
        Toggle("無操作で伏せる", isOn: $shield.enabled)
        if shield.enabled {
          Picker("伏せるまで", selection: $shield.timeout) {
            Text("30 秒").tag(TimeInterval(30))
            Text("1 分").tag(TimeInterval(60))
            Text("3 分").tag(TimeInterval(180))
          }
          .pickerStyle(.segmented)
          Toggle("戻すときに Face ID", isOn: $shield.requireAuth)
        }
      } header: {
        Text("セキュリティ")
      } footer: {
        Text("「無操作で伏せる」は、環境が本番のホストに繋いだタブが対象です。一定時間さわらないと中身を隠し、タップで戻します。Face ID での画面ロックは従来の設定（Auto Lock）を使用します。")
      }

      // 詳細（Blink の全設定: ホスト・鍵・Default User など）
      Section {
        Row {
          Label("詳細設定", systemImage: "slider.horizontal.3")
        } details: {
          SettingsView()
        }
      } footer: {
        Text("ホスト・鍵・Default User など、Blink 由来の全設定に入れます。")
      }

      // 診断（クラッシュ・ハングの記録）
      Section {
        Row {
          Label("診断（クラッシュ記録）", systemImage: "stethoscope")
        } details: {
          MTDiagnosticsView()
        }
      } footer: {
        Text("アプリが落ちた・固まったときの記録です。端末の中にだけ保存し、どこへも送信しません。落ちた心当たりがあるときは、ここから記録を書き出して共有してください。")
      }

      // 7. 情報
      Section("情報") {
        Row {
          Label("ライセンス", systemImage: "doc.text")
        } details: {
          MTLicensesView()
        }
        Link(destination: MTAppInfo.sourceCodeURL) {
          HStack {
            Label("ソースコード", systemImage: "chevron.left.forwardslash.chevron.right")
            Spacer()
            Image(systemName: "arrow.up.right.square").foregroundColor(.secondary)
          }
        }
      }
    }
    .navigationTitle("設定")
  }
}

/// 選択中テーマで描くプレビューカード（diff と三言語の文字を含む。06 §6.5-1）
struct MTSettingsPreviewCard: View {
  let theme: MTTheme
  let diff: (delText: MTColor, delBg: MTColor, addText: MTColor, addBg: MTColor)

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 6) {
        Circle().fill(theme.ok.color).frame(width: 8, height: 8)
        Text("tmux: main · 接続中")
          .font(MTFont.mono(11))
          .foregroundColor(theme.muted.color)
        Spacer()
        Text(theme.name)
          .font(MTFont.ui(11, .medium))
          .foregroundColor(theme.sub.color)
      }
      .padding(.bottom, 2)

      Text("$ ssh home")
        .font(MTFont.mono(13))
        .foregroundColor(theme.term.color)
      Text("- old_value = 1")
        .font(MTFont.mono(13))
        .foregroundColor(diff.delText.color)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(diff.delBg.color)
      Text("+ new_value = 2")
        .font(MTFont.mono(13))
        .foregroundColor(diff.addText.color)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(diff.addBg.color)
      Text("Aあ漢 ABC 123 → 予測")
        .font(MTFont.mono(13))
        .foregroundColor(theme.ghost.color)
        .underline(true, color: theme.ghost.color)
    }
    .padding(12)
    .background(RoundedRectangle(cornerRadius: 10).fill(theme.bg.color))
    .overlay(RoundedRectangle(cornerRadius: 10).stroke(theme.line.color, lineWidth: 1))
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(Text("テーマ「\(theme.name)」のプレビュー"))
  }
}

// MARK: - ライセンス（06 §6.5-7。GPL-3.0 全文・OFL・ソース URL）

struct MTLicensesView: View {
  var body: some View {
    List {
      Section("本体") {
        Row {
          Text("GNU GPL v3（Blink / Iroha Terminal）")
        } details: {
          MTLicenseTextView(title: "GNU GPL v3", resource: "COPYING", ext: nil)
        }
      }
      Section("書体（SIL Open Font License 1.1）") {
        Row {
          Text("IBM Plex Sans JP")
        } details: {
          MTLicenseTextView(title: "IBM Plex Sans JP", resource: "OFL-IBMPlexSansJP", ext: "txt")
        }
        Row {
          Text("JetBrains Mono")
        } details: {
          MTLicenseTextView(title: "JetBrains Mono", resource: "OFL-JetBrainsMono", ext: "txt")
        }
      }
      Section {
        ForEach(MTTerminalPalette.all) { palette in
          HStack {
            Text(palette.name)
            Spacer()
            Text("\(palette.credit) · \(palette.license)")
              .font(MTFont.ui(12, relativeTo: .caption))
              .foregroundColor(.secondary)
          }
        }
      } header: {
        Text("端末の配色プリセット")
      } footer: {
        Text("配色（色の数値）のみを利用しています。各配色の名称・著作権は上記の権利者に帰属します（MIT / MIT-X11 / Apache-2.0）。")
      }
      Section {
        Link("ソースコードの入手先: \(MTAppInfo.sourceCodeDisplay)",
             destination: MTAppInfo.sourceCodeURL)
      } footer: {
        Text("このアプリは Blink Shell（Blink Mobile Shell Project）のフォークであり、GNU GPL v3 の条件で利用できます。")
      }
    }
    .navigationTitle("ライセンス")
  }
}

struct MTLicenseTextView: View {
  let title: String
  private let text: String

  init(title: String, resource: String, ext: String?) {
    self.title = title
    // 本文は一度だけ読み込む（body 評価のたびのファイル I/O を避ける）
    if let url = Bundle.main.url(forResource: resource, withExtension: ext),
       let content = try? String(contentsOf: url, encoding: .utf8) {
      self.text = content
    } else {
      self.text = "ライセンス本文が見つかりません（\(resource)）"
    }
  }

  var body: some View {
    ScrollView {
      Text(text)
        .font(MTFont.mono(11))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
    }
    .navigationTitle(title)
    .navigationBarTitleDisplayMode(.inline)
  }
}
