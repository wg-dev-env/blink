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

/// Blink 本家の課金まわりの画面を出すかどうか。
///
/// Blink の課金コード（`Blink/Subscriptions/`）は Blink の商品 ID・権利 ID・プラン名を前提にしており、
/// Iroha Terminal ではそのまま出せない。商品構成が決まって Iroha 用の課金部品ができるまでの暫定として、
/// 次の入口をすべて止める。課金コードのファイルは消さない。
///
/// - 設定の「Subscription」欄（プラン名・「Get Blink+」・「Build Beta」）
/// - 設定の「Trial support」欄（試用中のサポート）
/// - 起動時の購入画面（ペイウォール。`SceneDelegate._showPaywallIfNeeded`）
///
/// 試用の通知は、購入画面での購入の流れからしか予約されないので、購入画面を止めれば出ない。
///
/// 公開オプション（Developer / TestFlight / App Store）によらず止める。
/// App Store のオプションでは、課金していない利用者は Blink の判定で `.Free` になり購入画面が全面に出る。
/// それを止めるので、課金していない利用者も機能の制限を受けない。
///
/// RevenueCat の `configure` は止めない（`Purchases.shared` を参照する箇所が残っており、
/// configure 前に参照すると落ちるため。Iroha 用の課金部品でもそのまま使う）。
enum MTBlinkPurchases {
  /// `true` にすると、Blink 本家の課金画面と Subscription 欄が元どおり出る。
  static let showsUI = false
}
