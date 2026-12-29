//////////////////////////////////////////////////////////////////////////////////
//
// 64_MoshTerm カスタム
//
// tmux セッション一覧（MTTmuxLister）の出力の読み取りを確かめる。
//
// This file is part of a fork of Blink (GPL-3.0).
// 本ファイルも GPL-3.0 で提供される。
//
//////////////////////////////////////////////////////////////////////////////////

import XCTest

@testable import Blink

class MTTmuxListerTests: XCTestCase {

  /// 区切りに制御文字を使わない。tmux は UTF-8 でないクライアントへ制御文字を `_` に
  /// 置き換えて出力するため、タブ区切りだと名前が「実名_ウィンドウ数」に化ける
  func testListFormatHasNoControlCharacters() {
    XCTAssertFalse(MTTmuxLister.listFormat.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7f })
    XCTAssertTrue(MTTmuxLister.listFormat.hasPrefix("#{session_name}:#{session_windows}:"))
  }

  func testParsesNameAndWindows() {
    let list = MTTmuxLister.parseList("main-23:1\nmain-7:3\nobsidian-remote-control:1\n")
    XCTAssertEqual(list.map(\.name), ["main-23", "main-7", "obsidian-remote-control"])
    XCTAssertEqual(list.map(\.windows), [1, 3, 1])
  }

  /// 末尾が `_1` の実在する名前を、そのまま読む（削って別名にしない）
  func testKeepsUnderscoreSuffixedNames() {
    let list = MTTmuxLister.parseList("main-6_1:2\nmain-6_1_1_1_1:1")
    XCTAssertEqual(list.map(\.name), ["main-6_1", "main-6_1_1_1_1"])
    XCTAssertEqual(list.map(\.windows), [2, 1])
  }

  /// つないでいる端末の数と最後に動いた時刻を読み、新しい順に並べる
  func testParsesAttachedAndActivityAndSortsNewestFirst() {
    let list = MTTmuxLister.parseList("old:1:0:1000\nnew:2:1:3000\nmid:1:2:2000\nnotime:1\n")
    XCTAssertEqual(list.map(\.name), ["new", "mid", "old", "notime"])
    XCTAssertEqual(list.map(\.attached), [1, 2, 0, 0])
    XCTAssertEqual(list.first?.lastActivity, Date(timeIntervalSince1970: 3000))
    XCTAssertNil(list.last?.lastActivity)
  }

  func testEmptyOutputMeansNoSessions() {
    XCTAssertTrue(MTTmuxLister.parseList("").isEmpty)
    XCTAssertTrue(MTTmuxLister.parseList("\n\n").isEmpty)
  }

  func testTolerantOfOddLines() {
    // 区切りが無い行は名前だけ、名前が空の行は捨てる、数でないウィンドウ数は 1、CRLF も読む
    let list = MTTmuxLister.parseList("plain\r\n:4\nwork:x\nlast:12\r\n")
    XCTAssertEqual(list.map(\.name), ["plain", "work", "last"])
    XCTAssertEqual(list.map(\.windows), [1, 1, 12])
  }
}

class MTTmuxSessionNameTests: XCTestCase {

  /// 新しく作る名前の候補は、サーバーにある名前と重ならない最小のもの
  func testSuggestNewName() {
    XCTAssertEqual(MTTmuxSession.suggestNewName(base: "main", existing: []), "main")
    XCTAssertEqual(MTTmuxSession.suggestNewName(base: "main", existing: ["work"]), "main")
    XCTAssertEqual(MTTmuxSession.suggestNewName(base: "main", existing: ["main"]), "main-2")
    XCTAssertEqual(MTTmuxSession.suggestNewName(base: "main", existing: ["main", "main-2", "main-4"]), "main-3")
  }

  /// ホストをタップしたときの行き先は、最後に使った名前。無ければホスト設定の名前
  func testNameToReturn() {
    let alias = "test-host-\(UUID().uuidString)"
    XCTAssertEqual(MTTmuxSession.shared.nameToReturn(forAlias: alias, base: "main"), "main")
    MTTmuxSession.shared.noteLastName("work", forAlias: alias)
    XCTAssertEqual(MTTmuxSession.shared.nameToReturn(forAlias: alias, base: "main"), "work")
    // 接続コマンドに埋め込めない名前を覚えていたら、ホスト設定の名前に戻す
    MTTmuxSession.shared.noteLastName("bad name;rm", forAlias: alias)
    XCTAssertEqual(MTTmuxSession.shared.nameToReturn(forAlias: alias, base: "main"), "main")
  }

