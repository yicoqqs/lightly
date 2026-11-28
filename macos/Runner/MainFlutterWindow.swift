import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var browser: MacBrowser?
  private var services: MacServices?
  private var closingWindow = false

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    let messenger = flutterViewController.engine.binaryMessenger
    browser = MacBrowser(window: self, host: flutterViewController.view, messenger: messenger)
    services = MacServices(window: self, messenger: messenger)

    super.awakeFromNib()
    standardWindowButton(.closeButton)?.target = self
    standardWindowButton(.closeButton)?.action = #selector(performClose(_:))
  }

  override func performClose(_ sender: Any?) {
    guard let browser = browser else {
      super.performClose(sender)
      return
    }
    guard !closingWindow else { return }
    closingWindow = true
    browser.prepareForWindowClose { [weak self] in
      self?.finishClosingWindow()
    }
  }

  private func finishClosingWindow() {
    closingWindow = false
    super.performClose(nil)
  }
}
