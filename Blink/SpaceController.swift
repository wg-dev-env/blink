//////////////////////////////////////////////////////////////////////////////////
//
// B L I N K
//
// Copyright (C) 2016-2019 Blink Mobile Shell Project
//
// This file is part of Blink.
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
// In addition, Blink is also subject to certain additional terms under
// GNU GPL version 3 section 7.
//
// You should have received a copy of these additional terms immediately
// following the terms and conditions of the GNU General Public License
// which accompanied the Blink Source Code. If not, see
// <http://www.github.com/blinksh/blink>.
//
////////////////////////////////////////////////////////////////////////////////
@objc protocol CommandsHUDViewDelegate: NSObjectProtocol {
  func currentTerm() -> TermController?
  func spaceController() -> SpaceController?
}


import BlinkConfig
import Combine
import MBProgressHUD
import SwiftUI


// MARK: UIViewController
class SpaceController: UIViewController {
  
  struct UIState: UserActivityCodable {
    var keys: [UUID] = []
    var currentKey: UUID? = nil
    var bgColor: CodableColor? = nil
    
    static var activityType: String { "space.ctrl.ui.state" }
  }

  final private lazy var _viewportsController = UIPageViewController(
    transitionStyle: .scroll,
    navigationOrientation: .horizontal
  )
  
  var sceneRole: UISceneSession.Role = UISceneSession.Role.windowApplication
  
  private var _viewportsKeys = [UUID]()
  private var _currentKey: UUID? = nil
  
  private var _hud: MBProgressHUD? = nil
  
  private var _overlay = UIView()
  private var _spaceControllerAnimating: Bool = false
  /// アニメーション中に要求された切替先（last-wins で完了後に 1 件だけ適用する）
  private var _pendingMoveKey: UUID? = nil

  /// アニメーション中に飛んできた「次に表示するビューポート」。最後の 1 件だけ保持する。
  /// 表示対象は常に `_currentKey`（モデル側は呼び出し時に更新済み）なので、途中の要求を
  /// 捨てても最終状態は正しい。捨てる要求の completion は必ず呼び、呼び出し元を止めない。
  private struct _PendingViewport {
    let term: TermController
    let direction: UIPageViewController.NavigationDirection
    let animated: Bool
    let completion: ((Bool) -> Void)?
  }
  private var _pendingViewport: _PendingViewport? = nil
  /// 表示要求 1 回ぶんの世代。UIKit の completion と保険のタイムアウトのうち、
  /// 先に来た方だけが後始末を行うための札（`_finishPresentViewport`）。
  private var _viewportGeneration: Int = 0
  /// 指でのスワイプによるページ遷移の最中か（`willTransitionTo` 〜 `didFinishAnimating`）。
  ///
  /// スワイプ中・指を離したあとの減速中に `setViewControllers` を呼ぶと、UIPageViewController
  /// の内部（`_UIQueuingScrollView`）が "Duplicate states in queue" の例外で落ちる
  /// （シミュレータで、スワイプしながらタブをタップして再現）。ボタンでの切替は
  /// `_spaceControllerAnimating` で直列化していたが、スワイプは UIKit が自分で始めるので
  /// その旗が立たず、守りの外にあった。スワイプ中も「表示が動いている最中」として扱い、
  /// 要求は保留して終わってから 1 件だけ適用する。
  private var _mtSwipeActive: Bool = false
  /// スワイプ 1 回ぶんの世代。保険のタイムアウトが古いスワイプを片付けないための札
  private var _mtSwipeGeneration: Int = 0
  /// 表示（ページ）が動いている最中か。ボタンでの切替のアニメーション中か、スワイプ中。
  /// 指を置いた直後は `willTransitionTo` がまだ来ていないことがあるので、ページの
  /// スクロールビュー自体の状態（指が触れている・動いている・減速中）も見る
  private var _viewportBusy: Bool {
    if _spaceControllerAnimating || _mtSwipeActive { return true }
    guard let scroll = _mtPageScrollView else { return false }
    return scroll.isTracking || scroll.isDragging || scroll.isDecelerating
  }
  /// UIPageViewController(.scroll) が内部に持つスクロールビュー
  private var _mtPageScrollView: UIScrollView? {
    _viewportsController.view.subviews.lazy.compactMap { $0 as? UIScrollView }.first
  }
  /// 保留した表示要求を、表示が落ち着いたら適用するための見張り
  private var _mtDrainTimer: Timer? = nil

  /// 表示が動いている最中に保留した要求を、落ち着き次第 1 件適用する。
  ///
  /// アニメーションの完了・スワイプの完了の通知でも適用するが、通知が来ない形で
  /// 塞がっていた場合（指を置いただけで離した、など）に保留が残り続けるのを防ぐ。
  private func _mtDrainPendingWhenIdle() {
    guard _mtDrainTimer == nil else { return }
    _mtDrainTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] timer in
      guard let self else { timer.invalidate(); return }
      if self._pendingViewport == nil && self._pendingMoveKey == nil {
        timer.invalidate(); self._mtDrainTimer = nil
        return
      }
      guard !self._viewportBusy else { return }
      timer.invalidate(); self._mtDrainTimer = nil
      self._applyPendingViewportIfNeeded(animated: true)
    }
  }
  var stuckKeyCode: KeyCode? = nil
  
  private var _snippetsVC: SnippetsViewController? = nil
  private var _blinkMenu: BlinkMenu? = nil
  private var _bottomTapAreaView = UIView()

  // Snips Input Mode tracking
  private var _isSnipsInputModeActive: Bool = false {
    didSet {
      guard _isSnipsInputModeActive != oldValue else { return }
      _configureCapabilitiesForSnipsInputMode(_isSnipsInputModeActive)
    }
  }

  var isSnipsInputModeActive: Bool {
    _isSnipsInputModeActive
  }

  // Capability flags - independent state that controls what's allowed
  private var canTerminalBecomeFirstResponder: Bool = true {
    didSet {
      guard canTerminalBecomeFirstResponder != oldValue else { return }
      currentTerm()?.shouldBlockFirstResponder = !canTerminalBecomeFirstResponder
    }
  }

  private var canDisplayHUD: Bool = true {
    didSet {
      guard canDisplayHUD != oldValue else { return }
      if !canDisplayHUD {
        _hud?.hide(animated: false)
      }
    }
  }

  private var canSwitchPages: Bool = true {
    didSet {
      guard canSwitchPages != oldValue else { return }
      _setPageViewControllerScrollEnabled(canSwitchPages)
    }
  }

  // Configure capabilities based on input mode
  private func _configureCapabilitiesForSnipsInputMode(_ active: Bool) {
    canTerminalBecomeFirstResponder = !active
    canDisplayHUD = !active
    canSwitchPages = !active
  }

  private func _setPageViewControllerScrollEnabled(_ enabled: Bool) {
    // Find and enable/disable scroll gesture recognizers
    for view in _viewportsController.view.subviews {
      if let scrollView = view as? UIScrollView {
        scrollView.isScrollEnabled = enabled
      }
    }
  }
  
  var safeFrame: CGRect {
    _overlay.frame
  }
  
  public override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    
    guard let window = view.window
    else {
      return
    }
    
    _snippetsVC?.view.frame = _overlay.frame
    
    if let menu = _blinkMenu {
      let size = _overlay.frame.size;
      let menuSize = menu.layout(for: size)
      
      menu.frame = CGRect(
        x: size.width * 0.5 - menuSize.width * 0.5,
        y: _overlay.frame.size.height - menuSize.height - 20,
        width: menuSize.width,
        height: menuSize.height
      )
      self.view.bringSubviewToFront(menu)
    }
        
    FaceCamManager.update(in: self)
    PipFaceCamManager.update(in: self)
   
    DispatchQueue.main.async {
      self.forEachActive { t in
        if t.viewIsLoaded && t.view?.superview == nil {
          _ = t.removeFromContainer()
        }
      }
    }
    let windowBounds = window.bounds
    let height: CGFloat = 22
    _bottomTapAreaView.frame = CGRect(x: windowBounds.width * 0.5 - 250, y: windowBounds.height - height, width: 250 * 2, height: height)
