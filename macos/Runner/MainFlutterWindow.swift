import Cocoa
import FlutterMacOS
import WebKit

class MainFlutterWindow: NSWindow {
  private var mermaidBridge: MacMermaidBridge?
  private var windowChannel: FlutterMethodChannel?
  private var windowObservers: [NSObjectProtocol] = []

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)
    self.contentMinSize = NSSize(width: 780, height: 500)
    self.titleVisibility = .hidden

    RegisterGeneratedPlugins(registry: flutterViewController)
    setupNativeChannels(messenger: flutterViewController.engine.binaryMessenger)

    super.awakeFromNib()
  }

  deinit {
    for observer in windowObservers {
      NotificationCenter.default.removeObserver(observer)
    }
    windowObservers.removeAll()
    mermaidBridge?.dispose()
    mermaidBridge = nil
  }

  private func setupNativeChannels(messenger: FlutterBinaryMessenger) {
    let mermaid = MacMermaidBridge()
    self.mermaidBridge = mermaid
    let mermaidChannel = FlutterMethodChannel(
      name: "dev.flstudy/mermaid",
      binaryMessenger: messenger
    )
    mermaidChannel.setMethodCallHandler { [weak mermaid] call, result in
      mermaid?.handle(call: call, result: result)
    }

    let winChannel = FlutterMethodChannel(
      name: "dev.flstudy/window",
      binaryMessenger: messenger
    )
    self.windowChannel = winChannel
    winChannel.setMethodCallHandler { [weak self] call, result in
      self?.handleWindowCall(call: call, result: result)
    }
    observeWindowEvents()
  }

  private func observeWindowEvents() {
    let center = NotificationCenter.default
    let notifyBounds: (Notification) -> Void = { [weak self] _ in
      guard let self = self else { return }
      let isFull = self.styleMask.contains(.fullScreen)
      if isFull || self.isMiniaturized { return }
      let f = self.frame
      self.windowChannel?.invokeMethod(
        "boundsChanged",
        arguments: [
          "x": Double(f.origin.x),
          "y": Double(f.origin.y),
          "w": Double(f.size.width),
          "h": Double(f.size.height),
          "maximized": self.isZoomed,
        ]
      )
    }
    windowObservers.append(
      center.addObserver(forName: NSWindow.didMoveNotification, object: self, queue: .main, using: notifyBounds)
    )
    windowObservers.append(
      center.addObserver(forName: NSWindow.didResizeNotification, object: self, queue: .main, using: notifyBounds)
    )
    windowObservers.append(
      center.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: self, queue: .main) { [weak self] _ in
        self?.windowChannel?.invokeMethod("fullScreenChanged", arguments: ["fullScreen": true])
      }
    )
    windowObservers.append(
      center.addObserver(forName: NSWindow.didExitFullScreenNotification, object: self, queue: .main) { [weak self] _ in
        self?.windowChannel?.invokeMethod("fullScreenChanged", arguments: ["fullScreen": false])
      }
    )
  }

  private func handleWindowCall(call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    switch call.method {
    case "init":
      self.title = "Flstudy"
      if let bounds = args?["bounds"] as? [String: Any] {
        applyBounds(bounds)
      }
      result([
        "fullScreen": self.styleMask.contains(.fullScreen),
        "maximized": self.isZoomed,
      ])
    case "setAlwaysOnTop":
      let enabled = (args?["value"] as? Bool) ?? false
      self.level = enabled ? .floating : .normal
      result(nil)
    case "setOpacity":
      let raw = (args?["value"] as? NSNumber)?.doubleValue ?? 1.0
      let clamped = min(max(raw, 0.3), 1.0)
      self.alphaValue = CGFloat(clamped)
      result(nil)
    case "resetBounds":
      if self.styleMask.contains(.fullScreen) {
        self.toggleFullScreen(nil)
      }
      let w = (args?["w"] as? NSNumber)?.doubleValue ?? 1080.0
      let h = (args?["h"] as? NSNumber)?.doubleValue ?? 760.0
      let targetSize = NSSize(width: max(w, 780.0), height: max(h, 500.0))
      var frame = self.frame
      frame.size = targetSize
      self.setFrame(frame, display: true, animate: true)
      self.center()
      let f = self.frame
      result([
        "x": Double(f.origin.x),
        "y": Double(f.origin.y),
        "w": Double(f.size.width),
        "h": Double(f.size.height),
        "maximized": false,
      ])
    case "toggleFullScreen":
      self.toggleFullScreen(nil)
      result(nil)
    case "exitFullScreen":
      if self.styleMask.contains(.fullScreen) {
        self.toggleFullScreen(nil)
      }
      result(nil)
    case "toggleMaximize":
      if self.styleMask.contains(.fullScreen) {
        self.toggleFullScreen(nil)
      } else {
        self.zoom(nil)
      }
      result(nil)
    case "minimize":
      self.miniaturize(nil)
      result(nil)
    case "showAndFocus":
      if self.isMiniaturized {
        self.deminiaturize(nil)
      }
      self.makeKeyAndOrderFront(nil)
      NSApp.activate(ignoringOtherApps: true)
      result(nil)
    case "close":
      self.performClose(nil)
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func applyBounds(_ bounds: [String: Any]) {
    guard
      let x = (bounds["x"] as? NSNumber)?.doubleValue,
      let y = (bounds["y"] as? NSNumber)?.doubleValue,
      let w = (bounds["w"] as? NSNumber)?.doubleValue,
      let h = (bounds["h"] as? NSNumber)?.doubleValue,
      w >= 780, h >= 500
    else {
      return
    }
    let rect = NSRect(x: x, y: y, width: w, height: h)
    let centerPoint = NSPoint(x: rect.midX, y: rect.midY)
    let onScreen = NSScreen.screens.contains { $0.visibleFrame.contains(centerPoint) }
    if onScreen {
      self.setFrame(rect, display: true)
    } else {
      self.center()
    }
  }
}

/// 离屏 WKWebView Mermaid 离线渲染桥接，复用应用内置 assets/mermaid/render.html。
private final class MacMermaidBridge: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
  private struct RenderRequest {
    let id: String
    let source: String
    let dark: Bool
    let hostDir: String
    let result: FlutterResult
  }

  private var webView: WKWebView?
  private var loadedHostDir: String?
  private var pageReady = false
  private var pendingReadyRequest: RenderRequest?
  private var activeRequest: RenderRequest?
  private var timeoutWorkItem: DispatchWorkItem?

  func handle(call: FlutterMethodCall, result: @escaping FlutterResult) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else {
        result(["error": "Mermaid 渲染引擎已释放"])
        return
      }
      switch call.method {
      case "checkStatus":
        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        result("WKWebView（macOS \(osVer.majorVersion).\(osVer.minorVersion)）")
      case "render":
        guard
          let args = call.arguments as? [String: Any],
          let id = args["id"] as? String, !id.isEmpty,
          let source = args["source"] as? String,
          let hostDir = args["hostDir"] as? String, !hostDir.isEmpty
        else {
          result(["error": "Mermaid 渲染参数缺失"])
          return
        }
        let dark = (args["dark"] as? Bool) ?? false
        self.enqueueRender(RenderRequest(id: id, source: source, dark: dark, hostDir: hostDir, result: result))
      case "dispose":
        self.dispose()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private func enqueueRender(_ req: RenderRequest) {
    let hostURL = URL(fileURLWithPath: req.hostDir, isDirectory: true)
    let htmlURL = hostURL.appendingPathComponent("render.html")
    guard FileManager.default.fileExists(atPath: htmlURL.path) else {
      req.result(["error": "缺少离线 Mermaid 渲染资源"])
      return
    }
    if activeRequest != nil || pendingReadyRequest != nil {
      req.result(["error": "Mermaid 渲染队列繁忙"])
      return
    }

    let wv = ensureWebView()
    if pageReady && loadedHostDir == req.hostDir {
      dispatchRender(wv, req: req)
    } else {
      pendingReadyRequest = req
      scheduleTimeout(id: req.id, seconds: 14.0, message: "Mermaid 渲染引擎初始化超时")
      if loadedHostDir != req.hostDir {
        pageReady = false
        loadedHostDir = req.hostDir
        wv.loadFileURL(htmlURL, allowingReadAccessTo: hostURL)
      }
    }
  }

  private func ensureWebView() -> WKWebView {
    if let existing = webView { return existing }
    let controller = WKUserContentController()
    controller.add(self, name: "mermaid")
    let config = WKWebViewConfiguration()
    config.userContentController = controller
    config.websiteDataStore = .nonPersistent()
    let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 900), configuration: config)
    wv.navigationDelegate = self
    self.webView = wv
    self.loadedHostDir = nil
    self.pageReady = false
    return wv
  }

  private func dispatchRender(_ wv: WKWebView, req: RenderRequest) {
    activeRequest = req
    scheduleTimeout(id: req.id, seconds: 12.0, message: "Mermaid 渲染超时（12 秒）")
    let payload: [String: Any] = [
      "type": "render",
      "id": req.id,
      "source": req.source,
      "dark": req.dark,
    ]
    guard
      let jsonData = try? JSONSerialization.data(withJSONObject: payload, options: []),
      let jsonText = String(data: jsonData, encoding: .utf8),
      let quotedData = try? JSONSerialization.data(withJSONObject: [jsonText], options: []),
      let quotedArray = String(data: quotedData, encoding: .utf8)
    else {
      clearActive()
      req.result(["error": "Mermaid 请求序列化失败"])
      return
    }
    // quotedArray is `["{...}"]`; passing `quotedArray[0]` safely avoids JS string escaping bugs.
    let js = "window.__renderMermaid((\(quotedArray))[0]);"
    wv.evaluateJavaScript(js) { [weak self] _, error in
      guard let self = self, let error = error else { return }
      if self.activeRequest?.id == req.id {
        self.clearActive()
        req.result(["error": "Mermaid 脚本执行失败：\(error.localizedDescription)"])
      }
    }
  }

  private func scheduleTimeout(id: String, seconds: TimeInterval, message: String) {
    timeoutWorkItem?.cancel()
    let item = DispatchWorkItem { [weak self] in
      guard let self = self else { return }
      if let active = self.activeRequest, active.id == id {
        self.activeRequest = nil
        self.timeoutWorkItem = nil
        active.result(["error": message])
      } else if let pending = self.pendingReadyRequest, pending.id == id {
        self.pendingReadyRequest = nil
        self.timeoutWorkItem = nil
        pending.result(["error": message])
      }
    }
    timeoutWorkItem = item
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
  }

  private func clearActive() {
    timeoutWorkItem?.cancel()
    timeoutWorkItem = nil
    activeRequest = nil
  }

  func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
    guard
      let raw = message.body as? String,
      let data = raw.data(using: .utf8),
      let obj = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any]
    else {
      return
    }
    if (obj["type"] as? String) == "ready" {
      pageReady = true
      if let pending = pendingReadyRequest, let wv = webView {
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        pendingReadyRequest = nil
        dispatchRender(wv, req: pending)
      }
      return
    }

    guard let current = activeRequest, (obj["id"] as? String) == current.id else { return }
    clearActive()
    if let err = obj["error"] as? String, !err.isEmpty {
      current.result(["error": err])
    } else if let png = obj["png"] as? String, !png.isEmpty {
      current.result(["png": png])
    } else if let svg = obj["svg"] as? String, !svg.isEmpty {
      current.result(["svg": svg])
    } else {
      current.result(["error": "Mermaid 未返回图像数据"])
    }
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    if let pending = pendingReadyRequest {
      timeoutWorkItem?.cancel()
      timeoutWorkItem = nil
      pendingReadyRequest = nil
      pending.result(["error": "离线 Mermaid 页面加载失败：\(error.localizedDescription)"])
    }
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
    if let pending = pendingReadyRequest {
      timeoutWorkItem?.cancel()
      timeoutWorkItem = nil
      pendingReadyRequest = nil
      pending.result(["error": "离线 Mermaid 页面加载失败：\(error.localizedDescription)"])
    }
  }

  func dispose() {
    timeoutWorkItem?.cancel()
    timeoutWorkItem = nil
    pendingReadyRequest?.result(["error": "Mermaid 渲染引擎已释放"])
    pendingReadyRequest = nil
    activeRequest?.result(["error": "Mermaid 渲染引擎已释放"])
    activeRequest = nil
    webView?.configuration.userContentController.removeScriptMessageHandler(forName: "mermaid")
    webView?.navigationDelegate = nil
    webView?.stopLoading()
    webView = nil
    loadedHostDir = nil
    pageReady = false
  }
}