  /// サーバーから消したセッションは、行き先として覚えたままにしない
  func testForgetLastName() {
    let alias = "test-host-\(UUID().uuidString)"
    MTTmuxSession.shared.noteLastName("work", forAlias: alias)
    // 別の名前を消しても、覚えている行き先は変わらない
    MTTmuxSession.shared.forgetLastName("other", forAlias: alias)
    XCTAssertEqual(MTTmuxSession.shared.nameToReturn(forAlias: alias, base: "main"), "work")
    MTTmuxSession.shared.forgetLastName("work", forAlias: alias)
    XCTAssertEqual(MTTmuxSession.shared.nameToReturn(forAlias: alias, base: "main"), "main")
  }

  /// `.` 入りの名前は `tmux new -A -s` で戻れないので、接続コマンドに使わない
  func testDotIsNotSafeInSessionName() {
    XCTAssertTrue(TmuxAutoAttach.isSafeSessionName("main-2_a"))
    XCTAssertFalse(TmuxAutoAttach.isSafeSessionName("my.proj"))
    XCTAssertEqual(TmuxAutoAttach.sanitizedSessionName("my.proj"), TmuxAutoAttach.defaultSessionName)
  }
}

/// 削除スクリプトの組み立て（サーバーでの動きは専用ソケットの tmux で別途実測）
final class MTTmuxKillerTests: XCTestCase {
  /// 名前を `-t` に渡さない。`-t '=a.b'` は `.` をペインの区切りと読み、消えていないのに
  /// 「消えた」と判定していた
  func testKillScriptDoesNotTargetByName() {
    let script = MTTmuxKiller.killScript(sessionName: "a.b")
    XCTAssertTrue(script.hasPrefix("n='a.b'; "))
    XCTAssertFalse(script.contains("-t '"))
    XCTAssertFalse(script.contains("has-session"))
    XCTAssertTrue(script.contains("kill-session -t \"$i\""))
    XCTAssertTrue(script.contains("grep -Fxq -e \"$n\""))
  }

  /// 名前の中の ' でシェルの引用が切れない
  func testKillScriptEscapesSingleQuote() {
    let script = MTTmuxKiller.killScript(sessionName: "a'b")
    XCTAssertTrue(script.hasPrefix("n='a'\\''b'; "))
  }
}

final class MTTmuxHistoryTests: XCTestCase {
  /// 名前は完全一致で、末尾に `:` を付ける（`.` 入りの名前をペインの区切りと読ませない）。
  /// 日本語が化けないよう -u、折り返しを戻す -J、失敗しても終了コードは 0
  func testCaptureScript() {
    let script = MTTmuxHistory.captureScript(sessionName: "a.b", lines: 3000)
    XCTAssertTrue(script.hasPrefix("n='a.b'; "))
    XCTAssertTrue(script.contains("tmux -u capture-pane -p -J -S -3000 -t \"=$n:\""))
    XCTAssertTrue(script.hasSuffix("|| echo __MT_NO_SESSION__"))
  }

  /// 名前の中の ' でシェルの引用が切れない
  func testCaptureScriptEscapesSingleQuote() {
    let script = MTTmuxHistory.captureScript(sessionName: "a'b")
    XCTAssertTrue(script.hasPrefix("n='a'\\''b'; "))
  }

  /// 末尾の空行（画面の下の余白）だけを落とす。途中の空行と行頭の空白は残す
  func testTidyDropsOnlyTrailingBlankLines() {
    XCTAssertEqual(MTTmuxHistory.tidy("a\n\n  b\n\n   \n\n"), "a\n\n  b")
    XCTAssertEqual(MTTmuxHistory.tidy("a\r\nb\r\n"), "a\nb")
    XCTAssertEqual(MTTmuxHistory.tidy("\n\n"), "")
  }

  /// 目印だけの出力は「セッションが無い」。本文に目印の文字があっても履歴として扱う
  func testParseDetectsMissingSession() throws {
    XCTAssertThrowsError(try MTTmuxHistory.parse("__MT_NO_SESSION__\n", sessionName: "main"))
    XCTAssertEqual(try MTTmuxHistory.parse("echo __MT_NO_SESSION__\nok\n", sessionName: "main"),
                   "echo __MT_NO_SESSION__\nok")
  }
}