//    _bottomTapAreaView.backgroundColor = UIColor.red
    self.view.bringSubviewToFront(_bottomTapAreaView);
    
  }
  
  private func forEachActive(block:(TermController) -> ()) {
    for key in _viewportsKeys {
      if let ctrl: TermController = SessionRegistry.shared.sessionFromIndexWith(key: key) {
        block(ctrl)
      }
    }
  }
  
  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    
    #if targetEnvironment(macCatalyst)
    guard let appBundleUrl = Bundle.main.builtInPlugInsURL else {
      return
    }
    
    let helperBundleUrl = appBundleUrl.appendingPathComponent("AppKitBridge.bundle")
    
    guard let bundle = Bundle(url: helperBundleUrl) else {
      return
    }
    
    bundle.load()
    
    guard let object = NSClassFromString("AppBridge") as? NSObjectProtocol else {
      return
    }
    
    let selector = NSSelectorFromString("tuneStyle")
    object.perform(selector)
    #endif
  }
  
  private func setupOverlayConstraints() {
    // Overlay positioning to wrap safe areas and keyboard.
    let keyboardGuide = view.keyboardLayoutGuide
    
    _overlay.translatesAutoresizingMaskIntoConstraints = false

    NSLayoutConstraint.activate([
      _overlay.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      _overlay.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
      _overlay.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
      _overlay.bottomAnchor.constraint(equalTo: keyboardGuide.topAnchor)
    ])
  }
  
  deinit {
    NotificationCenter.default.removeObserver(self)
    // MoshTerm: 繰り返しタイマーを止める（ウィンドウを閉じても残らないように）
    _mtSnapshotTimer?.invalidate()
    _mtShieldTimer?.invalidate()
  }

  @objc private func _setupAppearance() {
    // MoshTerm: MTTheme 選択中はその外観モードと accent を優先する
    self.view.tintColor = MTThemeStore.shared.selectedTheme?.accent.uiColor ?? .cyan
    if let style = MTThemeStore.shared.overrideInterfaceStyle {
      overrideUserInterfaceStyle = style
      return
    }
    switch BLKDefaults.keyboardStyle() {
    case .light:
      overrideUserInterfaceStyle = .light
    case .dark:
      overrideUserInterfaceStyle = .dark
    default:
      overrideUserInterfaceStyle = .unspecified
    }
  }
  
  public override func viewDidLoad() {
    super.viewDidLoad()
    
    _setupAppearance()
    
    view.isOpaque = true
    
    _viewportsController.view.isOpaque = true
    _viewportsController.dataSource = self
    _viewportsController.delegate = self
    
    
    addChild(_viewportsController)
    
    if let v = _viewportsController.view {
      v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      v.layoutMargins = .zero
      v.frame = view.bounds
      view.addSubview(v)
    }
    
    _viewportsController.didMove(toParent: self)
    
    _overlay.isUserInteractionEnabled = false
    view.addSubview(_overlay)
    
    _registerForNotifications()

    setupOverlayConstraints()

    _setupMTTabBar()

    // 起動時に表へ出すタブは、隠していないものから選ぶ。隠したセッションを見ている
    // 最中にアプリが終わると、復元された _currentKey が隠したセッションを指しており、
    // そのまま開くと Face ID を通さずに表示してしまう
    let restoredKey = _currentKey.flatMap {
      _viewportsKeys.contains($0) && !_mtIsHidden($0) ? $0 : nil
    } ?? _viewportsKeys.first { !_mtIsHidden($0) }

    if _viewportsKeys.isEmpty {
      _newShellAction(animated: false)
    } else if restoredKey == nil {
      // 残っているのが全部隠したセッション。どれも出さず、新しいシェルを開く
      _currentKey = nil
      _newShellAction(animated: false)
    } else if let key = restoredKey {
      // 復元した _currentKey がタブ一覧に無いことがある（保存と復元の食い違い）。
      // そのまま進むと子 VC が入らず、空白のまま切替もできない画面になるので、
      // 見えている先頭のタブへ倒す（上の restoredKey の選び方）
      _currentKey = key
      let term: TermController = SessionRegistry.shared[key]
      term.delegate = self
      // term.layoutProvider = self
      term.bgColor = view.backgroundColor ?? .black
      _viewportsController.setViewControllers([term], direction: .forward, animated: false)
      _mtTabBarUpdate()
    }
        
    self.view.addSubview(_bottomTapAreaView)
    
    let doubleTap = UITapGestureRecognizer(target: self, action: #selector(toggleQuickActionsAction))
    doubleTap.numberOfTapsRequired = 2
    doubleTap.numberOfTouchesRequired = 1
    _bottomTapAreaView.addGestureRecognizer(doubleTap)
    
    NotificationCenter.default.addObserver(self, selector: #selector(_geoTrackStateChanged), name: NSNotification.Name.BLGeoTrackStateChange, object: nil)
    
//    view.addSubview(_faceCam)
//    addChild(_faceCam.controller)
    DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { self.alertSubscriptionGroupViolation() }
  }
  
  func alertSubscriptionGroupViolation() {
    // NOTE: Added just in case, as I have seen in RevCat some users ending up in both groups (bc
    // things can still be selected outside the App).
    let msg = """
You may be in two different subscription groups and hence, you may end up overpaying for Blink.
Please go to your subscriptions and cancel one of them!
"""
    
    if EntitlementsManager.shared.groupsCheckViolation() {
      let ctrl = UIAlertController(title: "Important!", message: msg, preferredStyle: .alert)
      ctrl.addAction(UIAlertAction(title: "Ok", style: .default))
      self.present(ctrl, animated: true)
    }
  }
  
  func showAlert(msg: String) {
    let ctrl = UIAlertController(title: "Error", message: msg, preferredStyle: .alert)
    ctrl.addAction(UIAlertAction(title: "Ok", style: .default))
    self.present(ctrl, animated: true)
  }
  
  func _registerForNotifications() {
    let nc = NotificationCenter.default
    
    nc.addObserver(self,
                   selector: #selector(_didBecomeKeyWindow),
                   name: UIWindow.didBecomeKeyNotification,
                   object: nil)
    
    nc.addObserver(self, selector:#selector(_didBecomeKeyWindow), name: UIApplication.didBecomeActiveNotification, object: nil)
    
    nc.addObserver(self, selector: #selector(_setupAppearance),
                   name: NSNotification.Name(rawValue: BKAppearanceChanged),
                   object: nil)
    
    nc.addObserver(self, selector: #selector(_UISceneDidEnterBackgroundNotification(_:)),
                   name: UIScene.didEnterBackgroundNotification, object: nil)
    
    nc.addObserver(self, selector: #selector(_UISceneWillEnterForegroundNotification(_:)),
                   name: UIScene.willEnterForegroundNotification, object: nil)

  }
                   
  @objc func _UISceneDidEnterBackgroundNotification(_ n: Notification) {
    guard let scene = n.object as? UIWindowScene,
          view.window?.windowScene === scene
    else {
      return
    }
    
    let currentTerm = currentTerm()
    
    forEachActive { ctrl in
      if ctrl.viewIsLoaded && ctrl !== currentTerm {
        _ = ctrl.removeFromContainer()
      }
    }
  }
  
  @objc func _UISceneWillEnterForegroundNotification(_ n: Notification) {
    guard let scene = n.object as? UIWindowScene
    else {
      return
    }
    
    #if targetEnvironment(macCatalyst)
    
    if scene.session.persistentIdentifier.hasPrefix("NSMenuBarScene") {
      KBTracker.shared.input?.reportStateWithSelection()
      return
    }
    
    #endif
    
    if scene.session.role == .windowExternalDisplayNonInteractive,
      let sharedWindow = ShadowWindow.shared,
       sharedWindow === view.window,
       let ctrl = sharedWindow.spaceController.currentTerm() {
      
      ctrl.resumeIfNeeded()
    }
    
    guard view.window?.windowScene === scene
    else {
      return
    }
    
    forEachActive { ctrl in
      if ctrl.viewIsLoaded {
        ctrl.placeToContainer()
      }
    }
   
    currentTerm()?.resumeIfNeeded()
   
    #if targetEnvironment(macCatalyst)
    #else
    if view.window === KBTracker.shared.input?.window {
      KBTracker.shared.input?.reportStateWithSelection()
    }
    #endif
  }
    
  @objc func _didBecomeKeyWindow() {
    guard
      presentedViewController == nil,
      let window = view.window,
      window.isKeyWindow
    else {
      currentDevice?.blur()
      return
    }
    
    _focusOnShell()
  }
  
  /// - Parameter display: true なら生成直後に `setViewControllers` で前面表示する（既定）。
  ///   false のときは `_viewportsKeys` の末尾に足して登録だけ行い、表示は呼び出し側に委ねる。
  ///   「すべて開く」で多数のセッションを一括生成するとき、各生成で `setViewControllers` を
  ///   連打すると UIPageViewController が内部不整合でクラッシュするため、背後で作って
  ///   最後に 1 回だけ表示する用途に使う（セッションの接続は表示されるまで遅延される）。
  func _createTerminal(
    userActivity: NSUserActivity?,
    animated: Bool,
    sessionPayload: TermSessionPayload,
    display: Bool = true,
    /// 接続先ホスト。安全機能・額縁・タブ名が参照する（07 #02/#03/#04）
    alias: String? = nil,
    /// このセッションに割り当てた tmux セッション名（次の接続の衝突判定に使う）
    tmuxName: String? = nil,
    /// 接続コマンド。復元時に何も残っていなければこれでつなぎ直す（MTHostContext）
    connectCommand: String? = nil,
    completion: ((Bool) -> Void)? = nil)
  {
    let term = TermController(sceneRole: sceneRole, sessionPayload: sessionPayload)
    term.delegate = self
    //term.layoutProvider = self
    term.userActivity = userActivity
    term.bgColor = view.backgroundColor ?? .black

    if !display {
      // 背後生成：順序を保つため末尾に足す（現在位置の隣には割り込ませない）
      _viewportsKeys.insert(term.meta.key, at: _viewportsKeys.count)
    } else if let currentKey = _currentKey,
      let idx = _viewportsKeys.firstIndex(of: currentKey)?.advanced(by: 1) {
      _viewportsKeys.insert(term.meta.key, at: idx)
    } else {
      _viewportsKeys.insert(term.meta.key, at: _viewportsKeys.count)
    }
    
    SessionRegistry.shared.track(session: term)

    // MoshTerm: 接続先 alias と tmux セッション名をこのセッションに紐付ける。
    // 以前はインスタンス変数（_mtPendingAlias / _mtPendingTmuxName）で受け渡していたが、
    // 生成前に立てて生成後に消す作りのため、別経路が割り込むと取り違えや消え残りが起きた。
    if let alias {
      MTHostContext.shared.bind(alias: alias, to: term.meta.key)
      // 接続先が分かっているコマンドだけ残す（任意のコマンドを復元時に再実行しない）
      if let connectCommand {
        MTHostContext.shared.bind(connectCommand: connectCommand, to: term.meta.key)
      }
    }
    if let tmuxName {
      MTTmuxSession.shared.store(tmuxName, for: term.meta.key)
      // このホストの「最後に使ったセッション」。次にホストをタップしたらここへ戻る
      if let alias {
        MTTmuxSession.shared.noteLastName(tmuxName, forAlias: alias)
      }
    }

    guard display else {
      // 背後生成：前面表示はしない。接続は表示時（deviceIsReady）まで遅延される。
      completion?(true)
      return
    }

    _currentKey = term.meta.key

    _presentViewport(term, direction: .forward, animated: animated) { [weak self] didComplete in
      // 同上。タブ切替のアニメーション中に作った新規タブは表示が保留され、その間に
      // 切替の完了処理が `_currentKey` を上書きする。表示が終わった時点で書き直す
      // （後から来た要求に押し出されて表示されなかった場合は書かない）
      if let self, self._viewportsKeys.contains(term.meta.key), self._mtIsShowing(term) {
        self._currentKey = term.meta.key
      }
      self?._displayHUD()
      self?._attachInputToCurrentTerm()
      completion?(didComplete)
    }
  }
  
  /// 「隠す」にしているセッションか。隠したセッションへ入れるのは、Face ID を通す
  /// セッション一覧からだけ。スワイプ・⌘数字・次/前のタブ・タブを閉じたあとの繰り上げ・
  /// 起動時の復元では表に出さない
  private func _mtIsHidden(_ key: UUID) -> Bool {
    MTSessionsStore.shared.hiddenKeys.contains(key)
  }

  /// `idx` から `step`（±1）の向きへ進んで、最初に見つかる「隠していない」タブの位置。
  /// `idx` 自身も候補に含める。無ければ nil
  private func _mtVisibleIndex(from idx: Int, step: Int) -> Int? {
    var i = idx
    while _viewportsKeys.indices.contains(i) {
      if !_mtIsHidden(_viewportsKeys[i]) { return i }
      i += step
    }
    return nil
  }

  /// ページとして今表示しているのがこのタブか
  private func _mtIsShowing(_ term: TermController) -> Bool {
    (_viewportsController.viewControllers?.first as? TermController)?.meta.key == term.meta.key
  }

  func _closeCurrentSpace() {
    currentTerm()?.terminate()
    _removeCurrentSpace()
  }
  
  /// - Parameter discard: このセッションを捨てるなら true（既定）。別ウィンドウへ移すときは
  ///   false を渡す。セッションは生き続けるので、registry から外すことも、接続先・tmux 名・
  ///   付けた名前・履歴を消すこともしてはいけない（移った先で名無しの別物になってしまう）。
  private func _removeCurrentSpace(attachInput: Bool = true, discard: Bool = true) {
    guard
      let currentKey = _currentKey,
      let idx = _viewportsKeys.firstIndex(of: currentKey)
    else {
      return
    }
    currentTerm()?.delegate = nil
    if discard {
      SessionRegistry.shared.remove(forKey: currentKey)
      MTSessionPurge.purge(currentKey)
    }
    _viewportsKeys.remove(at: idx)
    _mtDropPending(for: currentKey)
    if _viewportsKeys.isEmpty {
      _newShellAction(animated: false)
      return
    }

    let direction: UIPageViewController.NavigationDirection
    let term: TermController
    
    // 繰り上げ先は隠していないタブから選ぶ（右隣を優先、無ければ左へ）。隣が隠した
    // セッションだと、タブを閉じただけで Face ID を通さずに表へ出てしまう
    if let next = _mtVisibleIndex(from: idx, step: 1) {
      direction = .forward
      term = SessionRegistry.shared[_viewportsKeys[next]]
    } else if let prev = _mtVisibleIndex(from: idx - 1, step: -1) {
      direction = .reverse
      term = SessionRegistry.shared[_viewportsKeys[prev]]
    } else {
      // 残りが全部隠したセッション。どれも出さず、新しいシェルを開く
      _newShellAction(animated: false)
      return
    }
    // subscript は実体が無ければ生成する。生成されたばかりの TermController は
    // delegate が空で、exit（terminalHangup）もリサイズもこちらに届かない
    term.delegate = self
    term.bgColor = view.backgroundColor ?? .black
    
    self._currentKey = term.meta.key
    
    _presentViewport(term, direction: direction, animated: true) { [weak self] _ in
      // 繰り上がって表示されるタブを起こす。背景で全タブが suspend されたあと、前面復帰で
      // 起こされるのは表示中のタブだけなので、隣のタブは止まったまま出てくる。タブ切替と
      // スワイプは起こしているのに、この経路だけ抜けていて、画面が更新されず入力も
      // 効かなかった（同じタブを選び直しても早期 return で直らない）
      if let self, self._viewportsKeys.contains(term.meta.key) {
        term.resumeIfNeeded()
        // 表示が終わった時点でもう一度書く。この表示がタブ切替のアニメーション中に保留
        // されていた場合、先に終わった切替の完了処理が `_currentKey` を切替先で上書きして
        // いる。そのままだと画面はこのタブなのに、入力とタブの強調は別のタブへ行く。
        // 後から来た要求に押し出されて表示されなかった場合は書かない
        if self._mtIsShowing(term) {
          self._currentKey = term.meta.key
        }
      }
      self?._displayHUD()
      if attachInput {
        self?._attachInputToCurrentTerm()
      }
    }
  }
  
  @objc func _focusOnShell() {
    _attachInputToCurrentTerm()
  }
  
  
  private func _attachInputToCurrentTerm() {
    // Check capability flag instead of mode directly
    guard canTerminalBecomeFirstResponder else {
      return
    }
    // シーンが前面アクティブでない間は becomeFirstResponder を見送る（MoshTerm）。
    // _refocusCurrentTermSoon などの遅延ブロックがバックグラウンド化後に発火すると、
    // 非アクティブ状態のまま iPad のキーボード遷移（keyplane）が走り、UIKit 内部の
    // Auto Layout が NSException で落ちる（build 11 のクラッシュ記録で確認）。
    // ここで見送っても、アクティブ復帰時に SceneDelegate.sceneDidBecomeActive の
    // Focus Check が focusOnShellAction で拾い直すため、フォーカスは失われない。
    guard foregroundActive else {
      return
    }
    currentTerm()?.activateInput()
  }

  // MARK: - シートを閉じたら端末へフォーカスを戻す（MoshTerm：コピペ・入力の復活）
  //
  // MT のシート提示（設定・一覧・接続など）は _mtDismissKeyboardForSheet() で端末の
  // ファーストレスポンダを外すが、閉じたときに戻す口が無かった。そのため端末を 1 回
  // タップするまで長押しの編集メニューや ⌘V が効かなくなっていた（WKWebView 側の
  // 選択ジェスチャが focused を要求するため）。閉じ方 2 系統を両方拾って戻す：
  //  ・スワイプで閉じる → presentationControllerDidDismiss（下の delegate 拡張）
  //  ・プログラム/ボタンで閉じる → dismiss(animated:) の override
  // 連鎖提示（閉じた直後に別シートを出す）時は presentedViewController != nil で見送る。
  override func present(_ viewControllerToPresent: UIViewController, animated flag: Bool, completion: (() -> Void)? = nil) {
    if viewControllerToPresent.presentationController?.delegate == nil {
      viewControllerToPresent.presentationController?.delegate = self
    }
    super.present(viewControllerToPresent, animated: flag, completion: completion)
  }

  override func dismiss(animated flag: Bool, completion: (() -> Void)? = nil) {
    super.dismiss(animated: flag) { [weak self] in
      completion?()
      if self?.presentedViewController == nil {
        self?._refocusCurrentTermSoon()
      }
    }
  }

  /// シート（設定・接続・一覧など）を出す前にキーボードを確実に閉じる。
  /// resignInput だけでは端末のキーボードが残り、シート下部の行がキーボードに隠れて
  /// タップできない（＝「反応しない」）ことがあるため、ビュー階層全体の編集も終了させる。
  private func _mtDismissKeyboardForSheet() {
    // キーボードを持つ実体は SmarterTermInput（KBTracker.shared.input）。resignInput() は
    // ガードで効かないことがあるため、この実体を直接 resign し、ビュー階層の編集も終了させる。
    //
    // iPhone では resign だけでは不十分だった。シート表示中に端末デバイスが準備完了
    // （kbDeviceReady）になると TermController が自動で _becomeFirstResponder() を呼び、
    // せっかくシート内の TextField が取ったフォーカスを奪い返す。結果、ホスト追加画面の
    // Alias などに入力できない（タップ無反応）。Snips 入力モード用の shouldBlockFirstResponder
    // を立て、シートが閉じるまで端末入力のファーストレスポンダ化を禁止する（解除は dismiss 側）。
    currentTerm()?.shouldBlockFirstResponder = true
    currentTerm()?.resignInput()
    _ = KBTracker.shared.input?.resignFirstResponder()
    view.window?.endEditing(true)
  }

  /// シート（設定・接続・一覧など）を出す共通の口。
  ///
  /// 直前のシートが閉じ切っていないと `present` は UIKit に無音で捨てられる。その状態で
  /// `_mtDismissKeyboardForSheet()` だけ済ませていると、ブロックを降ろす契機（dismiss）が
  /// 来ないため端末に打てないまま取り残される。出せると確定してからブロックする。
  private func _mtPresentSheet(_ vc: UIViewController) {
    guard presentedViewController == nil else {
      // 閉じ切っていなければ閉じてから出し直す（1 回だけ。それでも駄目なら黙らず知らせる）
      dismiss(animated: true) { [weak self] in
        guard let self else { return }
        guard self.presentedViewController == nil else {
          self._mtToast("前の画面が閉じ切っていません。もう一度どうぞ")
          return
        }
        self._mtDismissKeyboardForSheet()
        self.present(vc, animated: true)
      }
      return
    }
    _mtDismissKeyboardForSheet()
    present(vc, animated: true)
  }

  /// シートのために立てた入力ブロックを、このウィンドウのセッションすべてから降ろす。
  ///
  /// `_mtDismissKeyboardForSheet()` は「そのときのカレント」に立てるが、降ろすのは
  /// シートが閉じたあとの「そのときのカレント」。間にタブが変わると相手が食い違い、
  /// 旧タブだけブロックが立ったまま残って、戻るとキーボードもペーストも効かなくなる
  /// （接続シートから新しいタブを開くと必ずこうなる）。立てた相手を覚えるのではなく、
  /// 全タブから降ろして取り残しを無くす。生成しない取得を使う（subscript は実体化する）。
  private func _mtClearSheetInputBlock() {
    for key in _viewportsKeys {
      let term: TermController? = SessionRegistry.shared.sessionFromIndexWith(key: key)
      term?.shouldBlockFirstResponder = false
    }
    // Snips 入力モード中は、現在のタブだけブロックを戻す（こちらは別の責務）
    if !canTerminalBecomeFirstResponder {
      currentTerm()?.shouldBlockFirstResponder = true
    }
  }

  /// タブ切替直後に端末がファーストレスポンダに復帰しない問題への対策（MoshTerm）。
  /// タブ（SwiftUI ボタン）のタップ処理と端末の becomeFirstResponder が競合し、Mosh のように
  /// 復帰が重いセッションでは定着タイミングを逃すことがある（ローカルや画面タップは競合なく成功する）。
  /// 切替直後に加えて、ビューが定着したあと（次のラン・短い遅延）にも現在の端末へフォーカスし直す。
  /// 対象は常に currentTerm なので、途中でタブが変わっても誤って別端末を握ることはない。
  private func _refocusCurrentTermSoon() {
    // シート表示中に立てたブロック（_mtDismissKeyboardForSheet）を解除する。
    // ここで戻さないと直後の _attachInputToCurrentTerm がフォーカスを取れない。
    // この関数はシートが完全に閉じた時（presentedViewController == nil）だけ呼ばれるため、
    // 連鎖提示の途中で誤って解除されることはない。
    // カレントだけでなく全タブから降ろす（立てた相手と降ろす相手の食い違い対策）。
    _mtClearSheetInputBlock()
    _attachInputToCurrentTerm()
    DispatchQueue.main.async { [weak self] in self?._attachInputToCurrentTerm() }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
      self?._attachInputToCurrentTerm()
    }
  }
  
  var currentDevice: TermDevice? {
    currentTerm()?.termDevice
  }
  
  // MARK: - MoshTerm タブバー（S3）・サイドバー（S9）

  private var _mtTabBar: MTTabBarHost? = nil
  private var _mtTabBarLeading: NSLayoutConstraint? = nil
  // 第3段（常時オーバーレイの遅延生成）: 以下 4 つの表示専用オーバーレイは
  // 起動時には生成せず、機能が初めて発火した瞬間（カード表示・長押し・スクラブ・終了案内）に
  // 初回だけ生成する。普段使い（未発火）ではビュー階層に足さず、タッチ層を軽く保つ。
  private var _mtRingHost: UIViewController? = nil
  private var _mtRingCancellable: AnyCancellable? = nil
  private var _mtScrubHost: UIViewController? = nil
  private var _mtScrubCancellable: AnyCancellable? = nil
  private var _mtStateCancellable: AnyCancellable? = nil
  private var _mtHiddenCancellable: AnyCancellable? = nil
  private var _mtSnapshotTimer: Timer? = nil
  private var _mtShieldTimer: Timer? = nil
  private var _mtShieldCancellable: AnyCancellable? = nil
  private var _mtShieldEnabledCancellable: AnyCancellable? = nil
  private var _mtRevealTap: UITapGestureRecognizer? = nil
  private var _mtEndCancellable: AnyCancellable? = nil
  private var _mtEndHost: UIViewController? = nil
  // 圏外ドラフトのカード。表示専用（ドラフトがある時だけタッチを受ける）
  private var _mtDraftCancellable: AnyCancellable? = nil
  private var _mtDraftHost: UIViewController? = nil
  // アプリ内かな漢字変換の候補バー（S24）。表示専用
  private var _mtKanaCancellable: AnyCancellable? = nil
  private var _mtKanaHost: UIViewController? = nil
  /// 入力モードピル（常設・タッチを受ける）
  private var _mtPillHost: UIViewController? = nil
  private var _mtSidebarHost: UIViewController? = nil
  private var _mtSidebarLeading: NSLayoutConstraint? = nil
  private var _mtSidebarVisible = false

  /// iPad / Mac はサイドバーを使う（06 §7。共通実装）
  private var _mtSupportsSidebar: Bool {
    #if targetEnvironment(macCatalyst)
    return true
    #else
    return UIDevice.current.userInterfaceIdiom == .pad
    #endif
  }

  /// MT の「表示専用オーバーレイ」を安全に追加する共通経路（再発防止 A）。
  ///
  /// ここを通す限り、次の 2 つが構造的に保証される:
  ///  - `isUserInteractionEnabled = false` を既定にする（下のタブバー・端末へタッチを通す）
  ///  - `belowTabBar = true` でタブバー領域（上端 + `MTTabBarHost.height`）に重ねない
  ///    → タブバーの ＋・一覧・設定のタップを塞がない
  ///
  /// 個別に `addSubview` + 制約を手書きすると、どれか 1 つで「false 指定漏れ」や
  /// 「タブバー被り」が起きる（実際に draftHost で発生した）。追加は必ずこの経路に寄せる。
  /// タッチを受けたいオーバーレイは、返り値のビューで必要なときだけ true にする。
  @discardableResult
  private func _mtAddOverlay(_ vc: UIViewController,
                             into container: UIView,
                             belowTabBar: Bool = true,
                             bottom: NSLayoutYAxisAnchor) -> UIView {
    addChild(vc)
    let v: UIView = vc.view
    v.backgroundColor = .clear
    // 既定は非インタラクティブ。タッチを受けたいものだけ呼び出し側で true にする
    v.isUserInteractionEnabled = false
    v.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(v)
    // container が self.view のときはセーフエリア基準、それ以外は container の上端基準
    let top = (container === view) ? view.safeAreaLayoutGuide.topAnchor : container.topAnchor
    NSLayoutConstraint.activate([
      v.topAnchor.constraint(equalTo: top, constant: belowTabBar ? MTTabBarHost.height : 0),
      v.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      v.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      v.bottomAnchor.constraint(equalTo: bottom),
    ])
    vc.didMove(toParent: self)
    return v
  }

  /// 入力モードピルを右下に置く。タッチを受ける唯一の常設オーバーレイなので、
  /// 上端・左端を張らず、ピルの内容サイズ分だけを覆う。
  /// 下端はキーボード上端に合わせる（`_overlay` と同じ基準）
  private func _mtSetupInputModePill() {
    let host = UIHostingController(rootView: MTInputModePill())
    addChild(host)
    let v: UIView = host.view
    v.backgroundColor = .clear
    v.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(v)
    NSLayoutConstraint.activate([
      // ピルは押せる範囲を見た目の外側へ hitSlop 分広げているので、その分だけ外へ寄せて
      // 見た目の位置（右 12pt・下 8pt）を保つ
      v.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor,
                                  constant: -12 + MTInputModePill.hitSlop),
      v.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor,
                                constant: -8 + MTInputModePill.hitSlop),
    ])
    host.didMove(toParent: self)
    _mtPillHost = host
  }

  private func _setupMTTabBar() {
    // 通常のアプリウィンドウにだけ出す（外部ディスプレイ等には出さない）
    guard sceneRole == .windowApplication else { return }

    let host = MTTabBarHost(
      onSelect: { [weak self] key in self?._moveToShell(key: key) },
      onNew: { [weak self] in self?._mtShowConnectSheet() },
      onList: { [weak self] in self?._mtShowSessionsList() },
      onRename: { [weak self] key in self?._mtRenameSession(key) },
      onClose: { [weak self] key in self?._mtCloseSession(key) },
      onDelete: { [weak self] key in self?._mtDeleteSessionWithConfirm(key) },
      onReconnect: { [weak self] key in self?._mtReconnectTab(key) },
      onSettings: { [weak self] in self?._mtShowSettings() },
      onCommandBlocks: { [weak self] in self?._mtShowCommandBlocks() },
      onShieldNow: { [weak self] in self?._mtShieldNow() },
      onSFTP: { [weak self] in self?._mtShowSFTPForCurrent() },
      onDisconnect: { [weak self] in self?._mtCloseCurrentTab() },
      onCommandLibrary: { [weak self] in self?._mtShowCommandLibrary() },
      onShortcuts: { [weak self] in self?._mtShowShortcutsHelp() },
      onHistory: { [weak self] in self?._mtShowHistoryForCurrent() },
      onSendImage: { [weak self] in self?._mtSendImageForCurrent() },
      onComposer: { [weak self] in self?._mtShowComposerForCurrent() },
      // サイドバーがある iPad / Mac では歯車をサイドバー側に出すので、タブバーには出さない
      showSettings: !_mtSupportsSidebar,
      // サイドバーがある機種だけ、タブバー左端に開閉ボタンを出す（指だけで左メニューを隠せる）
      onToggleSidebar: _mtSupportsSidebar ? { [weak self] in self?._mtToggleSidebar() } : nil
    )
    addChild(host)
    host.view.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(host.view)
    let tabLeading = host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor)
    NSLayoutConstraint.activate([
      host.view.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      tabLeading,
      host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      host.view.heightAnchor.constraint(equalToConstant: MTTabBarHost.height),
    ])
    host.didMove(toParent: self)
    _mtTabBar = host
    _mtTabBarLeading = tabLeading
    // 端末ビューの上インセットに加算される（LayoutConstraintManager）。
    // ライフライン直下に数 pt の余白を足し、先頭行が帯の真下にきっちり収まるようにする。
    MTChrome.tabBarTopInset = MTTabBarHost.height + MTTabBarHost.contentTopGap

    if _mtSupportsSidebar {
      _setupMTSidebar(sharing: host.model)
    }

    // 状態バナー・トースト（表示専用、常にタッチを通す）
    let statusHost = UIHostingController(rootView: MTStatusOverlayView(model: host.model))
    _mtAddOverlay(statusHost, into: _overlay, bottom: _overlay.bottomAnchor)

    // 入力モードピル（06 §5.2、ターミナル右下）。
    // タップでかな漢字変換を切り替えるのでタッチを受ける必要がある。
    // `_overlay` は常にタッチを通すコンテナ（isUserInteractionEnabled = false）で、
    // 子に何を設定しても届かない。ここだけは view に直接足し、上下左右を張らずに
    // ピルの大きさ分だけを覆う（全画面を覆うと打鍵もタブ切り替えも奪う）
    _mtSetupInputModePill()

    // 回線状態の監視を開始（圏外・回線切替をセッション状態へ変換）
    MTConnectivityMonitor.shared.startIfNeeded()

    // テーマとターミナル配色の同期ずれを自己修復（新規セッションはここから正しい配色になる）
    MTThemeStore.shared.syncTerminalStyleIfNeeded()

    // 圏外ドラフトのカード（表示専用。カードが出ている時だけタッチを受ける）。
    // 第3段：生成はドラフトが初めて貯まったときに _mtActivateDraftOverlay が行う。
    // `$drafts` は willSet で流れる＝この時点の `MTDraftStore` はまだ更新前。
    // そのまま読むと「1 件目が溜まってもカードが出ない」「最後の 1 件を送った
    // 後もタッチを食い続ける」という 1 つずれが起きるので、確定後に読む。
    _mtDraftCancellable = MTDraftStore.shared.$drafts.sink { [weak self] _ in
      DispatchQueue.main.async { self?._mtApplyDraftInteractivity() }
    }

    // アプリ内かな漢字変換の候補バー（S24）。未確定がある間だけ表示する。
    // 第3段：生成は初めて未確定文字列が生まれたときに _mtActivateKanaOverlay が行う。
    // objectWillChange は更新前に流れるため、確定後（次の runloop）に読む。
    _mtKanaCancellable = MTKanaIME.shared.objectWillChange.sink { [weak self] _ in
      DispatchQueue.main.async {
        self?._mtActivateKanaOverlay(MTKanaIME.shared.barVisible)
      }
    }

    // 危険コマンドの長押しリング。確定中だけ全画面でタッチを受けるモーダル。
    // 第3段：生成は長押し判定が初めて走ったときに _mtActivateRingOverlay が行う。
    // こちらも willSet 中に呼ばれる。リングは全画面でタッチを受ける唯一の
    // オーバーレイで、初回生成時に SwiftUI が `pending == nil`（更新前）を
    // 読むと「中身が無いのにタッチだけ奪う透明な全画面」になり、打鍵もタブ
    // 切り替えも効かなくなる。確定後に生成・表示を切り替える。
    _mtRingCancellable = MTDangerGuard.shared.$pending.sink { [weak self] _ in
      DispatchQueue.main.async {
        self?._mtActivateRingOverlay(MTDangerGuard.shared.pending != nil)
      }
    }

    // スクラブ中の読み取り専用オーバーレイ（07 #01）。スクラブ中だけタッチを受ける。
    // 第3段：生成はスクラブが初めて始まったときに _mtActivateScrubOverlay が行う。
    _mtScrubCancellable = MTScreenHistory.shared.$scrubbing.sink { [weak self] _ in
      DispatchQueue.main.async {
        self?._mtActivateScrubOverlay(MTScreenHistory.shared.scrubbing != nil)
      }
    }

    // 画面スナップショットを定期的に撮る（07 #01）
    _mtSnapshotTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
      self?._mtTakeSnapshot(reason: "定期")
    }

    // 接続終了の案内（exit 後に固まって見える問題への対応）。
    // 第3段：生成は初めて exit 案内が出たときに _mtActivateEndOverlay が行う。
    // 案内の有無が変わったときも、タブを切り替えたときも、タッチ可否を再計算する
    _mtEndCancellable = MTSessionEndCenter.shared.$ended.sink { [weak self] _ in
      DispatchQueue.main.async { self?._mtApplyEndView() }
    }
    NotificationCenter.default.addObserver(
      self, selector: #selector(_mtRemoteSessionDidEnd(_:)),
      name: .MTRemoteSessionDidEnd, object: nil)

    // 覗き見防止（07 #08、既定OFF）。有効なときだけ、5秒ごとの無操作判定と
    // 「伏せている間のタップで戻す」ジェスチャを動かす。既定では何も足さない（タッチ層を軽くする）。
    _mtShieldCancellable = MTShieldCenter.shared.$shielded.sink { [weak self] _ in
      DispatchQueue.main.async { self?._mtApplyShield() }
    }
    _mtShieldEnabledCancellable = MTShieldCenter.shared.$enabled.sink { [weak self] _ in
      DispatchQueue.main.async { self?._mtApplyShieldActivation() }
    }
    // 回線が切れた・戻った・復元した瞬間も撮る
    _mtStateCancellable = MTSessionStateCenter.shared.$states
      .removeDuplicates { [weak self] old, new in
        guard let key = self?._currentKey else { return true }
        return old[key] == new[key]
      }
      .sink { [weak self] states in
        guard let self, let key = self._currentKey,
              let state = states[key] else { return }
        let reason: String
        switch state {
        case .held: reason = "回線断"
        case .reconnecting: reason = "回線切替"
        case .restored: reason = "復元"
        case .connected: return  // 復帰直後は中身が変わっていないので撮らない
        }
        self._mtTakeSnapshot(reason: reason)
      }

    // 「隠す」で表示中のタブが隠れたら、見えている別のタブへ移る。
    // 隠したタブはタブバーにもサイドバーにも出なくなるのに、画面にはそのまま残り、
    // _currentKey も隠したセッションを指し続ける（閉じることも名前を変えることも
    // できない状態になる）。隠す操作はタブバー・サイドバー・セッション一覧の
    // 3 か所がストアを直接触るため、呼び出し側ごとに面倒を見るのではなくここで受ける。
    _mtHiddenCancellable = MTSessionsStore.shared.$hiddenKeys
      .removeDuplicates()
      .sink { [weak self] hidden in
        guard let self, let key = self._currentKey else { return }
        guard hidden.contains(key) else {
          // 表示中でないタブを隠した・再表示した。UIPageViewController は前後のページを
          // 控えているので、隣を隠しても控えが残っていればスワイプで入れてしまう。
          // 表示中のタブを入れ直して控えを作り直す（見た目は変わらない）
          DispatchQueue.main.async { [weak self] in
            guard let self, let key = self._currentKey,
                  let current: TermController = SessionRegistry.shared.sessionFromIndexWith(key: key)
            else { return }
            self._presentViewport(current, direction: .forward, animated: false)
          }
          return
        }
        // @Published の発行中にストアを触り返さないよう、次のターンに回す
        DispatchQueue.main.async { [weak self] in
          guard let self, let key = self._currentKey,
                MTSessionsStore.shared.hiddenKeys.contains(key) else { return }
          guard let next = self._viewportsKeys.first(where: {
            $0 != key && !MTSessionsStore.shared.hiddenKeys.contains($0)
          }) else {
            // 移る先が無い＝全部隠れる。操作できる画面が無くなるので隠さない
            MTSessionsStore.shared.unhide(key)
            self._mtToast("最後の 1 つは隠せません")
            return
          }
          self._moveToShell(key: next)
        }
      }
  }

  /// Handoff で渡されたセッションを開く（07 #07）
  func mtOpenHandoff(_ payload: MTHandoff.Payload) {
    // alias は payload が持っているものを使う。コマンドから読み取らせると、
    // 復元コマンドの形によっては nil になって紐付けが消える
    _newShellAction(command: payload.command, animated: true, alias: payload.alias)
    if let title = payload.title, let key = _currentKey {
      MTSessionsStore.shared.setTitle(title, for: key)
      _mtTabBarUpdate()
    }
  }

  /// 今広告している Handoff の内容（alias|title）。同じなら作り直さない
  private var _mtHandoffSignature: String? = nil

  /// 今のセッションを他の端末へ広告する（07 #07）。
  /// _mtTabBarUpdate はキーボード開閉などでも呼ばれるため、内容が変わらなければ何もしない
  private func _mtUpdateHandoffActivity() {
    guard let key = _currentKey, let alias = MTHostContext.shared.alias(for: key) else {
      if _mtHandoffSignature != nil {
        userActivity?.invalidate()
        userActivity = nil
        _mtHandoffSignature = nil
      }
      return
    }
    let title = MTSessionsStore.shared.title(for: key) ?? alias
    let signature = "\(alias)|\(title)"
    guard signature != _mtHandoffSignature else { return }

    guard let activity = MTHandoff.makeActivity(alias: alias, title: title) else { return }
    userActivity?.invalidate()
    userActivity = activity
    activity.becomeCurrent()
    _mtHandoffSignature = signature
  }

  /// リモート接続が終わった（exit した）ときの案内を出す。
  /// どのセッションが終わったかは通知の sessionKey で判断する（現在タブとは限らない）
  @objc private func _mtRemoteSessionDidEnd(_ note: Notification) {
    let command = (note.userInfo?["command"] as? String) ?? ""
    let keyString = note.userInfo?["sessionKey"] as? String
    DispatchQueue.main.async {
      guard let keyString, let key = UUID(uuidString: keyString) else { return }
      // このウィンドウが持っているセッションのときだけ記録する（複数ウィンドウ対応）
      guard self._viewportsKeys.contains(key) else { return }
      // 再アタッチした Mosh の終了はコマンド行を持たずに届く。「もう一度つなぐ」に使う
      // コマンドは、接続時に残したもので補う（下の clear で消える前に読む）
      let command = command.isEmpty
        ? (MTHostContext.shared.connectCommand(for: key) ?? "") : command
      if !command.isEmpty {
        MTSessionEndCenter.shared.note(command: command, for: key)
      }

      // 64_MoshTerm: ローカルシェルに戻ったので、タブ名を接続先 alias から端末名
      // （iPhone 等）へ戻す。再接続コマンドは MTSessionEndCenter が別に保持するため
      // 「もう一度つなぐ」は壊れない。安全機能（額縁等）もローカルでは外れるのが正しい。
      // この通知は本当の exit 時のみ飛ぶ（Mosh detach/resume では飛ばない）ので誤消去しない。
      MTHostContext.shared.clear(for: key)
      // 残っているリモートのタイトルを消し、フォールバックで端末名を表示させる。
      let term: TermController = SessionRegistry.shared[key]
      term.title = nil
      self._mtTabBarUpdate()
    }
  }

  /// 終了案内のタッチ可否を、現在タブに案内が出ているかで決める。
  /// 第3段：案内が初めて出るときにオーバーレイを生成する。
  private func _mtApplyEndView() {
    let show = _currentKey.map { MTSessionEndCenter.shared.ended(for: $0) != nil } ?? false
    _mtActivateEndOverlay(show)
  }

  // MARK: - MoshTerm 第3段：常時オーバーレイの遅延生成
  //
  // 下の 4 つは「初めて必要になった瞬間」に 1 度だけ生成し、以後は保持したまま
  // isHidden / isUserInteractionEnabled の切り替えだけで出し入れする。
  // 起動直後や、機能が一度も発火しないセッションではビュー階層に足さない。

  /// 圏外ドラフトのカード（07 #02）を遅延生成する
  private func _mtActivateDraftOverlay(_ active: Bool) {
    if active && _mtDraftHost == nil {
      guard let model = _mtTabBar?.model else { return }
      let host = UIHostingController(rootView: MTDraftOverlayView(
        onSend: { [weak self] lines in self?._mtSendDraftLines(lines) },
        model: model))
      _mtAddOverlay(host, into: view, bottom: view.keyboardLayoutGuide.topAnchor)
      _mtDraftHost = host
    }
    _mtSetOverlay(_mtDraftHost, active: active)
  }

  /// アプリ内かな漢字変換の候補バー（S24）を遅延生成する。表示専用。
  /// キーボード上端にアンカーし、未確定文字列・候補がある間だけ出す。
  private func _mtActivateKanaOverlay(_ active: Bool) {
    if active && _mtKanaHost == nil {
      let host = UIHostingController(rootView: MTKanaCandidateBar())
      _mtAddOverlay(host, into: view, bottom: view.keyboardLayoutGuide.topAnchor)
      _mtKanaHost = host
    }
    _mtSetOverlay(_mtKanaHost, active: active)
    // 表示専用: 変換中も端末・タブバーへのタッチを常に通す（候補操作はキーボードで行う）
    _mtKanaHost?.view.isUserInteractionEnabled = false
  }

  /// 危険コマンドの長押しリング（07 #04）を遅延生成する。
  /// belowTabBar=false で全画面を覆うが、生成も表示も pending の間だけ。
  private func _mtActivateRingOverlay(_ active: Bool) {
    if active && _mtRingHost == nil {
      let host = UIHostingController(rootView: MTDangerRingView())
      _mtAddOverlay(host, into: view, belowTabBar: false, bottom: view.bottomAnchor)
      _mtRingHost = host
    }
    _mtSetOverlay(_mtRingHost, active: active)
  }

  /// スクラブ中の読み取り専用オーバーレイ（07 #01）を遅延生成する
  private func _mtActivateScrubOverlay(_ active: Bool) {
    if active && _mtScrubHost == nil {
      let host = UIHostingController(rootView: MTScrubOverlayView())
      _mtAddOverlay(host, into: view, bottom: view.keyboardLayoutGuide.topAnchor)
      _mtScrubHost = host
    }
    _mtSetOverlay(_mtScrubHost, active: active)
  }

  /// 接続終了の案内（exit 後に固まって見える問題への対応）を遅延生成する
  private func _mtActivateEndOverlay(_ active: Bool) {
    if active && _mtEndHost == nil {
      guard let model = _mtTabBar?.model else { return }
      let host = UIHostingController(rootView: MTSessionEndView(
        onReconnect: { [weak self] command in
          // 終わったタブを残さず、つなぎ直したタブに置き換える
          guard let self, let key = self._currentKey else { return }
          self._mtReconnectTab(key, command: command)
        },
        onNewConnection: { [weak self] in self?._mtShowConnectSheet() },
        onCloseTab: { [weak self] in self?._closeCurrentSpace() },
        model: model
      ))
      _mtAddOverlay(host, into: view, bottom: view.bottomAnchor)
      _mtEndHost = host
    }
    _mtSetOverlay(_mtEndHost, active: active)
  }

  /// 生成済みオーバーレイの表示・タッチ可否をまとめて切り替える（未生成なら何もしない）
  private func _mtSetOverlay(_ host: UIViewController?, active: Bool) {
    guard let v = host?.view else { return }
    v.isHidden = !active
    v.isUserInteractionEnabled = active
  }

  /// 覗き見防止の有効/無効に応じて、5秒タイマーとルートビューのタップジェスチャを付け外しする。
  /// 既定（無効）ではどちらも存在しないので、ルートビューに常時ジェスチャが乗らず、タッチ層が軽い。
  private func _mtApplyShieldActivation() {
    if MTShieldCenter.shared.enabled {
      if _mtShieldTimer == nil {
        _mtShieldTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
          guard let self else { return }
          MTShieldCenter.shared.checkIdle(currentKey: self._currentKey)
        }
      }
      if _mtRevealTap == nil {
        let tap = UITapGestureRecognizer(target: self, action: #selector(_mtRevealTapped))
        tap.delegate = self
        _mtRevealTap = tap
        view.addGestureRecognizer(tap)
      }
    } else {
      _mtShieldTimer?.invalidate()
      _mtShieldTimer = nil
      if let tap = _mtRevealTap {
        view.removeGestureRecognizer(tap)
        _mtRevealTap = nil
      }
    }
  }

  /// 伏せる・戻すを端末へ反映する（07 #08）
  private func _mtApplyShield() {
    guard let term = currentTerm(), let key = _currentKey else { return }
    let theme = MTThemeStore.shared.currentTheme
    if MTShieldCenter.shared.isShielded(key) {
      let message = MTShieldCenter.shared.requireAuth
        ? "伏せています · タップして Face ID で戻す"
        : "伏せています · タップで戻す"
      term.termView.setMTShield(
        message: message,
        background: theme.bg.uiColor,
        barColor: theme.raised.uiColor,
        textColor: theme.muted.uiColor)
      // 伏せている間は入力を受け付けない（不可視のまま打鍵が端末に届くのを防ぐ）
      KBTracker.shared.input?.reset()
      _ = KBTracker.shared.input?.resignFirstResponder()
    } else {
      term.termView.setMTShield(message: nil, background: nil, barColor: nil, textColor: nil)
      _attachInputToCurrentTerm()
    }
  }

  @objc private func _mtRevealTapped() {
    guard let key = _currentKey, MTShieldCenter.shared.isShielded(key) else { return }
    MTShieldCenter.shared.reveal(key)
  }

  /// 今すぐ伏せる（メニューから）
  private func _mtShieldNow() {
    guard let key = _currentKey else { return }
    MTShieldCenter.shared.shield(key)
  }

  /// 今の画面を撮ってセッションの履歴に積む（07 #01）
  private func _mtTakeSnapshot(reason: String) {
    guard let key = _currentKey, let term = currentTerm() else { return }
    term.termView.mtSnapshot { dict in
      guard let dict = dict as? [String: Any],
            let snapshot = MTScreenSnapshot(dictionary: dict, reason: reason) else { return }
      MTScreenHistory.shared.add(snapshot, for: key)
    }
  }

  /// コマンド履歴（07 #05）をシートで開く
  private func _mtShowCommandBlocks() {
    let vc = UIHostingController(rootView: MTCommandBlocksView(sessionKey: _currentKey))
    vc.overrideUserInterfaceStyle = MTThemeStore.shared.overrideInterfaceStyle ?? .unspecified
    vc.modalPresentationStyle = .pageSheet
    _mtPresentSheet(vc)
  }

  /// コマンドライブラリ（S19）をシートで開く。選択で現在セッションへ改行なし挿入。
  private func _mtShowCommandLibrary() {
    let vc = UIHostingController(rootView: MTCommandLibraryView(onInsert: { [weak self] command in
      self?.currentDevice?.receive(command)
    }))
    vc.overrideUserInterfaceStyle = MTThemeStore.shared.overrideInterfaceStyle ?? .unspecified
    vc.modalPresentationStyle = .pageSheet
    _mtPresentSheet(vc)
  }

  /// キーボードショートカット一覧（チートシート）をシートで開く（⌘/ または「…」メニュー）
  private func _mtShowShortcutsHelp() {
    // 二重提示を避ける（連打・メニューと⌘/の競合対策）
    if presentedViewController is UIHostingController<MTShortcutsView> { return }
    let vc = UIHostingController(rootView: MTShortcutsView())
    vc.overrideUserInterfaceStyle = MTThemeStore.shared.overrideInterfaceStyle ?? .unspecified
    vc.modalPresentationStyle = .pageSheet
    _mtPresentSheet(vc)
  }

  /// ドラフトの行をまとめて送る（復帰後）
  private func _mtSendDraftLines(_ lines: [String]) {
    guard let device = currentDevice else { return }
    for line in lines {
      device.write(line + "\r")
    }
  }

  /// 現在のセッションの接続先に応じて額縁を出す（07 #03）
  private func _mtApplyHostFrame() {
    guard let term = currentTerm() else { return }
    let alias = MTHostContext.shared.alias(for: _currentKey)
    let host = alias.flatMap { BKHosts.withHost($0) }
    let frame = MTSafety.frame(for: host)
    let theme = MTThemeStore.shared.currentTheme

    guard frame.style != .none, frame.style != .auto else {
      term.termView.setMTFrame(color: nil, width: 0, label: nil)
      return
    }

    let env = MTSafety.environment(for: host)
    let color: UIColor = frame.colorHex.flatMap { MTColor(hex: $0)?.uiColor }
      ?? (env == .production ? theme.warn.uiColor : theme.accent.uiColor)
    term.termView.setMTFrame(
      color: color,
      width: frame.style.width,
      label: MTSafety.frameLabel(forAlias: alias))
  }

  /// セッション一覧（06 §6.2）をシートで表示する
  private func _mtShowSessionsList() {
    let items = _viewportsKeys.enumerated().map { index, key -> MTTabItem in
      let number = index + 1
      if let custom = MTSessionsStore.shared.title(for: key) {
        return MTTabItem(key: key, title: custom, index: number)
      }
      if let alias = MTHostContext.shared.alias(for: key) {
        return MTTabItem(key: key, title: alias, index: number)
      }
      // SessionRegistry の subscript は「無ければ TermController を新規生成して登録する」。
      // タブバー更新は HUD 表示のたびに全キーを回るため、subscript を使うと毎回すべての
      // セッション（TermController + TermView + TermDevice）を実体化してしまい、
      // 多タブではメモリ逼迫（jetsam）やゴーストセッションの原因になる。
      // 名前を出すだけなので、生成しない取得を使う。
      let term: TermController? = SessionRegistry.shared.sessionFromIndexWith(key: key)
      let title = term?.title ?? ""
      return MTTabItem(key: key, title: title.isEmpty ? MTDeviceInfo.name : title, index: number)
    }
    let view = MTSessionsView(
      items: items,
      currentKey: _currentKey,
      // シートが閉じ終わってから次の操作に移る。切替も削除も内部で setViewControllers
      // （ページ切替）を呼ぶため、シートの dismiss と重なると「タップしても切り替わらない・
      // タブも消えない」症状になる。以前は固定 0.55 秒待っていたが、閉じるのが遅れると
      // 次の提示が無音で捨てられ、速いと旧タブのキーボード復帰と正面衝突していた。
      // 待ち時間を決め打ちせず、dismiss の completion で続ける（MTHostsView と同じ形）。
      onSelect: { [weak self] key in
        self?.dismiss(animated: true) { self?._moveToShell(key: key) }
      },
      onNew: { [weak self] in
        self?.dismiss(animated: true) { self?._mtShowConnectSheet() }
      },
      onDelete: { [weak self] key in
        self?.dismiss(animated: true) { self?._mtDeleteSession(key) }
      }
    )
    let vc = UIHostingController(rootView: view)
    // 他のシートと揃える。キーボードを下げないと一覧の下半分が隠れ、
    // 外観も端末のテーマに追従しない
    vc.overrideUserInterfaceStyle = MTThemeStore.shared.overrideInterfaceStyle ?? .unspecified
    vc.modalPresentationStyle = .pageSheet
    _mtPresentSheet(vc)
  }

  /// サイドバー（06 §7、幅 264pt、⌘⇧S で開閉）。タブバーとモデルを共有する。
  private func _setupMTSidebar(sharing model: MTTabBarModel) {
    let view = MTSidebarView(
      model: model,
      onSelect: { [weak self] key in self?._moveToShell(key: key) },
      onConnect: { [weak self] alias, kind in
        self?._mtConnect(alias: alias, kind: kind)
      },
      onPickSession: { [weak self] alias in self?._mtPickTmuxSession(alias: alias) },
      onNewConnection: { [weak self] in self?._mtShowConnectSheet() },
      onRename: { [weak self] key in self?._mtRenameSession(key) },
      onClose: { [weak self] key in self?._mtCloseSession(key) },
      onDelete: { [weak self] key in self?._mtDeleteSessionWithConfirm(key) },
      onReconnect: { [weak self] key in self?._mtReconnectTab(key) },
      onSettings: { [weak self] in self?._mtShowSettings() },
      onCommandBlocks: { [weak self] in self?._mtShowCommandBlocks() },
      onShieldNow: { [weak self] in self?._mtShieldNow() },
      onSFTP: { [weak self] in self?._mtShowSFTPForCurrent() },
      onDisconnect: { [weak self] in self?._mtCloseCurrentTab() },
      onCommandLibrary: { [weak self] in self?._mtShowCommandLibrary() },
      onShortcuts: { [weak self] in self?._mtShowShortcutsHelp() },
      onHistory: { [weak self] in self?._mtShowHistoryForCurrent() },
      onSendImage: { [weak self] in self?._mtSendImageForCurrent() },
      onComposer: { [weak self] in self?._mtShowComposerForCurrent() }
    )
    let host = UIHostingController(rootView: view)
    host.view.backgroundColor = .clear
    addChild(host)
    host.view.translatesAutoresizingMaskIntoConstraints = false
    self.view.addSubview(host.view)
    let leading = host.view.leadingAnchor.constraint(equalTo: self.view.leadingAnchor)
    NSLayoutConstraint.activate([
      leading,
      host.view.topAnchor.constraint(equalTo: self.view.safeAreaLayoutGuide.topAnchor),
      host.view.bottomAnchor.constraint(equalTo: self.view.bottomAnchor),
      host.view.widthAnchor.constraint(equalToConstant: MTSidebarView.width),
    ])
    host.didMove(toParent: self)
    _mtSidebarHost = host

    // 既定で表示（⌘⇧S で開閉）
    _mtSidebarVisible = true
    _mtSidebarLeading = leading
    leading.constant = 0
    _mtTabBarLeading?.constant = MTSidebarView.width
    MTChrome.sidebarLeftInset = MTSidebarView.width
  }

  private func _mtToggleSidebar() {
    guard let sidebarLeading = _mtSidebarLeading else { return }
    _mtSidebarVisible.toggle()
    let visible = _mtSidebarVisible
    sidebarLeading.constant = visible ? 0 : -MTSidebarView.width
    _mtTabBarLeading?.constant = visible ? MTSidebarView.width : 0
    MTChrome.sidebarLeftInset = visible ? MTSidebarView.width : 0

    UIView.animate(withDuration: 0.25) {
      self.view.layoutIfNeeded()
    }
    // 開いている全端末のインセットを再計算させる
    forEachActive { term in
      term.termView.constraintManager?.update(term.termView.currentLayoutMode())
    }
  }

  /// 設定（06 §6.5）をシートで開く（タブバー・サイドバーの歯車）
  private func _mtShowSettings() {
    let navController = UINavigationController()
    let rootView = NavView(navController: navController) { MTSettingsView() }
    let content = UIHostingController(rootView: rootView)
    content.navigationItem.leftBarButtonItem = UIBarButtonItem(
      systemItem: .close,
      primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) })
    navController.setViewControllers([content], animated: false)
    navController.overrideUserInterfaceStyle = MTThemeStore.shared.overrideInterfaceStyle ?? .unspecified
    navController.modalPresentationStyle = .pageSheet
    _mtPresentSheet(navController)
  }

  /// セッション名の手動変更（タブ長押し →「名前を変更」）。シェルの自動タイトルより優先される。
  private func _mtRenameSession(_ key: UUID) {
    let store = MTSessionsStore.shared
    // 名前を読むだけなので、生成しない取得を使う（subscript は無ければ実体化する）
    let term: TermController? = SessionRegistry.shared.sessionFromIndexWith(key: key)
    let current = store.title(for: key) ?? (term?.title ?? "")

    let number = (_viewportsKeys.firstIndex(of: key).map { $0 + 1 }).map { "\($0) 番 · " } ?? ""
    let alert = UIAlertController(
      title: "\(number)名前を変更",
      message: "空にすると、接続先のホスト名（ローカルは端末の名前）に戻ります",
      preferredStyle: .alert)
    alert.addTextField { field in
      field.text = current
      field.placeholder = MTHostContext.shared.alias(for: key) ?? "セッション名"
      field.clearButtonMode = .whileEditing
      field.autocapitalizationType = .none
    }
    alert.addAction(UIAlertAction(title: "キャンセル", style: .cancel))
    alert.addAction(UIAlertAction(title: "保存", style: .default) { [weak self, weak alert] _ in
      store.setTitle(alert?.textFields?.first?.text, for: key)
      self?._mtTabBarUpdate()
    })
    present(alert, animated: true)
  }

  /// 任意のセッションを閉じる（タブの「×」・長押しメニュー）
  private func _mtCloseSession(_ key: UUID) {
    if key == _currentKey {
      _closeCurrentSpace()
      return
    }
    // subscript は「無ければ生成する」ため、閉じるためだけに TermController +
    // TermView + WKWebView を実体化してしまう。未表示のタブを閉じるときは生成しない
    let term: TermController? = SessionRegistry.shared.sessionFromIndexWith(key: key)
    term?.delegate = nil
    term?.terminate()
    SessionRegistry.shared.remove(forKey: key)
    MTSessionPurge.purge(key)
    if let idx = _viewportsKeys.firstIndex(of: key) {
      _viewportsKeys.remove(at: idx)
    }
    _mtDropPending(for: key)
    // UIPageViewController(.scroll) は dataSource から取った前後ページを内部にキャッシュし、
    // ビュー階層にも持つ。隣のタブを閉じると終了済み・registry から外れた TermController が
    // そこに残り、その後スワイプすると dataSource と食い違って内部不整合になる。
    // 現在のタブを入れ直してキャッシュを作り直す（表示は変わらないのでアニメーションしない）。
    if let currentKey = _currentKey,
       let current: TermController = SessionRegistry.shared.sessionFromIndexWith(key: currentKey) {
      _presentViewport(current, direction: .forward, animated: false)
    }
    _mtTabBarUpdate()
  }

  /// タブをつなぎ直す（タブ長押し「つなぎ直す」・終了案内「もう一度つなぐ」）。
  ///
  /// 同じ接続コマンドで新しいタブを作り、古いタブを閉じる。コマンドには tmux 名が
  /// 入っている（`tmux new -A -s <名前>`）ので、同じ tmux セッションの続きに戻る。
  ///
  /// 固まったタブから抜ける手段。サーバー側の mosh-server が消えた Mosh は、待っても
  /// 戻らないのに画面は残る。以前は閉じて、ホストを選び直すしかなかった。
  /// 終了案内の「もう一度つなぐ」も以前は新しいタブを足すだけで、終わったタブが
  /// ローカルシェルのまま隣に残っていた。
  ///
  /// 古いタブの中でつなぎ直さず作り直すのは、動いている Mosh を外から確実に止めて
  /// 同じセッションで再実行する口が無いため。タブを終了させれば確実に止まる。
  ///
  /// - Parameter command: 使う接続コマンド。省略すると接続時に残したもの（MTHostContext）
  private func _mtReconnectTab(_ key: UUID, command: String? = nil) {
    guard _viewportsKeys.contains(key) else { return }
    let command = command ?? MTHostContext.shared.connectCommand(for: key) ?? ""
    guard !command.isEmpty else {
      _mtToast("このタブには接続の記録がないため、つなぎ直せません")
      return
    }
    // 閉じると消えるものを先に取り出す
    let alias = MTHostContext.shared.alias(for: key)
    let title = MTSessionsStore.shared.title(for: key)
    let wasHidden = _mtIsHidden(key)

    // 先に新しいタブを作って表示する（作った時点で `_currentKey` が新しいタブになる）。
    // 古いタブは表示中でなくなるので、ページを動かさずに閉じられる
    let before = Set(_viewportsKeys)
    _newShellAction(command: command, animated: false, alias: alias)
    guard let newKey = _viewportsKeys.first(where: { !before.contains($0) }) else { return }
    if let title {
      MTSessionsStore.shared.setTitle(title, for: newKey)
    }
    _mtCloseSession(key)
    if wasHidden {
      MTSessionsStore.shared.hide(newKey)
    }
    _mtTabBarUpdate()
  }

  /// セッションを削除する：サーバーの tmux セッションごと終了してから閉じる（破壊的・S削除機能）。
  ///
  /// 「閉じる／隠す」は iOS 側の接続を切るだけでサーバーの tmux は残す設計のため、
  /// 不要セッションを根こそぎ消したいとき専用。tmux 名とホストを**閉じる前に**捕捉し、
  /// 両方そろっていれば `tmux kill-session` を発行する。tmux を使っていない接続
  /// （ローカルシェル・tmux 無し SSH 等）は kill をスキップして通常の閉じるに落ちる。
  private func _mtDeleteSession(_ key: UUID) {
    // 閉じると対応表がクリアされるため、先に名前とホストを取り出す
    let tmuxName = MTTmuxSession.shared.name(for: key)
    let alias = MTHostContext.shared.alias(for: key)
    _mtCloseSession(key)
    // tmux 名 or ホストが記録されていない接続（手打ち mosh・tmux 無し・ローカル）は
    // kill 対象が不明。以前は無言でスキップしていたが、破壊的操作が黙って no-op に
    // なるのは誤解のもとなので明示する。
    guard let tmuxName, let alias else {
      _mtToast("このタブには tmux の記録がないため、サーバーのセッションは終了しませんでした")
      return
    }
    Task { [weak self] in
      do {
        let gone = try await MTTmuxKiller.kill(alias: alias, sessionName: tmuxName)
        if gone {
          // 消したセッションを「最後に使ったセッション」として覚えたままにしない
          // （次にホストをタップしたとき、同じ名前で作り直してしまう）
          await MainActor.run {
            MTTmuxSession.shared.forgetLastName(tmuxName, forAlias: alias)
          }
        } else {
          await MainActor.run {
            self?._mtToast("tmux「\(tmuxName)」を終了できませんでした（サーバーに残っています）")
          }
        }
      } catch {
        await MainActor.run {
          self?._mtToast("tmux 終了に失敗：\(error.localizedDescription)")
        }
      }
    }
  }

  /// タブ長押しの「削除」用。破壊的なので確認してから `_mtDeleteSession` を呼ぶ。
  /// セッション一覧シートの削除アラートと同じ文言・同じ結末に揃える。
  private func _mtDeleteSessionWithConfirm(_ key: UUID) {
    let name = MTSessionsStore.shared.title(for: key)
      ?? MTHostContext.shared.alias(for: key)
      ?? (SessionRegistry.shared.sessionFromIndexWith(key: key) as TermController?)?.title
      ?? "このセッション"
    let alert = UIAlertController(
      title: "セッションを削除",
      message: "「\(name)」をサーバーの tmux セッションごと終了します。元に戻せません。",
      preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "キャンセル", style: .cancel))
    alert.addAction(UIAlertAction(title: "削除", style: .destructive) { [weak self] _ in
      self?._mtDeleteSession(key)
    })
    present(alert, animated: true)
  }

  /// 現在のセッションを非表示にする（⌘⇧H）。
  /// 見えている別のセッションへ移る処理は `_mtHiddenCancellable` が受け持つ
  /// （タブ長押し・サイドバー・セッション一覧からの「隠す」と動きを揃えるため）。
  private func _mtHideCurrentSession() {
    guard let key = _currentKey else { return }
    MTSessionsStore.shared.hide(key)
  }

  /// 接続先を選ぶシート（06 §5.1・§6.3）。ホストを選んで Mosh/SSH 接続、
  /// ローカルシェル、新規ホスト登録（既存 HostView）をまとめた入口。
  private func _mtShowConnectSheet() {
    let navController = UINavigationController()
    let rootView = NavView(navController: navController) {
      MTHostsView(
        onConnect: { [weak self] alias, kind in
          self?.dismiss(animated: true) {
            // mosh/ssh はエイリアス 1 語で BKHosts の設定を解決する（S17: 必要なら tmux ピッカーを挟む）
            self?._mtConnect(alias: alias, kind: kind)
          }
        },
        onLocalShell: { [weak self] in
          self?.dismiss(animated: true) {
            self?.newShellAction()
          }
        },
        onClose: { [weak self] in
          self?.dismiss(animated: true)
        },
        onSFTP: { [weak self] alias in
          self?.dismiss(animated: true) {
            self?._mtShowSFTP(alias: alias)
          }
        },
        onPickSession: { [weak self] alias in
          self?.dismiss(animated: true) {
            self?._mtPickTmuxSession(alias: alias)
          }
        }
      )
    }
    // NavView は navController を画面に組み込まないため、設定画面と同じく
    // UINavigationController 自体を present する（push・ナビバーが機能する）
    let content = UIHostingController(rootView: rootView)
    navController.setViewControllers([content], animated: false)
    navController.overrideUserInterfaceStyle = MTThemeStore.shared.overrideInterfaceStyle ?? .unspecified
    navController.modalPresentationStyle = .pageSheet
    _mtPresentSheet(navController)
  }

  /// 接続の共通入口（接続シート・サイドバー）。
  ///
  /// tmux 自動アタッチ ON の mosh ホストは、**最後に使った tmux セッションへ直行する**
  /// （覚えが無ければホスト設定の名前）。そのセッションをこのウィンドウのタブで開いて
  /// いれば、そのタブへ切り替える。いちばん多い操作（さっきの続きに戻る）をワンタップに
  /// するためで、以前は毎回サーバーの一覧（取得に最長 8 秒）を挟んでいた。
  /// 一覧から選びたいときはホストの長押し「セッションを選ぶ…」か、設定「接続時に
  /// セッションを選ぶ」を ON にする。
  private func _mtConnect(alias: String, kind: MTConnectKind) {
    let pickerOn = (UserDefaults.standard.object(forKey: "MTTmuxPickerEnabled") as? Bool) ?? false
    let host = BKHosts.withHost(alias)
    var isMosh = false
    if case .mosh = kind { isMosh = true }
    guard isMosh, let host, host.tmuxAutoAttach?.boolValue == true else {
      _newShellAction(command: "\(kind.command) \(alias)", animated: true)
      return
    }
    if pickerOn {
      _mtShowTmuxPicker(alias: alias, kind: kind)
      return
    }
    // いま見ているタブがこのホストの tmux セッションなら、行き先はそのセッション。
    // 「最後に使った名前」はタブを開いたときにしか更新されないので、同じホストに 2 つ以上
    // 開いていると、見ているタブと別のタブがつなぎ直しの対象になっていた。
    if let current = _currentKey, _mtIsCurrentlyShown(current),
       MTHostContext.shared.alias(for: current) == alias,
       let shown = MTTmuxSession.shared.name(for: current),
       TmuxAutoAttach.isSafeSessionName(shown) {
      _mtOpenTmuxSessions(alias: alias, kind: kind, names: [shown])
      return
    }
    let base = TmuxAutoAttach.sanitizedSessionName(host.tmuxSessionName)
    let name = MTTmuxSession.shared.nameToReturn(forAlias: alias, base: base)
    _mtOpenTmuxSessions(alias: alias, kind: kind, names: [name])
  }

  /// ホストの長押し「セッションを選ぶ…」。設定に関わらず一覧を出す
  private func _mtPickTmuxSession(alias: String) {
    _mtShowTmuxPicker(alias: alias, kind: .mosh)
  }

  /// tmux セッションピッカー（S17）を出す。選択後に接続する。
  private func _mtShowTmuxPicker(alias: String, kind: MTConnectKind) {
    let base = TmuxAutoAttach.sanitizedSessionName(BKHosts.withHost(alias)?.tmuxSessionName)
    let view = MTTmuxPickerView(
      alias: alias,
      baseName: base,
      openNames: Set(_viewportsKeys.compactMap { key in
        MTHostContext.shared.alias(for: key) == alias && !_mtIsHidden(key)
          ? MTTmuxSession.shared.name(for: key) : nil
      }),
      // シートの dismiss アニメーションと接続側の setViewControllers（ページ切替）が
      // 重なると、新規タブが前面に出ないことがある。一覧シート（MTSessionsView）と同じく、
      // 閉じ終わってから接続する。待ち時間は決め打ちせず dismiss の completion で続ける。
      onAttach: { [weak self] names in
        self?.dismiss(animated: true) {
          self?._mtOpenTmuxSessions(alias: alias, kind: kind, names: names)
        }
      },
      onNew: { [weak self] name in
        self?.dismiss(animated: true) {
          self?._mtOpenTmuxSessions(alias: alias, kind: kind, names: [name])
        }
      },
      onWillKill: { [weak self] name in
        // kill の【前】に、同名を焼き込んだアタッチ中タブ（Mosh/SSH）を先に畳む。
        // これをしないと、サーバー側 kill を回線断と誤認した Mosh が自動再接続し、
        // 初期コマンド `tmux new -A -s <name>` を再実行して削除直後の同名を作り直す
        // （ゾンビ復活）。再生成の主体をあらかじめ消しておくのがこの修正の核心。
        self?._mtForgetKilledTmux(alias: alias, name: name)
      },
      onKilled: { [weak self] name in
        // 取りこぼし掃除：onWillKill で畳めなかったタブ（名前不一致等）があれば閉じる。
        self?._mtForgetKilledTmux(alias: alias, name: name)
        // 消したセッションへ、次のタップで作り直して戻らないようにする
        MTTmuxSession.shared.forgetLastName(name, forAlias: alias)
      })
    let content = UIHostingController(rootView: view)
    content.overrideUserInterfaceStyle = MTThemeStore.shared.overrideInterfaceStyle ?? .unspecified
    content.modalPresentationStyle = .pageSheet
    _mtPresentSheet(content)
  }

  /// ピッカーでサーバーの tmux セッションを削除（kill）したとき、その名前に紐づく
  /// 開いているタブも閉じる。
  ///
  /// ゾンビ復活の原因対策：`tmux new -A -s <name>` を焼き込んだタブが生き残っていると、
  /// 回線切り替え・Mosh 復帰・アプリ再起動によるシーン復元で `-A`（無ければ作成）が
  /// 削除したばかりの同名セッションを再生成してしまう。削除と同時に復活元のタブを
  /// 片付けることで、再生成の起点そのものを断つ。
  ///
  /// `_viewportsKeys` を先にコピー（filter）してからループするため、`_mtCloseSession`
  /// が `_viewportsKeys` を縮めても安全。該当タブが無ければ何もしない（サーバー側の
  /// 掃除だけで、ローカルに復活元が無いケース）。
  private func _mtForgetKilledTmux(alias: String, name: String) {
    // 名前はそのまま比べる。既定名へ置き換えてから比べると、記号入りの名前を消したときに
    // 無関係な「main」へ接続中のタブを閉じてしまう
    let targets = _mtTabs(alias: alias, tmuxName: name)
    for key in targets {
      _mtCloseSession(key)
    }
  }

  /// このウィンドウで、指定のホストの指定の tmux セッションにつないでいるタブ。
  /// リモートを exit したタブは接続先の紐付けが消えているので含まれない
  private func _mtTabs(alias: String, tmuxName: String) -> [UUID] {
    _viewportsKeys.filter { key in
      MTHostContext.shared.alias(for: key) == alias
        && MTTmuxSession.shared.name(for: key) == tmuxName
    }
  }

  /// 選択した tmux セッション名ぶんタブを開く。
  ///
  /// すでにその tmux セッションにつないでいるタブがあれば、新しく作らずにそのタブを使う。
  /// 以前は必ず新しいタブを作っていたため、開いているセッションを選ぶたびに同じ画面の
  /// タブ（と Mosh 接続）が増えていた。
  ///
  /// 以前は各セッションを即表示（`setViewControllers`）しながらループしていたため、
  /// 「すべて開く」で 15 個ほど一括生成すると UIPageViewController が内部不整合で
  /// クラッシュしていた。対策として、各タブは背後で登録だけ行い（`display: false`）、
  /// 最後に 1 回だけガード付き `_moveToShell` で表示する。各セッションの接続は、
  /// そのタブが表示された時点（`deviceIsReady`）まで遅延されるため、一度に大量の
  /// Mosh/SSH 接続・WKWebView を張らずに済む（メモリ逼迫による kill も避けられる）。
  private func _mtOpenTmuxSessions(alias: String, kind: MTConnectKind, names: [String]) {
    // 接続コマンドに埋め込めない名前は開かない。既定名（main）へ置き換えると、選んだものと
    // 別のセッションへつながってしまう（ピッカー側でも選べないようにしてある）
    let safe = names.filter { TmuxAutoAttach.isSafeSessionName($0) }
    guard !safe.isEmpty else { return }
    var target: UUID? = nil
    // 新しくつながず、開いているタブを使ったか（最後に扱った名前について）
    var reusedExisting = false
    for name in safe {
      // 「隠す」にしているタブは対象にしない（Face ID を通さずに表へ出さない）
      let hidden = MTSessionsStore.shared.hiddenKeys
      if let existing = _mtTabs(alias: alias, tmuxName: name).first(where: { !hidden.contains($0) }) {
        // いま見ているタブのホストをもう一度選んだ＝そのタブが役に立っていない。
        // 接続の途中で固まったタブや、サーバー側の mosh-server が消えた Mosh のタブは、
        // 本当の exit が届かないので紐付けが残る。切り替えるだけにすると、何度タップしても
        // 接続が始まらず、エラーも出ない（抜けるにはタブを閉じるしかなかった）。
        // 同じ tmux セッションへつなぎ直す。生きているタブなら、同じ画面に戻るだけ。
        if safe.count == 1, _mtIsCurrentlyShown(existing) {
          MTTmuxSession.shared.noteLastName(name, forAlias: alias)
          _mtConfirmReconnect(existing, tmuxName: name,
                              command: "\(kind.command) \(alias) -- tmux new -A -s \(name)")
          return
        }
        target = existing
        reusedExisting = true
        MTTmuxSession.shared.noteLastName(name, forAlias: alias)
        continue
      }
      reusedExisting = false
      let before = Set(_viewportsKeys)
      _newShellAction(command: "\(kind.command) \(alias) -- tmux new -A -s \(name)",
                      animated: false, display: false)
      // 背後生成は末尾に足されるが、位置に頼らず「増えたキー」で特定する
      target = _viewportsKeys.last { !before.contains($0) } ?? target
    }
    // 複数を開いたとき（「すべて開く」など）、次にホストをタップしたときの行き先は
    // 最後に前面へ出したセッションに揃える（ループの途中で上書きされた値を残さない）
    if safe.count > 1, let target, let shown = MTTmuxSession.shared.name(for: target) {
      MTTmuxSession.shared.noteLastName(shown, forAlias: alias)
    }
    // 最後に扱ったタブ（既存でも新規でも）を 1 回だけ前面に出す。_moveToShell は
    // アニメーション中の再入を抑止するため、ここでの単発呼び出しは安全。
    if let target {
      _moveToShell(key: target, animated: true)
      // 新しくつないでいないことを伝える。切り替えた先が固まっていたときの抜け道も添える
      if reusedExisting, safe.count == 1 {
        _mtToast("開いているタブへ切り替えました。反応がなければ、もう一度ホストを選ぶとつなぎ直します")
      }
    }
  }

  /// 見ているタブのホストをもう一度選んだときの、つなぎ直しの確認。
  ///
  /// つなぎ直すとタブを作り直すので、送信待ちの下書き（圏外ドラフト）・画面の履歴・
  /// コマンド履歴が消える。iPad のサイドバーはホストが常に並んでいて押し間違えやすいので、
  /// 取り消せないものを消す前に一度聞く。タブ長押しの「つなぎ直す」は自分で選ぶ操作なので聞かない
  private func _mtConfirmReconnect(_ key: UUID, tmuxName: String, command: String) {
    let alert = UIAlertController(
      title: "このタブをつなぎ直しますか？",
      message: "tmux「\(tmuxName)」へつなぎ直します。サーバーの作業は残ります。このタブの送信待ちの下書きと画面の履歴は消えます。",
      preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "キャンセル", style: .cancel))
    alert.addAction(UIAlertAction(title: "つなぎ直す", style: .default) { [weak self] _ in
      self?._mtReconnectTab(key, command: command)
    })
    present(alert, animated: true)
  }

  /// そのタブが、いまこのウィンドウの前面に出ているか（`_currentKey` と実際の表示の両方で見る）
  private func _mtIsCurrentlyShown(_ key: UUID) -> Bool {
    key == _currentKey
      && (_viewportsController.viewControllers?.first as? TermController)?.meta.key == key
  }

  /// 現在タブのホストで SFTP を開く（S18: …メニュー／⌘⇧F から）。
  /// alias が無い（ローカルシェル・tmux 無し等）ときは何もしない。
  private func _mtShowSFTPForCurrent() {
    guard let key = _currentKey, let alias = MTHostContext.shared.alias(for: key) else { return }
    _mtShowSFTP(alias: alias)
  }

  /// 表示中のタブを閉じる（…メニュー・⌘⇧D）。タブの「×」と同じ処理。
  ///
  /// 以前は「この接続を切断」という名前で、ここだけ確認ダイアログを出していた。
  /// しかし中身は「閉じる」と同じで、サーバーの tmux は残るのでつなぎ直せる。
  /// 取り消せる操作に確認は出さない（HIG）。本当に消すのは「削除」で、そちらは確認する。
  private func _mtCloseCurrentTab() {
    guard let key = _currentKey else { return }
    _mtCloseSession(key)
  }

  /// 表示中のタブの tmux の履歴を、iOS のテキスト画面で開く（…メニュー）。
  ///
  /// Mosh は見えている画面しか送らないので、過去の出力はサーバーの tmux から取る。
  /// tmux につないでいないタブ（ローカル・tmux 無しの接続）には取り先が無いので一言出す。
  private func _mtShowHistoryForCurrent() {
    guard let key = _currentKey,
          let alias = MTHostContext.shared.alias(for: key),
          let tmuxName = MTTmuxSession.shared.name(for: key) else {
      _mtToast("画面の履歴は tmux のタブでだけ使えます")
      return
    }
    // 二重提示を避ける（連打対策）
    if presentedViewController is UIHostingController<MTTmuxHistoryView> { return }
    let vc = UIHostingController(rootView: MTTmuxHistoryView(alias: alias, sessionName: tmuxName))
    // この画面の地は端末と同じテーマの背景色。題名やボタンの明暗は iOS の外観設定ではなく
    // テーマの地に合わせる（合わせないと、暗い地に黒い題名になって読めない）
    vc.overrideUserInterfaceStyle = MTThemeStore.shared.currentTheme.isLight ? .light : .dark
    vc.modalPresentationStyle = .pageSheet
    _mtPresentSheet(vc)
  }

  /// 入力欄（コンポーザ）を開く（…メニュー）。iOS のふつうのテキスト欄で書き上げてから送る。
  ///
  /// 送る先は開いたときのタブ。書いている間にタブが変わっても取り違えない。
  private func _mtShowComposerForCurrent() {
    guard let key = _currentKey, let device = currentDevice else { return }
    // 二重提示を避ける（連打対策）
    if presentedViewController is UIHostingController<MTComposerView> { return }
    let isRemote = MTHostContext.shared.alias(for: key) != nil
    let isHeld = isRemote && MTSessionStateCenter.shared.state(for: key) == .held
    let vc = UIHostingController(rootView: MTComposerView(
      sessionKey: key, isHeld: isHeld,
      onSubmit: { [weak self, weak device] text, action in
        self?._mtComposerSubmit(text, action: action, key: key, device: device)
      }))
    // 地は端末と同じテーマの背景色なので、題名やボタンの明暗もテーマに合わせる
    vc.overrideUserInterfaceStyle = MTThemeStore.shared.currentTheme.isLight ? .light : .dark
    vc.modalPresentationStyle = .pageSheet
    if let sheet = vc.sheetPresentationController {
      // 半分の高さで出し、上の端末が見えるようにする。長文は引き上げて全画面で書く
      sheet.detents = [.medium(), .large()]
      sheet.prefersGrabberVisible = true
      sheet.prefersScrollingExpandsWhenScrolledToEdge = false
    }
    _mtPresentSheet(vc)
  }

  /// 入力欄で書いた文を端末へ渡す。判断は `MTComposer.plan`（圏外・危険コマンド）
  private func _mtComposerSubmit(_ text: String, action: MTComposer.Action,
                                 key: UUID, device: TermDevice?) {
    let isRemote = MTHostContext.shared.alias(for: key) != nil
    // 開いたあとで圏外になった・復帰したことがあるので、押した時点の状態で決める
    let isHeld = isRemote && MTSessionStateCenter.shared.state(for: key) == .held
    let guardActive = isRemote
      && (MTHostContext.shared.environment(for: key).requiresDangerGuard
          || MTSafetySettings.shared.guardAllHosts)
    switch MTComposer.plan(text: text, action: action, isHeld: isHeld, guardActive: guardActive) {
    case .nothing:
      break
    case .draft(let lines):
      MTDraftStore.shared.append(lines: lines, for: key)
      _mtToast("圏外のため、送信待ちに入れました（\(lines.count) 行）")
    case .paste(let body, let pressEnter, let heldBack):
      guard let device else {
        _mtToast("送り先のタブが閉じられています")
        return
      }
      // 端末の「ペースト」と同じ経路。接続先が対応していれば複数行が 1 つのかたまりで届く
      device.view?.paste(body)
      if pressEnter {
        DispatchQueue.main.asyncAfter(deadline: .now() + MTComposer.enterDelay) { [weak device] in
          device?.write("\r")
        }
      }
      if heldBack {
        _mtToast("危険なコマンドを含むので、Enter は送っていません")
      }
    }
  }

  /// 画像を接続先へ送り、そのパスを表示中のタブの入力行へ入れる（…メニュー）。
  ///
  /// 端末には画像を貼れないので、接続先の Claude Code などにスクリーンショットを見せるには
  /// ファイルとして送ってパスを渡す。クリップボードに画像があればそれか写真かを選び、
  /// 無ければそのまま写真の選択へ進む。
  private func _mtSendImageForCurrent() {
    guard let key = _currentKey, let alias = MTHostContext.shared.alias(for: key) else {
      _mtToast("画像を送れるのは、接続先のあるタブだけです")
      return
    }
    // 送っている間にタブを切り替えても、始めたときのタブへパスを入れる
    let device = currentDevice
    let pickPhoto = { [weak self] in
      guard let self else { return }
      let picker = MTImagePicker.make { [weak self] outcome in
        switch outcome {
        case .image(let image): self?._mtSendImage(image, alias: alias, device: device)
        case .failed: self?._mtToast("選んだ画像を読み込めませんでした")
        case .cancelled: break
        }
      }
      self._mtPresentSheet(picker)
    }
    // hasImages は中身を読まないので、iOS の「ペーストを許可」は出ない
    guard UIPasteboard.general.hasImages else {
      pickPhoto()
      return
    }
    let sheet = UIAlertController(title: "画像を送る", message: nil, preferredStyle: .actionSheet)
    sheet.addAction(UIAlertAction(title: "クリップボードの画像", style: .default) { [weak self] _ in
      guard let image = UIPasteboard.general.image else {
        self?._mtToast("クリップボードの画像を読み込めませんでした")
        return
      }
      self?._mtSendImage(image, alias: alias, device: device)
    })
    sheet.addAction(UIAlertAction(title: "写真から選ぶ", style: .default) { _ in pickPhoto() })
    sheet.addAction(UIAlertAction(title: "キャンセル", style: .cancel))
    // iPad では吹き出しになるので、出どころ（タブバーのあたり）を指定する
    sheet.popoverPresentationController?.sourceView = view
    sheet.popoverPresentationController?.sourceRect =
      CGRect(x: view.bounds.midX, y: view.safeAreaInsets.top + 22, width: 1, height: 1)
    // 選択肢は自分で閉じるので、シート用の入力ブロック（_mtPresentSheet）は使わない。
    // 使うと降ろす契機が来ず、閉じたあと端末に打てなくなる
    present(sheet, animated: true)
  }

  /// 画像を変換して送り、終わったらパスと空白 1 つを入力行へ入れる（Enter は送らない）
  private func _mtSendImage(_ image: UIImage, alias: String, device: TermDevice?) {
    let hud = MBProgressHUD.showAdded(to: _overlay, animated: true)
    hud.label.text = "画像を送っています…"
    hud.bezelView.color = .darkGray
    hud.contentColor = .white
    hud.isUserInteractionEnabled = false
    Task { [weak self] in
      do {
        // 変換は重いことがあるのでメインスレッドを避ける
        let payload = try await Task.detached(priority: .userInitiated) {
          try MTImageUpload.encode(image)
        }.value
        let path = try await MTImageUpload.send(payload, alias: alias)
        await MainActor.run {
          hud.hide(animated: true)
          device?.receive(MTImageUpload.shellWord(path) + " ")
          // パスは入力行に入っているので、案内はファイル名だけにする（長いと画面を覆う）
          self?._mtToast("画像を送りました（\((path as NSString).lastPathComponent)）")
        }
      } catch {
        await MainActor.run {
          hud.hide(animated: true)
          self?._mtToast("画像を送れませんでした：\(error.localizedDescription)")
        }
      }
    }
  }

  /// SFTP ファイルブラウザ（S16）を presented sheet で開く
  private func _mtShowSFTP(alias: String) {
    let content = UIHostingController(rootView: MTSFTPBrowserView(alias: alias))
    content.overrideUserInterfaceStyle = MTThemeStore.shared.overrideInterfaceStyle ?? .unspecified
    content.modalPresentationStyle = .pageSheet
    _mtPresentSheet(content)
  }

  private func _mtTabBarUpdate() {
    guard _mtTabBar != nil else { return }
    let items = _viewportsKeys.enumerated().map { index, key -> MTTabItem in
      MTSessionStateCenter.shared.track(key)
      let number = index + 1
      // 手動で付けた名前（06 §5.1）があれば自動タイトルより優先
      if let custom = MTSessionsStore.shared.title(for: key) {
        return MTTabItem(key: key, title: custom, index: number)
      }
      // 次点は接続先のホスト名。tmux セッションにつないでいれば、その名前も添える
      // （同じホストへ複数つなぐと、ホスト名だけでは全部同じ名前になって見分けられない）
      if let alias = MTHostContext.shared.alias(for: key) {
        let title = MTTmuxSession.shared.name(for: key).map { "\(alias) · \($0)" } ?? alias
        return MTTabItem(key: key, title: title, index: number)
      }
      // SessionRegistry の subscript は「無ければ TermController を新規生成して登録する」。
      // タブバー更新は HUD 表示のたびに全キーを回るため、subscript を使うと毎回すべての
      // セッション（TermController + TermView + TermDevice）を実体化してしまい、
      // 多タブではメモリ逼迫（jetsam）やゴーストセッションの原因になる。
      // 名前を出すだけなので、生成しない取得を使う。
      let term: TermController? = SessionRegistry.shared.sessionFromIndexWith(key: key)
      let title = term?.title ?? ""
      return MTTabItem(key: key, title: title.isEmpty ? MTDeviceInfo.name : title, index: number)
    }
    MTSessionStateCenter.shared.currentKey = _currentKey
    _mtTabBar?.update(items: items, current: _currentKey)
    _mtApplyHostFrame()
    _mtApplyShield()
    _mtApplyEndView()
    _mtApplyDraftInteractivity()
    _mtUpdateHandoffActivity()
  }

  /// 圏外ドラフトのカードが出ている時だけ、ドラフトのオーバーレイにタッチを通す。
  /// 出ていない間はタブバー・端末へタッチを素通りさせる（タップ無反応の防止）。
  private func _mtApplyDraftInteractivity() {
    let hasDrafts = _currentKey.map { MTDraftStore.shared.count(for: $0) > 0 } ?? false
    _mtActivateDraftOverlay(hasDrafts)
  }

  /// 短いメッセージを数秒だけ出すトースト（HUD のテキスト表示を流用）。
  /// 破壊的操作の失敗など、黙って終わらせたくない通知に使う。
  func _mtToast(_ message: String) {
    let hud = MBProgressHUD.showAdded(to: _overlay, animated: true)
    hud.mode = .text
    hud.label.text = message
    hud.label.numberOfLines = 0
    hud.bezelView.color = .darkGray
    hud.contentColor = .white
    hud.isUserInteractionEnabled = false
    hud.hide(animated: true, afterDelay: 3)
  }

  private func _displayHUD() {
    _mtTabBarUpdate()
    _hud?.hide(animated: false)

    // Check capability flag instead of mode directly
    guard canDisplayHUD else {
      return
    }

    guard let term = currentTerm() else {
      return
    }
    
    if let bgColor = term.view.backgroundColor, bgColor != .clear {
      view.backgroundColor = bgColor
      _viewportsController.view.backgroundColor = bgColor
      view.window?.backgroundColor = bgColor
    }
    
    let hud = MBProgressHUD.showAdded(to: _overlay, animated: _hud == nil)
    
    hud.mode = .customView
    hud.bezelView.color = .darkGray
    hud.contentColor = .white
    hud.isUserInteractionEnabled = false
    hud.alpha = 0.6
    
    let pages = UIPageControl()
    pages.currentPageIndicatorTintColor = .blinkHudDot
    pages.numberOfPages = _viewportsKeys.count
    let pageNum = _viewportsKeys.firstIndex(of: term.meta.key)
    pages.currentPage = pageNum ?? NSNotFound
    
    hud.customView = pages
    
    let title = term.title?.isEmpty == true ? nil : term.title
    
    var sceneTitle = "[\(pageNum == nil ? 1 : pageNum! + 1) of \(_viewportsKeys.count)] \(title ?? "blink")"
    
    if term.termView.rows == 0 && term.termView.cols == 0 {
      hud.label.numberOfLines = 1
      hud.label.text = title ?? "Iroha"
    } else {
      let geometry = "\(term.termView.cols)×\(term.termView.rows)"
      hud.label.numberOfLines = 2
      hud.label.text = "\(title ?? "Iroha")\n\(geometry)"
      
      sceneTitle += " | " + geometry
    }
    
    _hud = hud
    hud.hide(animated: true, afterDelay: 1)
    
    view.window?.windowScene?.title = sceneTitle
    self.view.setNeedsLayout()
  }
  
}

