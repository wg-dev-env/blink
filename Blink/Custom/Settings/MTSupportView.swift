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

import RevenueCat
import SwiftUI

/// 設定 › サポート（Blink の SupportView・FeedbackView の代わり）。
///
/// Blink 本家のコミュニティ（Discord・Twitter・Reddit・GitHub Discussions）と「Rate Blink」は出さない。
/// 当方のコミュニティが無く、Blink 本家への問い合わせ・評価に見えてしまうため。
/// Blink の SupportView・FeedbackView のファイルは上流との差を小さく保つため残してある。
struct MTSupportView: View {
  var body: some View {
    List {
      Section {
        Button {
          blink_openurl(MTLinks.support)
        } label: {
          Label("サポートに問い合わせる（Contact Support）", systemImage: "questionmark.bubble")
        }
      } header: {
        Text("お問い合わせ")
      }

      Section {
        Button {
          BKLinkActions.sendToDocumentation()
        } label: {
          HStack {
            Label("Blink Shell のドキュメント（英語）", systemImage: "book")
            Spacer()
            Text("docs.blink.sh").foregroundColor(.secondary)
          }
        }
      } header: {
        Text("使い方")
      } footer: {
        Text("Iroha Terminal は Blink Shell の改変版です。ホスト・鍵・mosh などの使い方は、元になった Blink Shell の文書（英語）で説明されています。Iroha Terminal で足した機能は載っていません。")
      }

      Section {
        Link(destination: MTAppInfo.sourceCodeURL) {
          HStack {
            Label("GitHub", systemImage: "chevron.left.forwardslash.chevron.right")
            Spacer()
            Text(MTAppInfo.sourceCodeDisplay.replacingOccurrences(of: "github.com/", with: ""))
              .foregroundColor(.secondary)
          }
        }
      } header: {
        Text("ソースコード")
      }

      Section {
        Button {
          UIPasteboard.general.string = Purchases.shared.appUserID
        } label: {
          Label("ユーザー ID をコピー（Copy User ID）", systemImage: "doc.on.clipboard")
        }
      } header: {
        Text("内部情報")
      }
    }
    .listStyle(.grouped)
    .navigationTitle("サポート")
  }
}
