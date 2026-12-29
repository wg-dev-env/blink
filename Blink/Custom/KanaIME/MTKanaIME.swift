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
import Foundation
import UIKit
import KanaKanjiConverterModuleWithDefaultDictionary

/// アプリ内かな漢字変換（S24、13 §6）。
/// 外付けキーボードでは iOS のキーボード拡張（azooKey 等）が使えないため、
/// AzooKeyKanaKanjiConverter をアプリに組み込み、打鍵を `SmarterTermInput.onOut` で
/// 横取りしてかな漢字変換する。未確定文字列は端末に書かず候補バーにだけ表示し、
/// 確定文字列のみ端末へ書く（hterm の composition 経路のバグ群を踏まない。12 §I-1〜I-8）。
///
/// 利用前提: 打鍵中の iOS の入力ソースは ABC（英語）であること。日本語（Apple IME）が
/// アクティブだと Apple IME が先に打鍵を取るため、こちらには届かない。
/// キーボード一覧に日本語を入れたままでも構わない（他アプリの日本語入力のため）。
/// ただしそのときは Ctrl+Space が iPadOS の入力ソース切替に使われるので、
/// 切り替えは Ctrl+Shift+Space か入力モードピルのタップで行う
/// （`systemHasJapaneseKeyboard` を見て Ctrl+Space を譲る）。
final class MTKanaIME: ObservableObject {
  static let shared = MTKanaIME()

  /// onOut での打鍵 1 件の裁き
  enum Decision {
    case passthrough     // 従来どおり端末へ
    case swallow         // IME が消費（端末へ書かない）
    case output(String)  // 確定文字列に差し替えて端末へ
  }

  /// かな漢字変換をどちらで行うか（UserDefaults）
  enum Engine: String, CaseIterable, Identifiable {
    case system   // iOS のキーボード（Apple IME）に任せる。アプリ内 IME は完全に無効
    case azooKey  // アプリ内蔵の azooKey で変換する
    var id: String { rawValue }
    var label: String {
      switch self {
      case .system: return "iOS"
      case .azooKey: return "azooKey"
      }
    }
  }
  static let engineDefaultsKey = "MTKanaIMEEngine"

  /// かな ON のときに全角へ置き換える記号（Apple の日本語 IME に合わせる）。
  /// azooKey の変換表（defaultRoman2Kana）には記号が 1 件も無いため、アプリ側で用意する。
  private static let fullWidthSymbols: [String: String] = [
    ".": "。", ",": "、", "!": "！", "?": "？",
    "[": "「", "]": "」", "/": "・",
  ]
  /// 長音符。"-" の打鍵をこれに置き換えて未確定文字列へ渡す
  private static let prolongedSoundMark = "ー"

  // MARK: - UI へ公開する状態（候補バー・ピルが観測する）

  @Published private(set) var active = false
  /// 未確定のひらがな（ローマ字は ComposingText が逐次変換）
  @Published private(set) var composing = ""
  /// 変換候補（変換中のみ非空）
  @Published private(set) var candidates: [String] = []
  @Published private(set) var selectedIndex = 0
  /// 候補バーを出すべきか
  var barVisible: Bool { active && (!composing.isEmpty || !candidates.isEmpty) }

  // MARK: - 内部状態

  private var composingText = ComposingText()
  private var lastResults: [Candidate] = []
  private var converter: KanaKanjiConverter? = nil
  /// 直近にハードウェアキー経路で切り替えた時刻（同じ打鍵が NUL でも届くため二重切替を防ぐ）
  private var lastHardwareToggle: TimeInterval = 0

  /// 学習を更新したが、まだ保存していないか
  private var learningDirty = false
  /// 打鍵が落ち着いたら保存するための予約
  private var learningSaveWork: DispatchWorkItem?
  /// 最後の確定から保存までの待ち時間。続けて打っている間は保存を挟まない
  private static let learningSaveDelay: TimeInterval = 2

  private init() {
    // アプリが背景へ回るときは、待たずに保存する（そのまま終了させられることがある）
    NotificationCenter.default.addObserver(
      forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
    ) { [weak self] _ in
      self?.saveLearningIfNeeded()
    }
    #if BLINK_PUBLISHING_OPTION_DEVELOPER
    // シミュレータ検証用（S24）: 切替キーが HID 注入できないため、
    // `simctl launch <udid> com.wgdevenv.moshterm -MTKanaIMEAutoOn YES` で起動時から ON にできる
    if UserDefaults.standard.bool(forKey: "MTKanaIMEAutoOn") {
      DispatchQueue.main.async { self.activate() }
    }
    #endif
  }