// MARK: UIStateRestorable
// MoshTerm: 伏せているときだけタップを拾う（07 #08）
extension SpaceController: UIGestureRecognizerDelegate {
  public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                                shouldReceive touch: UITouch) -> Bool {
    guard gestureRecognizer === _mtRevealTap else { return true }
    return MTShieldCenter.shared.isShielded(_currentKey)
  }

  public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                                shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
    true
  }
}

extension SpaceController: UIStateRestorable {
  /// いま開いているウィンドウ（シーン）が持っているタブのキー。
  /// `excludingSessions` は数えないシーン（破棄されたもの）、`excluding` は数えない
  /// コントローラ（自分自身）。メインスレッドから呼ぶ
  private static func _mtLiveKeys(excludingSessions: Set<UISceneSession> = [],
                                  excluding: SpaceController? = nil) -> Set<UUID> {
    var keys = Set<UUID>()
    for scene in UIApplication.shared.connectedScenes {
      guard !excludingSessions.contains(scene.session),
            let delegate = (scene as? UIWindowScene)?.delegate as? SceneDelegate,
            let ctrl = delegate.window?.rootViewController as? SpaceController,
            ctrl !== excluding
      else { continue }
      keys.formUnion(ctrl._viewportsKeys)
    }
    return keys
  }