final class MTImageUploadTests: XCTestCase {
  private let utc = TimeZone(identifier: "UTC")!

  /// 名前は日時から作り、同じ秒の 2 枚目からは番号を付ける
  func testFileName() {
    let date = Date(timeIntervalSince1970: 1_798_539_330) // 2026-12-29 10:15:30 UTC
    XCTAssertEqual(MTImageUpload.fileName(date: date, fileExtension: "png", timeZone: utc),
                   "img-20261229-101530.png")
    XCTAssertEqual(MTImageUpload.fileName(date: date, fileExtension: "jpg", sequence: 3, timeZone: utc),
                   "img-20261229-101530-3.jpg")
  }

  func testJoin() {
    XCTAssertEqual(MTImageUpload.join("/Users/a", ".iroha/uploads"), "/Users/a/.iroha/uploads")
    XCTAssertEqual(MTImageUpload.join("/", ".iroha"), "/.iroha")
  }

  /// ふつうのパスはそのまま。空白・日本語・' が混じれば、シェルで 1 語になるよう囲む
  func testShellWord() {
    XCTAssertEqual(MTImageUpload.shellWord("/Users/a/.iroha/uploads/img-1.png"),
                   "/Users/a/.iroha/uploads/img-1.png")
    XCTAssertEqual(MTImageUpload.shellWord("/Users/a b/x.png"), "'/Users/a b/x.png'")
    XCTAssertEqual(MTImageUpload.shellWord("/home/太郎/x.png"), "'/home/太郎/x.png'")
    XCTAssertEqual(MTImageUpload.shellWord("/a'b/x.png"), "'/a'\\''b/x.png'")
    XCTAssertEqual(MTImageUpload.shellWord("/a$(id)/x.png"), "'/a$(id)/x.png'")
  }

  /// 長辺を上限に収める。縦横比は変えず、小さい画像は拡大しない
  func testFittedSize() {
    XCTAssertEqual(MTImageUpload.fittedSize(CGSize(width: 4000, height: 3000), maxLongSide: 2000),
                   CGSize(width: 2000, height: 1500))
    XCTAssertEqual(MTImageUpload.fittedSize(CGSize(width: 1000, height: 3000), maxLongSide: 1500),
                   CGSize(width: 500, height: 1500))
    XCTAssertEqual(MTImageUpload.fittedSize(CGSize(width: 800, height: 600), maxLongSide: 2000),
                   CGSize(width: 800, height: 600))
  }

  /// 上限以下なら PNG のまま、超えたら縮めて JPEG
  func testEncodeChoosesFormatBySize() throws {
    let image = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).image { ctx in
      UIColor.red.setFill()
      ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
    }
    let png = try MTImageUpload.encode(image)
    XCTAssertEqual(png.fileExtension, "png")
    XCTAssertEqual(Array(png.data.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
    let jpeg = try MTImageUpload.encode(image, pngLimit: 10)
    XCTAssertEqual(jpeg.fileExtension, "jpg")
    XCTAssertEqual(Array(jpeg.data.prefix(2)), [0xFF, 0xD8])
  }
}

final class MTKeyRowAgentKeysTests: XCTestCase {
  /// Ctrl+英字は文字コードの下位 5 ビット、Ctrl+Space は NUL
  func testPrefixSequence() {
    XCTAssertEqual(MTTmuxPrefix.ctrlB.sequence, "\u{02}")
    XCTAssertEqual(MTTmuxPrefix.ctrlA.sequence, "\u{01}")
    XCTAssertEqual(MTTmuxPrefix.ctrlS.sequence, "\u{13}")
    XCTAssertEqual(MTTmuxPrefix.ctrlQ.sequence, "\u{11}")
    XCTAssertEqual(MTTmuxPrefix.ctrlT.sequence, "\u{14}")
    XCTAssertEqual(MTTmuxPrefix.ctrlSpace.sequence, "\u{00}")
    XCTAssertEqual(MTTmuxPrefix.ctrlB.title, "Ctrl+B")
    XCTAssertEqual(MTTmuxPrefix.ctrlSpace.title, "Ctrl+Space")
  }

  /// 未設定・知らない値は既定の Ctrl+B
  func testPrefixFallsBackToCtrlB() {
    XCTAssertEqual(MTTmuxPrefix.value(for: nil), .ctrlB)
    XCTAssertEqual(MTTmuxPrefix.value(for: "zzz"), .ctrlB)
    XCTAssertEqual(MTTmuxPrefix.value(for: "a"), .ctrlA)
  }