  /// 既定は .system（オプトイン）。azooKey のまま気づかず ON になると打鍵が飲み込まれ、
  /// ログインすらできなくなるため、設定で明示的に選んだ人だけに限定する
  var engine: Engine {
    Engine(rawValue: UserDefaults.standard.string(forKey: Self.engineDefaultsKey) ?? "")
      ?? .system
  }

  /// iOS のキーボード一覧に日本語が入っているか（アクティブかどうかではなく、入っているか）。
  /// 入っていると Ctrl+Space は iPadOS が入力ソース切替に使うため、押すと
  /// 「入力ソースが日本語に変わる」と「azooKey が ON になる」が同時に起きて二重変換になる。
  /// そのときは Ctrl+Space を iPadOS に譲り、切替は Ctrl+Shift+Space とピルのタップで行う。
  /// メインスレッドから呼ぶ（pressesBegan / onOut はいずれもメインスレッド）
  var systemHasJapaneseKeyboard: Bool {
    UITextInputMode.activeInputModes.contains { ($0.primaryLanguage ?? "").hasPrefix("ja") }
  }

  // MARK: - 変換エンジン

  /// 学習データの保存先（アプリコンテナ内。再起動後も効く）
  private static func memoryDirectory() -> URL {
    let base = (try? FileManager.default.url(
      for: .applicationSupportDirectory, in: .userDomainMask,
      appropriateFor: nil, create: true)) ?? FileManager.default.temporaryDirectory
    let dir = base.appendingPathComponent("KanaIME/memory", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private lazy var options: ConvertRequestOptions = {
    let mem = Self.memoryDirectory()
    return ConvertRequestOptions(
      N_best: 9,
      requireJapanesePrediction: false,
      requireEnglishPrediction: false,
      keyboardLanguage: .ja_JP,
      learningType: .inputAndOutput,
      memoryDirectoryURL: mem,
      sharedContainerURL: mem,
      textReplacer: .empty,
      specialCandidateProviders: nil,
      metadata: nil
    )
  }()

  /// 初回のみ同期で生成する（実測: 初期化 19ms＋初回変換 226ms。IME ON 後の最初の変換時だけ）
  private func ensureConverter() -> KanaKanjiConverter {
    if let converter { return converter }
    let c = KanaKanjiConverter.withDefaultDictionary()
    converter = c
    return c
  }

  /// 学習のリセット（設定画面から）
  func resetLearning() {
    learningSaveWork?.cancel()
    learningDirty = false
    ensureConverter().resetMemory()
  }

  // MARK: - 学習の保存
  //
  // azooKey の `updateLearningData` はメモリ上の学習を更新するだけで、
  // `commitUpdateLearningData` を呼ぶまでファイルへ書かない。以前は呼んでいなかったため、
  // 学習はアプリを終了すると消え、毎回まっさらな候補順から始まっていた（単体で実測:
  // 保存しないと次の起動で元の第 1 候補のまま、保存すると選んだ候補が第 1 候補になる）。
  //
  // 保存は学習ファイル全体の書き直しで、実測 2〜3 ms（学習が増えると伸びる）。確定の
  // たびに打鍵の途中で挟まないよう、最後の確定から少し待ってまとめて保存する。
  // かなを OFF にしたとき・アプリが背景へ回るときは待たずに保存する。

  /// 確定で学習を更新したあとに呼ぶ。打鍵が落ち着いたら保存する
  private func scheduleLearningSave() {
    learningDirty = true
    learningSaveWork?.cancel()
    let work = DispatchWorkItem { [weak self] in self?.saveLearningIfNeeded() }
    learningSaveWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.learningSaveDelay, execute: work)
  }

  /// 未保存の学習があれば保存する（メインスレッドから呼ぶ。変換器はスレッドをまたげない）
  private func saveLearningIfNeeded() {
    learningSaveWork?.cancel()
    learningSaveWork = nil
    guard learningDirty, let converter else { return }
    learningDirty = false
    converter.commitUpdateLearningData()
  }

  // MARK: - ON / OFF

  func toggle() { active ? deactivate() : activate() }

  func activate() {
    guard engine == .azooKey else { return }
    guard !active else { return }
    active = true
    MTInputModeCenter.shared.setInAppKana(true)
  }

  func deactivate() {
    guard active else { return }
    clearComposition()
    active = false
    MTInputModeCenter.shared.setInAppKana(false)
    saveLearningIfNeeded()
  }

  /// JIS 外付けキーボードのかな（Lang1）/英数（Lang2）キー（KBWebView.pressesBegan から）。
  /// 切り替えに使ったことを返す。呼び元はこれが true のときキーを飲み込む
  /// （super へ流すと、ABC レイアウトでは JIS のかなキーが文字として端末に届く）
  @discardableResult
  func hardwareKanaKey(kana: Bool) -> Bool {
    guard engine == .azooKey else { return false }
    lastHardwareToggle = ProcessInfo.processInfo.systemUptime
    kana ? activate() : deactivate()
    return true
  }

  /// Ctrl+Space（KBWebView.pressesBegan から）。
  /// 端末向けの NUL（^@）に化けない構成でも切り替えられるよう、UIKit 側でも受ける
  @discardableResult
  func hardwareToggleKey() -> Bool {
    guard engine == .azooKey else { return false }
    lastHardwareToggle = ProcessInfo.processInfo.systemUptime
    toggle()
    return true
  }

  // MARK: - 打鍵の裁き（SmarterTermInput.onOut から。メインスレッド）

  func handle(_ data: String) -> Decision {
    // 切替キー: Ctrl+Space は端末では NUL（^@）として届く。
    // 同じ打鍵を pressesBegan でも受けているときは、そちらで切替済みなので飲み込むだけ
    if engine == .azooKey && data == "\u{00}" {
      // 日本語キーボードが入っているときの Ctrl+Space は iPadOS のものなので切り替えない。
      // 端末へ NUL を書かないのは従来どおり（余計な文字を出さない）
      if ProcessInfo.processInfo.systemUptime - lastHardwareToggle > 0.5,
         !systemHasJapaneseKeyboard {
        toggle()
      }
      return .swallow
    }
    guard active else { return .passthrough }

    let converting = !candidates.isEmpty

    // --- 変換中（候補選択） ---
    if converting {
      switch data {
      case " ", "\t", "\u{1B}[C", "\u{1B}OC":   // 次候補（Space / Tab / →）
        selectedIndex = (selectedIndex + 1) % candidates.count
        return .swallow
      case "\u{1B}[Z", "\u{1B}[D", "\u{1B}OD":  // 前候補（Shift-Tab / ←）
        selectedIndex = (selectedIndex + candidates.count - 1) % candidates.count
        return .swallow
      case "\r":                                 // 確定
        return commitSelected()
      case "\u{7F}", "\u{1B}":                   // 変換を取り消してひらがな編集へ戻る
        candidates = []
        lastResults = []
        selectedIndex = 0
        return .swallow
      default:
        if isRomajiInput(data) {
          // 選択中の候補を確定してから、新しい入力を始める
          let committed = commitSelectedText()
          feedRomaji(data)
          return committed.isEmpty ? .swallow : .output(committed)
        }
        if let symbol = Self.fullWidthSymbols[data] {
          // 選択中の候補を確定してから全角記号を出す
          let committed = commitSelectedText()
          return .output(committed + symbol)
        }
        // それ以外（Ctrl 系・矢印など）: 選択中の候補を確定し、キー自体は端末へ通す
        let committed = commitSelectedText()
        return .output(committed + data)
      }
    }

    // --- ひらがな編集中 ---
    if !composing.isEmpty {
      switch data {
      case " ":                                  // 変換開始
        startConversion()
        return .swallow
      case "\r":                                 // ひらがなのまま確定
        let text = composing
        clearComposition()
        return .output(text)
      case "\u{7F}":                             // 1 文字削除
        composingText.deleteBackwardFromCursorPosition(count: 1)
        typedText = nil
        composing = composingText.convertTarget
        if composing.isEmpty { clearComposition() }
        return .swallow
      case "\u{1B}":                             // 全消去（IME は ON のまま）
        clearComposition()
        return .swallow
      default:
        if isRomajiInput(data) {
          feedRomaji(data)
          return .swallow
        }
        if let symbol = Self.fullWidthSymbols[data] {
          feedSymbol(symbol, typed: data)
          return .swallow
        }
        if Self.isPrintableASCII(data) {
          // 数字・記号（@ _ : など）は半角のまま未確定文字列へ入れる。
          // 以前は端末へ素通ししていたため、未確定より先に端末へ出て順序が入れ替わっていた
          // （実測: kore3 → 端末に「3」が先に出て、「これ」が後から確定される）
          feedSymbol(data, typed: data)
          return .swallow
        }
        // 制御キー（Ctrl-C 等）・エスケープシーケンス・その他の文字:
        // 未確定は保持したまま素通しする（^C を絶対に飲み込まない。12 §E-6 の教訓）
        return .passthrough
      }
    }

    // --- IME ON・未確定なし ---
    if isRomajiInput(data) {
      feedRomaji(data)
      return .swallow
    }
    if let symbol = Self.fullWidthSymbols[data] {
      // 未確定が無いので変換を挟まず、全角記号をそのまま端末へ
      return .output(symbol)
    }
    return .passthrough
  }

  // MARK: - 内部処理

  /// ローマ字入力として受けるか（英字と、かな入力で使う長音符）
  private func isRomajiInput(_ data: String) -> Bool {
    guard data.count == 1, let scalar = data.unicodeScalars.first else { return false }
    return (0x41...0x5A).contains(scalar.value)    // A-Z
      || (0x61...0x7A).contains(scalar.value)      // a-z
      || (!composing.isEmpty && data == "-")       // ー（編集中のみ）
  }

  /// 空白を除く半角の印字可能文字 1 文字か（! 〜 ~）
  private static func isPrintableASCII(_ data: String) -> Bool {
    guard data.count == 1, let scalar = data.unicodeScalars.first else { return false }
    return (0x21...0x7E).contains(scalar.value)
  }

  /// 打ったままの英数字（例: iphone）。変換候補の末尾に足す。
  /// azooKey の候補はかなへ直した後の文字列（いpほね）から作るため、打った英字そのものは
  /// 候補に出ない（実測: iphone → 「異p骨」…、test → 「手st」…）。
  /// ComposingText の入力列からは戻せない（未解決の n を「ん」にする処理が n を 1 つ足す）
  /// ので、打鍵をそのまま控えておく。1 文字削除したら打鍵と一致しなくなるので nil にする
  private var typedText: String? = ""

  private func noteTyped(_ data: String) {
    typedText = typedText.map { $0 + data }
  }

  private func feedRomaji(_ data: String) {
    noteTyped(data)
    // azooKey のローマ字表に "-" は無く、そのまま渡すと未確定文字列にリテラルの "-" が残る
    // （実測: ki-bo-do -> 「き-ぼ-ど」-> 候補「機-簿-度」）。長音符に置き換えて渡す
    if data == "-" {
      composingText.insertAtCursorPosition(Self.prolongedSoundMark, inputStyle: .direct)
    } else {
      composingText.insertAtCursorPosition(data, inputStyle: .roman2kana)
    }
    composing = composingText.convertTarget
    MTInputModeCenter.shared.setComposing(true)
  }

  /// 全角記号を未確定文字列へ入れる。
  /// 入れる前に末尾の未解決 "n" を「ん」にする（実測: 解決せずに入れると
  /// 「もうてn。」のままになり変換できない）
  private func feedSymbol(_ symbol: String, typed: String) {
    noteTyped(typed)
    resolvePendingN()
    composingText.insertAtCursorPosition(symbol, inputStyle: .direct)
    composing = composingText.convertTarget
    MTInputModeCenter.shared.setComposing(true)
  }

  /// 末尾の未解決 "n" を「ん」として確定させる（kanjihenkan -> かんじへんかん）
  private func resolvePendingN() {
    guard composingText.convertTarget.hasSuffix("n") else { return }
    composingText.insertAtCursorPosition("n", inputStyle: .roman2kana)
    composing = composingText.convertTarget
  }

  /// 候補バーに出す最大数（mainResults は予測含め数百件返るため切る）
  private static let maxCandidates = 9

  private func startConversion() {
    resolvePendingN()
    let result = ensureConverter().requestCandidates(composingText, options: options)
    lastResults = Array(result.mainResults.prefix(Self.maxCandidates))
    candidates = lastResults.map(\.text)
    // 打ったままの英数字を末尾に足す（← / Shift-Tab の 1 回で選べる）。
    // lastResults には入れないので、確定しても学習はしない（commitSelectedText の添字判定）
    if let typed = typedText, !typed.isEmpty, !candidates.contains(typed) {
      candidates.append(typed)
    }
    selectedIndex = 0
  }

  /// 選択中候補のテキストを取り出し、学習を確定して状態を片付ける
  private func commitSelectedText() -> String {
    guard selectedIndex < candidates.count else { return "" }
    let text = candidates[selectedIndex]
    if selectedIndex < lastResults.count, let converter {
      let candidate = lastResults[selectedIndex]
      converter.setCompletedData(candidate)
      converter.updateLearningData(candidate)
      scheduleLearningSave()
    }
    clearComposition()
    return text
  }

  private func commitSelected() -> Decision {
    let text = commitSelectedText()
    return text.isEmpty ? .swallow : .output(text)
  }

  private func clearComposition() {
    composingText = ComposingText()
    typedText = ""
    composing = ""
    candidates = []
    lastResults = []
    selectedIndex = 0
    converter?.stopComposition()
    MTInputModeCenter.shared.setComposing(false)
  }
}
