import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)
    // The window is seen before Flutter's first frame: the splash's ground
    // (HdsColors.splash). Flutter's own view covers the window and is black
    // unless told otherwise.
    let ground = NSColor(
      srgbRed: 0x0C / 255.0, green: 0x0C / 255.0, blue: 0x0E / 255.0, alpha: 1)
    self.backgroundColor = ground
    flutterViewController.backgroundColor = ground

    RegisterGeneratedPlugins(registry: flutterViewController)

    super.awakeFromNib()
  }
}