  /// Shift+Tab は ESC [ Z。ほかのキーは従来の経路のまま（決まった文字列を持たない）
  func testDirectOutput() {
    XCTAssertEqual(KBKeyValue.shiftTab.directOutput, "\u{1B}[Z")
    XCTAssertNil(KBKeyValue.tab.directOutput)
    XCTAssertNil(KBKeyValue.esc.directOutput)
    XCTAssertNil(KBKeyValue.text(value: "a").directOutput)
  }

  /// どの機種のキー列にも 2 つのキーがあり、保存形式（Codable）でも往復できる
  func testLayoutsContainAgentKeys() throws {
    let layouts: [KBLayout] = [.iPhone(lang: "en-US"), .iPad_9_7(lang: "en-US"),
                               .iPad_10_5(lang: "en-US"), .iPad_11(lang: "en-US"),
                               .iPad_12_9(lang: "en-US"), .iPad_12_9(lang: "ja-JP")]
    for layout in layouts {
      let ids = layout.middle.map(\.id)
      XCTAssertEqual(ids.filter { $0.contains("shiftTab") }.count, 1)
      XCTAssertEqual(ids.filter { $0.contains("tmuxPrefix") }.count, 1)
    }
    for value in [KBKeyValue.shiftTab, .tmuxPrefix] {
      let data = try JSONEncoder().encode(value)
      XCTAssertEqual(try JSONDecoder().decode(KBKeyValue.self, from: data), value)
    }
  }
}

// MARK: - 入力欄で書いて送る（コンポーザ）

final class MTComposerTests: XCTestCase {
  func testNormalizeTrimsOuterBlankLinesAndKeepsInner() {
    XCTAssertEqual(MTComposer.normalize("\n  \nこんにちは\r\n\r\n  字下げ  \n\n"), "こんにちは\n\n  字下げ")
    XCTAssertEqual(MTComposer.normalize(" \n\t\n"), "")
    XCTAssertEqual(MTComposer.normalize("a\rb"), "a\nb")
  }

  func testSendPastesAndPressesEnter() {
    let plan = MTComposer.plan(text: "1 行目\n2 行目\n", action: .send, isHeld: false,
                               guardActive: false, isDangerous: { _ in true })
    XCTAssertEqual(plan, .paste("1 行目\n2 行目", pressEnter: true, heldBack: false))
  }

  func testInsertNeverPressesEnter() {
    let plan = MTComposer.plan(text: "ls -la", action: .insert, isHeld: true,
                               guardActive: true, isDangerous: { _ in true })
    XCTAssertEqual(plan, .paste("ls -la", pressEnter: false, heldBack: false))
  }

  func testHeldSendGoesToDraftsLineByLine() {
    let plan = MTComposer.plan(text: "echo a\n\n  echo b  ", action: .send, isHeld: true,
                               guardActive: false, isDangerous: { _ in false })
    XCTAssertEqual(plan, .draft(["echo a", "echo b"]))
  }

  func testDangerousLineHoldsBackEnterOnlyWhenGuarded() {
    let danger: (String) -> Bool = { $0.contains("rm -rf") }
    XCTAssertEqual(
      MTComposer.plan(text: "cd /tmp\nrm -rf x", action: .send, isHeld: false,
                      guardActive: true, isDangerous: danger),
      .paste("cd /tmp\nrm -rf x", pressEnter: false, heldBack: true))
    XCTAssertEqual(
      MTComposer.plan(text: "cd /tmp\nls", action: .send, isHeld: false,
                      guardActive: true, isDangerous: danger),
      .paste("cd /tmp\nls", pressEnter: true, heldBack: false))
  }

  func testEmptyDoesNothing() {
    XCTAssertEqual(MTComposer.plan(text: " \n ", action: .send, isHeld: false, guardActive: false),
                   .nothing)
  }

  func testStoreKeepsTextPerSession() {
    let a = UUID(), b = UUID()
    MTComposerStore.shared.set("書きかけ", for: a)
    XCTAssertEqual(MTComposerStore.shared.text(for: a), "書きかけ")
    XCTAssertEqual(MTComposerStore.shared.text(for: b), "")
    MTComposerStore.shared.clear(for: a)
    XCTAssertEqual(MTComposerStore.shared.text(for: a), "")
  }
}
