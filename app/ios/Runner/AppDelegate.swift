import Flutter
import UIKit
import AVFoundation
import Network
import UniformTypeIdentifiers

@main
@objc class AppDelegate: FlutterAppDelegate, UIDocumentPickerDelegate {
  private var hostChannel: FlutterMethodChannel?
  private var pendingPicker: FlutterResult?
  private var pickerExport = false
  private var pendingScan: FlutterResult?
  private var orientationMask: UIInterfaceOrientationMask = .all
  private let networkMonitor = NWPathMonitor()

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)
    guard let controller = window?.rootViewController as? FlutterViewController else {
      return false
    }
    hostChannel = FlutterMethodChannel(name: "remotedesk/host", binaryMessenger: controller.binaryMessenger)
    hostChannel?.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
    networkMonitor.start(queue: DispatchQueue(label: "RemoteDesk.Network"))
    try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
    try? AVAudioSession.sharedInstance().setActive(true)
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  override func applicationWillResignActive(_ application: UIApplication) {
    hostChannel?.invokeMethod("onHostWindowBlur", arguments: nil)
    super.applicationWillResignActive(application)
  }

  override func application(_ application: UIApplication,
                            supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
    return orientationMask
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "getAppVersion":
      result(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
    case "getDeviceModel": result(UIDevice.current.model)
    case "setKeepScreenOn":
      UIApplication.shared.isIdleTimerDisabled = call.arguments as? Bool ?? false
      result(true)
    case "setSessionActive":
      if call.arguments as? Bool == false { UIApplication.shared.isIdleTimerDisabled = false }
      result(true)
    case "setHighRefreshRate": result(UIScreen.main.maximumFramesPerSecond)
    case "setPointerCapture":
      // iPad hardware pointers use Flutter's normal mouse/trackpad event path.
      result(false)
    case "setHideSystemPointer": result(false)
    case "prepareDirectNetwork":
      result(["boundPhysical": false, "hasInternet": networkMonitor.currentPath.status == .satisfied])
    case "createVideoSurface":
      // Use the common BGRA frame renderer; Android's ANativeWindow is not an iOS texture.
      result(nil)
    case "disposeVideoSurface", "updateVideoSurfaceSize": result(nil)
    case "getHwDecodedFrames": result(0)
    case "setOrientation":
      let landscape = call.arguments as? String == "landscape"
      orientationMask = landscape ? .landscape : .all
      if #available(iOS 16.0, *), let scene = window?.windowScene {
        window?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: orientationMask))
      } else {
        UIDevice.current.setValue(landscape ? UIInterfaceOrientation.landscapeRight.rawValue : UIInterfaceOrientation.portrait.rawValue, forKey: "orientation")
        UIViewController.attemptRotationToDeviceOrientation()
      }
      result(true)
    case "openExternalUrl":
      guard let text = call.arguments as? String, let url = URL(string: text) else {
        result(false); return
      }
      UIApplication.shared.open(url, options: [:]) { result($0) }
    case "scanQr": scanQr(result)
    case "pickFileForUpload", "pickFilesForUpload", "pickFolderForUpload":
      guard pendingPicker == nil else { result(FlutterError(code: "busy", message: "文件选择器已打开", details: nil)); return }
      pendingPicker = result
      pickerExport = false
      let folder = call.method == "pickFolderForUpload"
      let picker = UIDocumentPickerViewController(forOpeningContentTypes: folder ? [.folder] : [.item], asCopy: true)
      picker.allowsMultipleSelection = call.method == "pickFilesForUpload"
      picker.delegate = self
      picker.view.accessibilityIdentifier = folder ? "folder" : "files"
      presenter?.present(picker, animated: true)
    case "exportDownloadedFile", "exportDownloadedFolder":
      guard pendingPicker == nil else { result(false); return }
      guard let args = call.arguments as? [String: Any], let path = args["path"] as? String,
            FileManager.default.fileExists(atPath: path) else { result(false); return }
      pendingPicker = result
      pickerExport = true
      let picker = UIDocumentPickerViewController(forExporting: [URL(fileURLWithPath: path)], asCopy: true)
      picker.delegate = self
      presenter?.present(picker, animated: true)
    default: result(FlutterMethodNotImplemented)
    }
  }

  private var presenter: UIViewController? {
    var current = window?.rootViewController
    while let presented = current?.presentedViewController { current = presented }
    return current
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    let callback = pendingPicker
    pendingPicker = nil
    if pickerExport { callback?(false) } else { callback?(nil) }
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    let callback = pendingPicker
    pendingPicker = nil
    if pickerExport { callback?(true); return }
    do {
      let stage = FileManager.default.temporaryDirectory.appendingPathComponent("rd_stage_" + UUID().uuidString, isDirectory: true)
      try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
      var items = [[String: Any]]()
      for (index, url) in urls.enumerated() {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        // Keep duplicate basenames in separate subdirectories.
        let itemDir = stage.appendingPathComponent(String(index), isDirectory: true)
        try FileManager.default.createDirectory(at: itemDir, withIntermediateDirectories: true)
        let dest = itemDir.appendingPathComponent(url.lastPathComponent)
        try FileManager.default.copyItem(at: url, to: dest)
        let values = try dest.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
        items.append(["path": dest.path, "name": url.lastPathComponent,
                      "isDir": values.isDirectory ?? false, "size": values.fileSize ?? 0])
      }
      if controller.view.accessibilityIdentifier == "folder" {
        callback?(items.first)
      } else {
        callback?(items)
      }
    } catch {
      callback?(FlutterError(code: "file_import", message: error.localizedDescription, details: nil))
    }
  }

  private func scanQr(_ result: @escaping FlutterResult) {
    guard pendingScan == nil else { result(nil); return }
    pendingScan = result
    AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
      DispatchQueue.main.async {
        guard let self = self else { return }
        guard granted else {
          self.pendingScan = nil
          result(FlutterError(code: "camera", message: "请在系统设置允许相机权限", details: nil)); return
        }
        let scanner = PairingQrScanner()
        scanner.onResult = { [weak self] value in
          let callback = self?.pendingScan
          self?.pendingScan = nil
          callback?(value)
        }
        scanner.modalPresentationStyle = .fullScreen
        self.presenter?.present(scanner, animated: true)
      }
    }
  }
}