  func restore(withState state: UIState) {
    // 別のウィンドウが既に持っているタブは引き取らない。タブを別ウィンドウへ移したあとも、
    // 移す前に保存された状態には同じキーが残っていることがある。両方が復元すると同じ
    // TermController が 2 つの UIPageViewController に入り、親子関係の例外で落ちうる
    let elsewhere = Self._mtLiveKeys(excluding: self)
    _viewportsKeys = state.keys.filter { !elsewhere.contains($0) }
    _currentKey = state.currentKey
    if let bgColor = UIColor(codableColor: state.bgColor) {
      view.backgroundColor = bgColor
    }
  }
  
  func dumpUIState() -> UIState {
    return UIState(keys: _viewportsKeys,
            currentKey: _currentKey,
            bgColor: CodableColor(uiColor: view.backgroundColor)
    )
  }
  
  @objc static func onDidDiscardSceneSessions(_ sessions: Set<UISceneSession>) {
    let registry = SessionRegistry.shared
    sessions.forEach { session in
      guard
        let uiState = UIState(userActivity: session.stateRestorationActivity)
      else {
        return
      }
      
      // 破棄されたウィンドウが最後に保存した状態のキーを消すが、別のウィンドウへ移して
      // いま生きているタブは消さない。保存された状態はタブの移動を反映していないことが
      // あり、そのまま消すと、移った先で接続先・tmux 名・履歴を失ったうえ、次に触れた
      // ときに空のセッションが作り直されて入力がそちらへ行く
      let alive = _mtLiveKeys(excludingSessions: sessions)
      uiState.keys.forEach {
        guard !alive.contains($0) else { return }
        registry.remove(forKey: $0)
        MTSessionPurge.purge($0)
      }
    }
  }
}

