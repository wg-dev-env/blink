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
/// 共通サイトのドメイン、URL のパス、規約の行き先（共通サイトの規約か、Apple 標準の EULA か）は
/// まだ決まっていない。ここの値は、まとめる前にアプリが開いていた値をそのまま移しただけで、
/// どれも差し替えが要る。決まったら、このファイルの値だけを直せば
/// 設定画面と Blink の課金画面の両方に効く。
///
/// ソースコードの入手先（GPL）は `MTAppInfo.sourceCodeURL` にある（確定済み）。
enum MTLinks {
  /// プライバシーポリシー。
  /// 【未確定】いまの値は Blink 本家のポリシー。共通サイトのポリシーのページに差し替える。
  static let privacyPolicy = URL(string: "https://blink.sh/pp")!

  /// 利用規約（設定の「Terms of Use」）。
  /// 【未確定】いまの値は Blink の GPL 説明ページ。共通サイトの利用規約か Apple 標準の EULA に差し替える。
  /// 向け直しても、GPL の本文はアプリ内（ライセンスの画面・About）で読める。
  static let termsOfUse = URL(string: "https://blink.sh/blink-gpl")!

  /// サポートの窓口（設定 › サポート）。
  /// 【未確定】いまの値は Blink 本家のサポート宛てメール。共通サイトのサポートのページに差し替える。
  static let support = URL(string: "mailto:support@blink.sh")!
}