private class PairingQrScanner: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
  var onResult: ((String?) -> Void)?
  private let session = AVCaptureSession()
  private let captureQueue = DispatchQueue(label: "RemoteDesk.QrCamera")
  private var preview: AVCaptureVideoPreviewLayer?
  private var completed = false

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .black
    guard let camera = AVCaptureDevice.default(for: .video),
          let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input) else {
      finish(nil); return
    }
    session.addInput(input)
    let output = AVCaptureMetadataOutput()
    guard session.canAddOutput(output) else { finish(nil); return }
    session.addOutput(output)
    output.setMetadataObjectsDelegate(self, queue: .main)
    output.metadataObjectTypes = [.qr]
    let layer = AVCaptureVideoPreviewLayer(session: session)
    layer.videoGravity = .resizeAspectFill
    view.layer.addSublayer(layer)
    preview = layer
    let close = UIButton(type: .system)
    close.setTitle("取消扫码", for: .normal)
    close.backgroundColor = UIColor.black.withAlphaComponent(0.65)
    close.tintColor = .white
    close.addTarget(self, action: #selector(cancelScan), for: .touchUpInside)
    close.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(close)
    NSLayoutConstraint.activate([
      close.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
      close.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
      close.widthAnchor.constraint(equalToConstant: 100), close.heightAnchor.constraint(equalToConstant: 44)
    ])
    captureQueue.async { [weak self] in self?.session.startRunning() }
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    preview?.frame = view.bounds
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    captureQueue.async { [weak self] in self?.session.stopRunning() }
    if !completed { completed = true; onResult?(nil) }
  }

  @objc private func cancelScan() { finish(nil) }

  func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
    if let code = objects.first as? AVMetadataMachineReadableCodeObject, let text = code.stringValue { finish(text) }
  }

  private func finish(_ text: String?) {
    guard !completed else { return }
    completed = true
    dismiss(animated: true) { [weak self] in self?.onResult?(text) }
  }
}
