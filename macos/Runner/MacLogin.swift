import AppKit
import WebKit

@MainActor
class MacWebSheet: NSObject, WKUIDelegate, WKNavigationDelegate {
  let web: WKWebView
  private let sheet: NSWindow
  private weak var parent: NSWindow?
  private let status = NSTextField(labelWithString: "")
  private let completion: (String?) -> Void
  private var completed = false

  init(title: String, parent: NSWindow, configuration: WKWebViewConfiguration,
       confirmation: String?, completion: @escaping (String?) -> Void) {
    self.parent = parent
    self.completion = completion
    web = WKWebView(frame: .zero, configuration: configuration)
    sheet = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 790, height: 580),
      styleMask: [.titled], backing: .buffered, defer: false)
    super.init()
    sheet.title = title
    sheet.isReleasedWhenClosed = false
    web.navigationDelegate = self
    web.uiDelegate = self
    let root = NSView()
    sheet.contentView = root
    let cancel = NSButton(title: "取消", target: self, action: #selector(MacWebSheet.cancel))
    cancel.keyEquivalent = "\u{1b}"
    let footer = NSStackView(views: [status, NSView(), cancel])
    footer.orientation = .horizontal
    footer.spacing = 10
    if let confirmation = confirmation {
      footer.addArrangedSubview(NSButton(title: confirmation, target: self, action: #selector(confirm)))
    }
    footer.translatesAutoresizingMaskIntoConstraints = false
    web.translatesAutoresizingMaskIntoConstraints = false
    root.addSubview(web)
    root.addSubview(footer)
    NSLayoutConstraint.activate([
      web.topAnchor.constraint(equalTo: root.topAnchor),
      web.leadingAnchor.constraint(equalTo: root.leadingAnchor),
      web.trailingAnchor.constraint(equalTo: root.trailingAnchor),
      web.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -6),
      footer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
      footer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
      footer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -8),
    ])
  }

  func open(_ url: URL) {
    guard let parent = parent else { finish(nil); return }
    parent.beginSheet(sheet) { [weak self] _ in self?.finish(nil) }
    web.updateUserAgent(for: url)
    web.load(URLRequest(url: url))
  }

  func message(_ text: String) { status.stringValue = text }

  func finish(_ value: String?) {
    guard !completed else { return }
    completed = true
    web.stopLoading()
    if parent?.attachedSheet === sheet { parent?.endSheet(sheet) }
    completion(value)
  }

  @objc private func cancel() { finish(nil) }
  @objc func confirm() {}

  func allows(_ url: URL) -> Bool { url.scheme == "https" }

  func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
               decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
    if action.targetFrame?.isMainFrame == true {
      guard let url = httpURL(action.request.url?.absoluteString), allows(url) else {
        decisionHandler(.cancel); return
      }
      webView.updateUserAgent(for: url)
    }
    decisionHandler(.allow)
  }

  func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
               for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
    if action.targetFrame == nil, let url = httpURL(action.request.url?.absoluteString), allows(url) {
      webView.updateUserAgent(for: url)
      webView.load(action.request)
    }
    return nil
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
    if (error as NSError).code != NSURLErrorCancelled { message("网页未能加载，请重试") }
  }
}

final class MacLogin: MacWebSheet {
  private let site: MacServices.LoginSite
  private var checking = false

  init(site: MacServices.LoginSite, parent: NSWindow, completion: @escaping (String?) -> Void) {
    self.site = site
    super.init(title: site.title, parent: parent, configuration: WKWebViewConfiguration(),
      confirmation: "已登录，连接账号", completion: completion)
  }

  func open() {
    message("请在网站内登录，再确认连接。")
    open(site.page)
  }

  override func confirm() {
    guard !checking else { return }
    checking = true
    MacServices.readCookies(web.configuration.websiteDataStore, url: site.cookieURL) { [weak self] cookies in
      guard let self = self else { return }
      self.checking = false
      if let value = self.site.session(cookies) { self.finish(value) }
      else { self.message("未检测到登录会话，请完成登录后重试。") }
    }
  }
}

final class MacDouyin: MacWebSheet, WKScriptMessageHandler {
  private static let handler = "lightlyDouyinWork"
  let id: String
  private let url: URL
  private var timer: Timer?

  static func accepts(_ url: URL) -> Bool {
    url.scheme == "https" && url.host == "www.douyin.com" && (url.port == nil || url.port == 443) &&
      url.path.range(of: "^/video/[0-9]{8,30}/?$", options: .regularExpression) != nil
  }

  init(id: String, url: URL, script: String, parent: NSWindow, completion: @escaping (String?) -> Void) {
    self.id = id
    self.url = url
    let configuration = WKWebViewConfiguration()
    let bridge = "window.clearDownloadPublishWork = value => window.webkit.messageHandlers.\(Self.handler).postMessage(value);"
    configuration.userContentController.addUserScript(WKUserScript(
      source: bridge + "\n" + script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    super.init(title: "正在读取抖音视频", parent: parent, configuration: configuration,
      confirmation: nil, completion: completion)
    configuration.userContentController.add(self, name: Self.handler)
  }

  func open() {
    message("正在等待作品加载…")
    timer = Timer.scheduledTimer(withTimeInterval: 35, repeats: false) { [weak self] _ in
      DispatchQueue.main.async { self?.finish(nil) }
    }
    open(url)
  }

  override func allows(_ url: URL) -> Bool {
    Self.accepts(url) && url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) ==
      self.url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
  }

  override func finish(_ value: String?) {
    timer?.invalidate()
    timer = nil
    web.configuration.userContentController.removeScriptMessageHandler(forName: Self.handler)
    super.finish(value)
  }

  func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
    guard message.name == Self.handler, message.frameInfo.isMainFrame,
          let source = message.frameInfo.request.url, allows(source),
          let value = message.body as? String, !value.isEmpty, value.utf8.count < 65_536 else { return }
    finish(value)
  }
}
