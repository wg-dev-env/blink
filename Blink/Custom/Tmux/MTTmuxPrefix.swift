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

/// キー列の「tmux prefix」キーが送るキー。接続先の tmux の `prefix` と合わせる（既定は Ctrl+B）。
///
/// 画面のキーボードで prefix を送るには Ctrl を押してから B と 2 回かかるので、
/// 1 タップで送れるキーをキー列に置いている（`KBKeyValue.tmuxPrefix`）。
enum MTTmuxPrefix: String, CaseIterable, Identifiable {
  case ctrlB = "b"
  case ctrlA = "a"
  case ctrlS = "s"
  case ctrlQ = "q"
  case ctrlT = "t"
  case ctrlSpace = "space"

  /// 設定の保存先（UserDefaults）。値は rawValue
  static let defaultsKey = "MTTmuxPrefixKey"

  var id: String { rawValue }

  /// 設定画面に出す名前
  var title: String {
    switch self {
    case .ctrlSpace: return "Ctrl+Space"
    default: return "Ctrl+\(rawValue.uppercased())"
    }
  }

  /// 端末へ送る 1 バイト。Ctrl+英字は文字コードの下位 5 ビット（Ctrl+B = 0x02）、
  /// Ctrl+Space は NUL
  var sequence: String {
    switch self {
    case .ctrlSpace: return "\u{00}"
    default:
      let code = rawValue.unicodeScalars.first!.value & 0x1F
      return String(UnicodeScalar(UInt8(code)))
    }
  }

  /// 保存された値を読む。未設定・知らない値なら既定の Ctrl+B
  static func value(for stored: String?) -> MTTmuxPrefix {
    stored.flatMap(MTTmuxPrefix.init(rawValue:)) ?? .ctrlB
  }

  /// いまの設定
  static var current: MTTmuxPrefix {
    value(for: UserDefaults.standard.string(forKey: defaultsKey))
  }
}
