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

/// アプリから開くポリシー・規約・サポートの URL（1 か所にまとめたもの）。
///
/// 行き先はアプリ共通の静的サイト（GitHub リポジトリ wg-dev-env/wgdev-site を GitHub Pages で配信）。
/// 独自ドメインは取らず、GitHub Pages の既定の URL をそのまま使う。
/// 利用規約は Apple 標準の EULA ではなく、共通サイトの利用規約を開く。
/// ここの値を直せば、設定画面・課金画面・サポート画面のすべてに効く。
///
/// ソースコードの入手先（GPL）は `MTAppInfo.sourceCodeURL` にある。
enum MTLinks {
  /// プライバシーポリシー（Iroha Terminal のアプリ別ページ。共通ポリシーへのリンクを含む）。
  static let privacyPolicy = URL(string: "https://wg-dev-env.github.io/wgdev-site/privacy/moshterm/")!

  /// 利用規約（設定の「Terms of Use」・課金画面の規約リンク）。
  /// GPL の本文はアプリ内（ライセンスの画面・About）で読める。
  static let termsOfUse = URL(string: "https://wg-dev-env.github.io/wgdev-site/terms/")!

  /// サポートの窓口（設定 › サポート）。
  static let support = URL(string: "https://wg-dev-env.github.io/wgdev-site/support/")!
}