// MARK: UIPageViewControllerDelegate
extension SpaceController: UIPageViewControllerDelegate {
  /// 指でのスワイプが始まった。終わる（`didFinishAnimating`）まで表示要求を保留する
  public func pageViewController(
    _ pageViewController: UIPageViewController,
    willTransitionTo pendingViewControllers: [UIViewController]) {
    _mtSwipeActive = true
    _mtSwipeGeneration += 1
    let generation = _mtSwipeGeneration
    // 保険。終了の通知が来ないと旗が立ったままになり、以後の新規タブ・タブ切替が
    // すべて保留されて戻せなくなる。指を置いたまま止めている時間も含めて十分に待つ
    DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) { [weak self] in
      guard let self, self._mtSwipeActive, self._mtSwipeGeneration == generation else { return }
      self._mtFinishSwipe()
    }
  }

  /// スワイプの終わり。旗を降ろす。スワイプ中に保留した表示要求は見張り
  /// （`_mtDrainPendingWhenIdle`）が、スクロールが完全に止まってから 1 件だけ適用する
  /// （UIPageViewController の通知の中から `setViewControllers` を呼ばない）
  private func _mtFinishSwipe() {
    _mtSwipeActive = false
    _mtSwipeGeneration += 1
    if _pendingViewport != nil || _pendingMoveKey != nil {
      _mtDrainPendingWhenIdle()
    }
  }

  public func pageViewController(
    _ pageViewController: UIPageViewController,
    didFinishAnimating finished: Bool,
    previousViewControllers: [UIViewController],
    transitionCompleted completed: Bool) {
    // 途中で引き返した（completed == false）場合も、スワイプは終わっている
    _mtFinishSwipe()

    guard completed else {
      return
    }

    guard let termController = pageViewController.viewControllers?.first as? TermController
    else {
      return
    }
    // スワイプの最中に遷移先のタブが閉じられていることがある（exit・切断・別ウィンドウへ移動）。
    // 消えたキーを _currentKey に書くと firstIndex(of:) が常に nil になり、以後タブ切替も
    // タブを閉じる操作も無音で効かなくなる。_moveToShell 側と同じ守りをここにも置く。
    guard _viewportsKeys.contains(termController.meta.key) else {
      return
    }
    termController.resumeIfNeeded()
    _currentKey = termController.meta.key
    _displayHUD()
    _refocusCurrentTermSoon()

  }
}

// MARK: UIPageViewControllerDataSource
extension SpaceController: UIPageViewControllerDataSource {
  private func _controller(controller: UIViewController, advancedBy: Int) -> UIViewController? {
    guard let ctrl = controller as? TermController else {
      return nil
    }
    let key = ctrl.meta.key
    // 隠したセッションは飛ばして、その先の見えているタブを隣として返す。
    // 以前は隣が隠したセッションでもそのまま返していたため、スワイプで入れた
    guard
      let start = _viewportsKeys.firstIndex(of: key)?.advanced(by: advancedBy),
      let idx = _mtVisibleIndex(from: start, step: advancedBy < 0 ? -1 : 1)
    else {
      return nil
    }
    
    let newKey = _viewportsKeys[idx]
    let newCtrl: TermController = SessionRegistry.shared[newKey]
    newCtrl.delegate = self
    //newCtrl.layoutProvider = self
    newCtrl.bgColor = view.backgroundColor ?? .black
    return newCtrl
  }
  
  public func pageViewController(_ pageViewController: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? {
    _controller(controller: viewController, advancedBy: -1)
  }

  public func pageViewController(_ pageViewController: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? {
    _controller(controller: viewController, advancedBy: 1)
  }
  
}

// MARK: TermControlDelegate
extension SpaceController: TermControlDelegate {
  
  func terminalHangup(control: TermController) {
    if currentTerm() == control {
      _closeCurrentSpace()
    }
  }
  
  func terminalDidResize(control: TermController) {
    if currentTerm() == control {
      _displayHUD()
    }
  }
}

// MARK: General tunning

extension SpaceController {
  public override var prefersStatusBarHidden: Bool { true }
  public override var prefersHomeIndicatorAutoHidden: Bool { true }
}


// MARK: Commands

extension SpaceController {
  
  var foregroundActive: Bool {
    view.window?.windowScene?.activationState == UIScene.ActivationState.foregroundActive
  }
  
  public override var keyCommands: [UIKeyCommand]? {
    guard
      let input = KBTracker.shared.input,
      foregroundActive
    else {
      return nil
    }
    
    if let keyCode = stuckKeyCode {
      return [UIKeyCommand(input: "", modifierFlags: keyCode.modifierFlags, action: #selector(onStuckOpCommand))]
    }
    
    return input.blinkKeyCommands
  }
  
  @objc func onStuckOpCommand() {
    stuckKeyCode = nil
    presentedViewController?.dismiss(animated: true)
    _focusOnShell()
  }
  
  @objc func _onBlinkCommand(_ cmd: BlinkCommand) {
    guard foregroundActive,
          let input = currentDevice?.view?.browserView ?? currentDevice?.view?.webView else {
      return
    }
    
//    input.reportStateReset()
    switch cmd.bindingAction {
    case .hex(let hex, stringInput: _, comment: _):
      input.reportHex(hex)
    case .press(let keyCode, mods: let mods):
      input.reportPress(UIKeyModifierFlags(rawValue: mods), keyId: keyCode.id)
    case .command(let c):
      _onCommand(c)
    default:
      break;
    }
  }
  
  @objc func _onShortcut(_ event: UICommand) {
    guard
      let propertyList = event.propertyList as? [String:String],
      let cmd = Command(rawValue: propertyList["Command"]!)
    else {
      return
    }
    _onCommand(cmd)
  }
  
  func _onCommand(_ cmd: Command) {
    guard foregroundActive else {
      return
    }

    switch cmd {
    case .configShow: showConfigAction()
    case .snippetsShow: showSnippetsAction()
    case .scratchShow: showScratchAction()
    case .toggleQuickActions: toggleQuickActionsAction()
    case .toggleGeoTrack: toggleGeoTrack()
    case .tab1: _moveToShell(idx: 0)
    case .tab2: _moveToShell(idx: 1)
    case .tab3: _moveToShell(idx: 2)
    case .tab4: _moveToShell(idx: 3)
    case .tab5: _moveToShell(idx: 4)
    case .tab6: _moveToShell(idx: 5)
    case .tab7: _moveToShell(idx: 6)
    case .tab8: _moveToShell(idx: 7)
    case .tab9: _moveToShell(idx: 8)
    case .tab10: _moveToShell(idx: 9)
    case .tab11: _moveToShell(idx: 10)
    case .tab12: _moveToShell(idx: 11)
    case .tabClose: _closeCurrentSpace()
    case .tabMoveToOtherWindow: _moveToOtherWindowAction()
    case .toggleKeyCast: _toggleKeyCast()
    case .tabNew: _newShellAction()
    case .tabNext: _advanceShell(by: 1)
    case .tabPrev: _advanceShell(by: -1)
    case .tabNextCycling: _advanceShellCycling(by: 1)
    case .tabPrevCycling: _advanceShellCycling(by: -1)
    case .tabLast: _moveToLastShell()
    case .windowClose: _closeWindowAction()
    case .windowFocusOther: _focusOtherWindowAction()
    case .windowNew: _newWindowAction()
    case .clipboardCopy: KBTracker.shared.input?.copy(self)
    case .clipboardCopyRaw: KBTracker.shared.input?.copyRaw(self)
    case .clipboardPaste: KBTracker.shared.input?.paste(self)
    case .selectionGoogle: KBTracker.shared.input?.googleSelection(self)
    case .selectionStackOverflow: KBTracker.shared.input?.soSelection(self)
    case .selectionShare: KBTracker.shared.input?.shareSelection(self)
    case .zoomIn: currentTerm()?.termView.increaseFontSize()
    case .zoomOut: currentTerm()?.termView.decreaseFontSize()
    case .zoomReset: currentTerm()?.termView.resetFontSize()
    case .hideKeyboard: KBTracker.shared.input?.resignFirstResponder()
    case .sidebarToggle: _mtToggleSidebar()
    case .sessionHide: _mtHideCurrentSession()
    // MoshTerm（MT 移植のショートカット）
    case .connectSheetShow: _mtShowConnectSheet()
    case .tmuxPickerShow:
      // 現タブのホストへ tmux ピッカーを開く。alias 不明なら接続シートにフォールバック
      if let key = _currentKey, let alias = MTHostContext.shared.alias(for: key) {
        _mtShowTmuxPicker(alias: alias, kind: .mosh)
      } else {
        _mtShowConnectSheet()
      }
    case .sftpShow:
      if let key = _currentKey, let alias = MTHostContext.shared.alias(for: key) {
        _mtShowSFTP(alias: alias)
      }
    case .commandBlocksShow: _mtShowCommandBlocks()
    case .disconnectCurrent: _mtCloseCurrentTab()
    case .shieldNow: _mtShieldNow()
    case .paletteCycle: MTThemeStore.shared.cycleTerminalPalette()
    case .commandLibraryShow: _mtShowCommandLibrary()
    case .shortcutsHelpShow: _mtShowShortcutsHelp()
    }
  }

  @objc func focusOnShellAction() {
    KBTracker.shared.input?.reset()
    _focusOnShell()
  }
  
  @objc public func scaleWithPich(_ pinch: UIPinchGestureRecognizer) {
    currentTerm()?.scaleWithPich(pinch)
  }
  
  /// - Parameter alias: 接続先ホスト。呼び出し側が知っているとき（Handoff）に渡す。
  ///   省略するとコマンドから読み取る。
  private func _newShellAction(command: String = "", animated: Bool = true, display: Bool = true,
                               alias: String? = nil) {
    let params = MCPParams()
    var boundAlias: String? = nil
    var tmuxName: String? = nil
    var connectCommand: String? = nil
    if !command.isEmpty {
      // MoshTerm: 接続先ホストをセッションに紐付ける（額縁・安全機能が参照、07 #02/#03/#04）。
      // 呼び出し側が渡してきた alias を優先する（Handoff の復元コマンドのように、
      // parseAlias が読み取れない形だと nil で潰れてしまうため）。
      boundAlias = alias ?? MTHostContext.parseAlias(fromCommand: command)
      // MoshTerm: bare な mosh 接続で tmux 自動アタッチが有効なら、戻り先の tmux 名を
      // 埋め込む（最後に使ったセッション、無ければホスト設定の名前）。既に `--`
      // （明示コマンド）があるものは触らない。
      let augmented = _mtAugmentWithTmux(command: command, alias: boundAlias)
      params.initialCommand = augmented.command
      tmuxName = augmented.tmuxName
      connectCommand = augmented.command
    }
    let payload = MCPSessionPayload(params: params)
    _createTerminal(userActivity: nil, animated: animated, sessionPayload: payload,
                    display: display, alias: boundAlias, tmuxName: tmuxName,
                    connectCommand: connectCommand)
  }

  /// bare な `mosh <alias>` を、tmux セッション名つきコマンドに変換する。
  /// 対象外（ローカル・SSH・既に `--` 付き・tmux 自動アタッチ無効）はそのまま返す。
  /// 決めた（または読み取った）名前は `tmuxName` で返し、`_createTerminal` が
  /// セッションに記録する。
  ///
  /// 名前は「このホストで最後に使ったセッション」、無ければホスト設定の名前。
  /// `tmux new -A -s` なので、あれば戻り、無ければ作る。以前はここで使い回さない連番
  /// （main-1, main-2 …）を振っていたが、サーバーに溜まり続けるのでやめた。
  private func _mtAugmentWithTmux(command: String, alias: String?)
    -> (command: String, tmuxName: String?)
  {
    let words = command.split(separator: " ").map(String.init)
    // ピッカーなどで `-- tmux new -A -s <name>` が既に焼き込まれている場合は、その名前を
    // 記録してそのまま通す。
    // `-s` は `--` より後ろだけを見る。前を見ると、mosh / ssh 自身のオプション（`-s` を
    // 取る形）の引数を tmux 名と取り違える。
    if let sepIdx = words.firstIndex(of: "--") {
      let tail = words[(sepIdx + 1)...]
      if let sIdx = tail.firstIndex(of: "-s"), sIdx + 1 < tail.endIndex {
        return (command, words[sIdx + 1])
      }
      return (command, nil)   // 明示コマンド付きは触らない
    }
    guard
      let alias,
      words.first == "mosh",          // mosh のみ（SSH は ssh_config 側で別対応）
      let host = BKHosts.withHost(alias),
      host.tmuxAutoAttach?.boolValue == true
    else {
      return (command, nil)
    }
    let base = TmuxAutoAttach.sanitizedSessionName(host.tmuxSessionName)
    let name = MTTmuxSession.shared.nameToReturn(forAlias: alias, base: base)
    return ("\(command) -- tmux new -A -s \(name)", name)
  }

  @objc func newShellAction() {
    _newShellAction()
  }

  @objc func closeShellAction() {
    _closeCurrentSpace()
  }

  private func _focusOtherWindowAction() {
    
    var sessions = _activeSessions()
    
    guard
      sessions.count > 1,
      let session = view.window?.windowScene?.session,
      let idx = sessions.firstIndex(of: session)?.advanced(by: 1)
    else  {
      if currentTerm()?.termView.isFocused() == true {
        currentTerm()?.resignInput()
      } else {
        _focusOnShell()
      }
      return
    }

    if
      let shadowWindow = ShadowWindow.shared,
      let shadowScene = shadowWindow.windowScene,
      let window = self.view.window,
      shadowScene == window.windowScene,
      shadowWindow !== window {
      shadowWindow.makeKeyAndVisible()
      shadowWindow.spaceController._focusOnShell()
      return
    }
          
    sessions = sessions.filter { $0.role != .windowExternalDisplayNonInteractive }
    
    let nextSession: UISceneSession
    if idx < sessions.endIndex {
      nextSession = sessions[idx]
    } else {
      nextSession = sessions[0]
    }
    
    if
      let scene = nextSession.scene as? UIWindowScene,
      let delegate = scene.delegate as? SceneDelegate,
      let window = delegate.window,
      let spaceCtrl = window.rootViewController as? SpaceController {

      if window.isKeyWindow {
        spaceCtrl._focusOnShell()
      } else {
        window.makeKeyAndVisible()
      }
    } else {
      UIApplication.shared.requestSceneSessionActivation(nextSession, userActivity: nil, options: nil, errorHandler: nil)
    }
  }
  
  private func _moveToOtherWindowAction() {
    var sessions = _activeSessions()
    
    guard
      sessions.count > 1,
      let session = view.window?.windowScene?.session,
      let idx = sessions.firstIndex(of: session)?.advanced(by: 1),
      let term = currentTerm(),
      _viewportBusy == false
    else  {
        return
    }
    
    if
      let shadowWindow = ShadowWindow.shared,
      let shadowScene = shadowWindow.windowScene,
      let window = self.view.window,
      shadowScene == window.windowScene,
      shadowWindow !== window {

      term.prepareForWindowMove()
      _removeCurrentSpace(attachInput: false, discard: false)   // 移すだけ。捨てない
      shadowWindow.makeKey()
      shadowWindow.spaceController._addTerm(term: term)
      return
    }
          
    sessions = sessions.filter { $0.role != .windowExternalDisplayNonInteractive }
    
    let nextSession: UISceneSession
    if idx < sessions.endIndex {
      nextSession = sessions[idx]
    } else {
      nextSession = sessions[0]
    }
    
    guard
      let nextScene = nextSession.scene as? UIWindowScene,
      let delegate = nextScene.delegate as? SceneDelegate,
      let nextWindow = delegate.window,
      let nextSpaceCtrl = nextWindow.rootViewController as? SpaceController,
      nextSpaceCtrl._viewportBusy == false
    else {
      return
    }


    term.prepareForWindowMove()
    _removeCurrentSpace(attachInput: false, discard: false)   // 移すだけ。捨てない
    nextSpaceCtrl._addTerm(term: term)
    nextWindow.makeKey()
  }
  
  func _toggleKeyCast() {
    BLKDefaults.setKeycasts(!BLKDefaults.isKeyCastsOn())
    BLKDefaults.save()
  }
  
  func _activeSessions() -> [UISceneSession] {
    Array(UIApplication.shared.openSessions)
      .filter({ $0.scene?.activationState == .foregroundActive || $0.scene?.activationState == .foregroundInactive })
      .sorted(by: { $0.persistentIdentifier < $1.persistentIdentifier })
  }
  
  @objc func _newWindowAction() {
    let options = UIWindowScene.ActivationRequestOptions()
    options.requestingScene = self.view.window?.windowScene
    
    UIApplication
      .shared
      .requestSceneSessionActivation(nil,
                                     userActivity: nil,
                                     options: options,
                                     errorHandler: nil)
  }
  
  @objc func _closeWindowAction() {
    guard
      let session = view.window?.windowScene?.session,
      session.role == .windowApplication // Can't close windows on external monitor
    else {
      return
    }
    
    // try to focus on other session before closing
    _focusOtherWindowAction()
    
    UIApplication
      .shared
      .requestSceneSessionDestruction(session,
                                      options: nil,
                                      errorHandler: nil)
  }
  
  @objc func showConfigAction() {
    if let shadowWindow = ShadowWindow.shared,
      view.window == shadowWindow {
      
      _ = currentDevice?.view?.webView.resignFirstResponder()
      
      let spCtrl = shadowWindow.windowScene?.windows.first?.rootViewController as? SpaceController
      spCtrl?.showConfigAction()
      
      return
    }

    DispatchQueue.main.async {
      self.currentTerm()?.resignInput()
      let navCtrl = UINavigationController()
      navCtrl.navigationBar.prefersLargeTitles = true
      let s = SettingsHostingController.createSettings(nav: navCtrl, onDismiss: {
        [weak self] in self?.focusOnShellAction()
      })
      navCtrl.setViewControllers([s], animated: false)
      self.present(navCtrl, animated: true, completion: nil)
    }
  }
  
//  @objc func showWalkthroughAction() {
//    if self.view.window == ShadowWindow.shared {
//      return
//    }
//    DispatchQueue.main.async {
//      _ = KBTracker.shared.input?.resignFirstResponder()
//      let ctrl = UIHostingController(rootView: WalkthroughView(urlHandler: blink_openurl,
//                                                               dismissHandler: { self.dismiss(animated: true) })
//      )
//      ctrl.modalPresentationStyle = .formSheet
//      self.present(ctrl, animated: false)
//    }
//  }
  
  @objc func showSnippetsAction() {
    if let _ = _snippetsVC {
      return
    }
    self.presentSnippetsController()
    if let _ = self._interactiveSpaceController()._blinkMenu {
      self.toggleQuickActionsAction()
    }
  }

  @objc func showScratchAction() {
    if let _ = _snippetsVC {
      return
    }
    self.presentSnippetsControllerWithScratch()
    // if let _ = self._interactiveSpaceController()._blinkMenu {
    //   self.toggleQuickActionsAction()
    // }
  }

  private func _toggleQuickActionActionWith(receiver: SpaceController) {
    if let menu = _blinkMenu {
      _blinkMenu = nil
      UIView.animate(withDuration: 0.15) {
        menu.alpha = 0
      } completion: { _ in
        menu.removeFromSuperview()
      }
    } else {
      let menu = BlinkMenu()
      self.view.addSubview(menu.tapToCloseView)
      
      var ids: [BlinkActionID] = []
      ids.append(contentsOf:  [.snippets, .tabClose, .tabCreate])
      
      if DeviceInfo.shared().hasCorners {
        ids.append(contentsOf:  [.layoutMenu])
      }
      ids.append(contentsOf:  [.toggleLayoutLock, .toggleGeoTrack])
      menu.delegate = receiver;
      menu.build(withIDs: ids, andAppearance: [:])
      _blinkMenu = menu
      self.view.addSubview(menu)
      let size = self.view.frame.size;
      let menuSize = menu.layout(for: size)
      
      let finalMenuFrame = CGRect(x: size.width * 0.5 - menuSize.width * 0.5, y: _overlay.frame.maxY - menuSize.height - 20, width: menuSize.width, height: menuSize.height)
      
      menu.frame = CGRect(origin: CGPoint(x: finalMenuFrame.minX, y: _overlay.frame.maxY + 10), size: finalMenuFrame.size);
      
      UIView.animate(withDuration: 0.25) {
        menu.frame = finalMenuFrame
      }
    }
  }
  
  func _interactiveSpaceController() -> SpaceController {
    if let shadowWin = ShadowWindow.shared,
       self.view.window == shadowWin,
       let mainScreenSession = _activeSessions()
          .first(where: {$0.role == .windowApplication }),
       let delegate = mainScreenSession.scene?.delegate as? SceneDelegate
    {
      return delegate.spaceController
    }
    return self
  }
  
  @objc func toggleQuickActionsAction() {
    _interactiveSpaceController()
      ._toggleQuickActionActionWith(receiver: self)
  }
  
  @objc func toggleGeoTrack() {
    if GeoManager.shared().traking {
      GeoManager.shared().stop()
      return
    }

    let manager = CLLocationManager()
    let status = manager.authorizationStatus
    
    switch status  {
    case .authorizedAlways, .authorizedWhenInUse: break
    case .restricted:
      showAlert(msg: "Geo services are restricted on this device.")
      return
    case .denied:
      showAlert(msg: "Please allow Blink.app to use geo in Settings.app.")
      return
    case .notDetermined:
      GeoManager.shared().authorize()
      return
    @unknown default:
      return
    }
    
    GeoManager.shared().start()
  }
  
  @objc func _geoTrackStateChanged() {
    self.view.setNeedsLayout()
  }
  
  @objc func showWhatsNewAction() {
    if let shadowWindow = ShadowWindow.shared,
      view.window == shadowWindow {

      _ = currentDevice?.view?.webView.resignFirstResponder()

      let spCtrl = shadowWindow.windowScene?.windows.first?.rootViewController as? SpaceController
      spCtrl?.showWhatsNewAction()

      return
    }

    DispatchQueue.main.async {
      self.currentTerm()?.resignInput()
      WhatsNewInfo.setNewVersion()

      let urlString = XCConfig.infoPlistWhatsNewGithubURL()

      if let url = URL(string: urlString) {
        let redirectURL = url.customerTierURL()
        var request = URLRequest(url: redirectURL)
        request.httpMethod = "HEAD"

        URLSession.shared.dataTask(with: request) { _, response, error in
          if error == nil,
             let httpResponse = response as? HTTPURLResponse,
             httpResponse.statusCode == 302,
             let finalURL = response?.url {
            blink_openurl(finalURL)
          } else {
            // Fallback if we cannot get the current announcement
            blink_openurl(URL(string: "https://github.com/blinksh/blink/discussions/categories/announcements")!)
          }
        }.resume()
      }
    }
  }
  
  private func _addTerm(term: TermController, animated: Bool = true) {
    SessionRegistry.shared.track(session: term)
    term.delegate = self
    _viewportsKeys.append(term.meta.key)
    _moveToShell(key: term.meta.key, animated: animated)
  }
  
  private func _moveToShell(idx: Int, animated: Bool = true) {
    guard _viewportsKeys.indices.contains(idx) else {
      return
    }

    let key = _viewportsKeys[idx]
    // ⌘数字で隠したセッションの番号を押しても入れない
    guard !_mtIsHidden(key) else { return }
    
    _moveToShell(key: key, animated: animated)
  }
  
  private func _moveToLastShell(animated: Bool = true) {
    // 見えているタブのうち最後のもの
    guard let idx = _mtVisibleIndex(from: _viewportsKeys.count - 1, step: -1) else { return }
    _moveToShell(idx: idx)
  }
  
  @objc func moveToShell(key: String?) {
    guard
      let key = key,
      let uuidKey = UUID(uuidString: key)
    else {
      return
    }
    _moveToShell(key: uuidKey, animated: true)
  }
  
  /// `_viewportsController.setViewControllers` の唯一の入口。
  ///
  /// UIPageViewController(.scroll) は、アニメーション完了前にもう一度
  /// `setViewControllers` を呼ぶと内部（`_UIQueuingScrollView`）が不整合を起こして
  /// クラッシュする。以前はタブ切替（`_moveToShell`）にだけ再入ガードがあり、
  /// 新規タブ（`_createTerminal`）・タブを閉じる（`_removeCurrentSpace`）は素通しだった。
  /// そのため「切替アニメ中に ×／⌘W／切断／＋／Handoff」が重なると落ちうる。
  /// ここを通して必ず直列化する。
  private func _presentViewport(_ term: TermController,
                                direction: UIPageViewController.NavigationDirection,
                                animated: Bool,
                                completion: ((Bool) -> Void)? = nil) {
    guard !_viewportBusy else {
      // 先に保留していた要求は捨てるが、待っている呼び出し元が止まらないよう完了は返す
      _pendingViewport?.completion?(false)
      _pendingViewport = _PendingViewport(term: term,
                                          direction: direction,
                                          animated: animated,
                                          completion: completion)
      _mtDrainPendingWhenIdle()
      return
    }

    // すでにこのページを表示している場合、UIPageViewController は遷移を行わないため
    // completion が来ない（animated の指定にかかわらず）。待つ理由も無いので、同期で
    // 入れ直して（`_mtCloseSession` が狙っている .scroll のページキャッシュ再構築が目的）
    // その場で完了させる。ここを completion 任せにすると、完了が来ないまま
    // `_spaceControllerAnimating` が立ち続け、以後の表示要求がすべて保留される。
    if (_viewportsController.viewControllers?.first as? TermController)?.meta.key == term.meta.key {
      _viewportsController.setViewControllers([term], direction: direction, animated: false, completion: nil)
      completion?(true)
      return
    }

    _spaceControllerAnimating = true
    // 切替のアニメーション中は指でのスワイプを始めさせない。アニメーション中に
    // スワイプが始まると、UIPageViewController の内部が食い違って落ちる
    // （"Don't know about flushed view"。シミュレータで再現）
    _setPageViewControllerScrollEnabled(false)
    _viewportGeneration += 1
    let generation = _viewportGeneration

    // 保険。UIPageViewController は遷移が起きないと completion を呼ばないことがある
    // （同じページの指定・ビューがウィンドウ階層に無い・背面のシーンなど）。その場合
    // `_spaceControllerAnimating` が立ったままになり、以後の表示要求がすべて保留されて
    // アプリ再起動以外に戻せなくなる。一定時間来なければ自分で後始末する。
    // アニメーションは 0.3 秒前後なので、2 秒待てば本物の完了を追い越すことはない。
    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
      self?._finishPresentViewport(generation: generation, animated: animated,
                                   didComplete: false, completion: completion)
    }

    _viewportsController.setViewControllers([term], direction: direction, animated: animated) { [weak self] didComplete in
      guard let self = self else {
        completion?(didComplete)
        return
      }
      self._finishPresentViewport(generation: generation, animated: animated,
                                  didComplete: didComplete, completion: completion)
    }
  }

  /// 表示要求 1 回ぶんの後始末。UIKit の completion と保険のタイムアウトの
  /// どちらが先に来ても、世代が一致した一方だけが通る（completion は必ず 1 回だけ呼ぶ）。
  private func _finishPresentViewport(generation: Int,
                                     animated: Bool,
                                     didComplete: Bool,
                                     completion: ((Bool) -> Void)?) {
    guard _spaceControllerAnimating, _viewportGeneration == generation else { return }
    _viewportGeneration += 1   // 同じ遷移の 2 度目を弾く
    // 保留分の消化より先に呼び出し元の後始末を通す（_displayHUD など）。
    completion?(didComplete)
    _spaceControllerAnimating = false
    _setPageViewControllerScrollEnabled(canSwitchPages)
    _applyPendingViewportIfNeeded(animated: animated)
  }

  /// アニメーション完了後、保留分を 1 件だけ消化する。
  /// 具体的な表示要求（`_pendingViewport`）を優先し、無ければタブ切替の保留を見る。
  private func _applyPendingViewportIfNeeded(animated: Bool) {
    if let pending = _pendingViewport {
      _pendingViewport = nil
      // 保留している間にそのタブが閉じられていることがある。terminate 済みで registry から
      // 外れた TermController を setViewControllers に渡すと、dataSource と食い違って
      // UIPageViewController が内部不整合を起こす。待っている呼び出し元は止めない。
      guard _viewportsKeys.contains(pending.term.meta.key) else {
        pending.completion?(false)
        _applyPendingMoveIfNeeded(animated: animated)
        return
      }
      _presentViewport(pending.term,
                       direction: pending.direction,
                       animated: pending.animated,
                       completion: pending.completion)
      return
    }
    _applyPendingMoveIfNeeded(animated: animated)
  }

  private func _moveToShell(key: UUID, animated: Bool = true) {
    // すでにそのタブを表示しているなら何もしない。UIPageViewController に「今と同じ
    // ページ」を渡すと遷移が起きず completion が呼ばれないため、`_spaceControllerAnimating`
    // が true のまま戻らず、以後の新規タブ・タブ切替がすべて無音で保留されていた
    // （復帰手段がアプリ再起動しかない）。タブバー・サイドバー・セッション一覧・⌘1〜12 は
    // どれも「今いるタブを選ぶ」操作ができるうえ、タブの「ダブルタップで名前を変更」は
    // 1 打目が必ずここを通るため、普通に使っていて踏む。
    // 画面と `_currentKey` がずれている場合は入れ直したいので、両方そろったときだけ返す。
    if key == _currentKey,
       (_viewportsController.viewControllers?.first as? TermController)?.meta.key == key {
      return
    }

    // アニメーション中の再入を抑止する。連打・スワイプ中のタップは「最後の指定」だけを
    // 完了後に 1 件適用する（last-wins）。切替先の向きは適用時に計算し直したいので、
    // ここは _pendingViewport ではなくキーだけを保留する。
    if _viewportBusy {
      _pendingMoveKey = key
      _mtDrainPendingWhenIdle()
      return
    }

    guard
      let currentKey = _currentKey,
      let currentIdx = _viewportsKeys.firstIndex(of: currentKey),
      let idx = _viewportsKeys.firstIndex(of: key)
    else {
      return
    }

    let term: TermController = SessionRegistry.shared[key]
    // 同上。復元直後など実体が無いキーへ切り替えると、生成された TermController の
    // delegate が空のままになる
    term.delegate = self
    let direction: UIPageViewController.NavigationDirection = currentIdx < idx ? .forward : .reverse

    _presentViewport(term, direction: direction, animated: animated) { [weak self] _ in
      guard let self else { return }
      // アニメーションの最中にこのタブが閉じられていることがある。消えたキーを
      // _currentKey に書くと firstIndex(of:) が常に nil になり、以後タブ切替も
      // タブを閉じる操作も効かなくなる（復帰手段がアプリ再起動しかない）
      guard self._viewportsKeys.contains(term.meta.key) else { return }
      term.resumeIfNeeded()
      self._currentKey = term.meta.key
      self._displayHUD()
      self._refocusCurrentTermSoon()
    }
  }

  /// 閉じたセッションを保留（表示待ち・切替待ち）から外す。
  /// 残したままだと、アニメーション完了後に消えたタブへ切り替えようとしてしまう。
  private func _mtDropPending(for key: UUID) {
    if _pendingViewport?.term.meta.key == key {
      let pending = _pendingViewport
      _pendingViewport = nil
      // 待っている呼び出し元は止めないが、同じターンでは返さない。この時点の
      // `_currentKey` はまだ閉じたキーを指しており、completion の中の `_displayHUD()`
      // などが `currentTerm()` を呼ぶと、SessionRegistry の subscript（無ければ生成する）が
      // 消したはずのセッションを作り直してしまう。呼び出し元が `_currentKey` と
      // `_viewportsKeys` を整え終わってから返す。
      DispatchQueue.main.async { pending?.completion?(false) }
    }
    if _pendingMoveKey == key {
      _pendingMoveKey = nil
    }
  }

  /// アニメーション完了後、保留していた切替先があれば 1 件だけ適用する。
  /// 既に目的のセッションにいる場合（pending == 現在）は何もしない。
  private func _applyPendingMoveIfNeeded(animated: Bool) {
    guard let pending = _pendingMoveKey else { return }
    _pendingMoveKey = nil
    guard pending != _currentKey else { return }
    _moveToShell(key: pending, animated: animated)
  }
  
  private func _advanceShell(by: Int, animated: Bool = true) {
    // 隠したセッションは飛ばす
    guard
      let currentKey = _currentKey,
      let start = _viewportsKeys.firstIndex(of: currentKey)?.advanced(by: by),
      let idx = _mtVisibleIndex(from: start, step: by < 0 ? -1 : 1)
    else {
      return
    }
        
    _moveToShell(idx: idx, animated: animated)
  }
  
  private func _advanceShellCycling(by: Int, animated: Bool = true) {
    guard
      let currentKey = _currentKey,
      _viewportsKeys.count > 1
    else {
      return
    }
    
    // 隠したセッションは飛ばす。端まで行ったら反対の端から探し直す
    let step = by < 0 ? -1 : 1
    if let start = _viewportsKeys.firstIndex(of: currentKey)?.advanced(by: by),
       let idx = _mtVisibleIndex(from: start, step: step) {
      _moveToShell(idx: idx, animated: animated)
      return
    }
    
    if let idx = _mtVisibleIndex(from: by > 0 ? 0 : _viewportsKeys.count - 1, step: step) {
      _moveToShell(idx: idx, animated: animated)
    }
  }
  
}

// MARK: CommandsHUDDelegate
extension SpaceController: CommandsHUDDelegate {
  @objc func currentTerm() -> TermController? {
    if let currentKey = _currentKey {
      return SessionRegistry.shared[currentKey]
    }
    return nil
  }
  
  @objc func spaceController() -> SpaceController? { self }
}

// MARK: SnippetContext

extension SpaceController: SnippetContext {
  
  func _presentSnippetsController(receiver: SpaceController, openScratch: Bool = false) {
    do {
      self.view.window?.makeKeyAndVisible()
      let ctrl = try SnippetsViewController.create(context: receiver, transitionFrame: _blinkMenu?.bounds)
      ctrl.pendingOpenScratch = openScratch
      DispatchQueue.main.async {
        ctrl.view.frame = self.view.bounds
        ctrl.willMove(toParent: self)
        self.view.addSubview(ctrl.view)
        self.addChild(ctrl)
        ctrl.didMove(toParent: self)
        self._snippetsVC = ctrl
        self._isSnipsInputModeActive = true
      }
    } catch {
      self.showAlert(msg: "Could not display Snips: \(error)")
    }
  }

  func presentSnippetsController() {
    _interactiveSpaceController()._presentSnippetsController(receiver: self)
  }

  func presentSnippetsControllerWithScratch() {
    _interactiveSpaceController()._presentSnippetsController(receiver: self, openScratch: true)
  }
  
  func _dismissSnippetsController(ctrl: SpaceController) {
    ctrl.presentedViewController?.dismiss(animated: true)
    ctrl._snippetsVC?.willMove(toParent: nil)
    ctrl._snippetsVC?.view.removeFromSuperview()
    ctrl._snippetsVC?.removeFromParent()
    ctrl._snippetsVC?.didMove(toParent: nil)
    ctrl._snippetsVC = nil
    ctrl._isSnipsInputModeActive = false
  }
  
  func dismissSnippetsController() {
    _dismissSnippetsController(ctrl: _interactiveSpaceController())
    self.focusOnShellAction()
  }
  
  func providerSnippetReceiver() -> (any SnippetReceiver)? {
    self.focusOnShellAction()
    return self.currentDevice
  }

}

// MARK: SceneIntent handlers
extension SpaceController {
  /// Intent / URL スキーム、およびメニューの「タブを作成」から呼ばれる。
  ///
  /// 以前は無条件に `DispatchQueue.main.sync` を通していたが、メニュー
  /// （`BlinkMenu.m` の `BlinkActionTabCreate`）の handler はメインスレッドで
  /// 走るため、そこから main キューへ `sync` すると libdispatch の再入検知で
  /// 「BUG IN CLIENT OF LIBDISPATCH」の SIGTRAP になり即クラッシュしていた
  /// （記録 20261024-160216-632: exceptionType 6 / signal 5）。
  /// 戻り値を使う呼び出し元は無いので、メインなら直に呼び、それ以外は async で渡す。
  @objc func runShellSessionIntent(command: String = "") {
    if Thread.isMainThread {
      _newShellAction(command: command)
    } else {
      DispatchQueue.main.async { [weak self] in
        self?._newShellAction(command: command)
      }
    }
  }

}

// MARK: - シートのスワイプ下げ（ユーザー操作での dismiss）後の再フォーカス（MoshTerm）
extension SpaceController: UIAdaptivePresentationControllerDelegate {
  public func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    // 連鎖提示していない時だけ端末へ戻す
    if presentedViewController == nil {
      _refocusCurrentTermSoon()
    }
  }
}
