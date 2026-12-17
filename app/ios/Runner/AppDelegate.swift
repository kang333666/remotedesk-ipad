import Flutter
import UIKit
import AVFoundation
import CoreVideo
import Network
import UniformTypeIdentifiers

private final class IosMetalSurfaceRegistry {
  static let shared = IosMetalSurfaceRegistry()
  private let lock = NSLock()
  private var surfaces: [Int64: IosMetalVideoSurface] = [:]

  func register(_ surface: IosMetalVideoSurface, id: Int64) {
    lock.lock()
    surfaces[id] = surface
    lock.unlock()
  }

  func get(_ id: Int64) -> IosMetalVideoSurface? {
    lock.lock()
    let found = surfaces[id]
    lock.unlock()
    return found
  }

  @discardableResult
  func remove(_ id: Int64) -> IosMetalVideoSurface? {
    lock.lock()
    let removed = surfaces.removeValue(forKey: id)
    lock.unlock()
    removed?.dispose()
    return removed
  }

  func removeAll() -> [Int64] {
    lock.lock()
    let ids = Array(surfaces.keys)
    let all = Array(surfaces.values)
    surfaces.removeAll()
    lock.unlock()
    for s in all {
      s.dispose()
    }
    return ids
  }
}

private final class IosMetalVideoSurface: NSObject, FlutterTexture {
  private let lock = NSLock()
  private weak var registry: FlutterTextureRegistry?
  fileprivate var textureId: Int64 = 0
  // Triple-buffered IOSurface ring prevents Metal rasterizer read/write tearing at 60/120Hz.
  private var buffers: [CVPixelBuffer?] = [nil, nil, nil]
  private var frontIndex: Int = 0
  private var hasValidFrame: Bool = false
  private var disposed: Bool = false
  private var notifyScheduled: Bool = false
  private var decodedFrames: Int = 0

  init(registry: FlutterTextureRegistry, width: Int, height: Int) {
    self.registry = registry
    super.init()
    let w = max(16, width)
    let h = max(16, height)
    for slot in 0..<3 {
      _ = ensureBuffer(slot: slot, width: w, height: h)
    }
  }

  func dispose() {
    lock.lock()
    disposed = true
    hasValidFrame = false
    textureId = 0
    buffers = [nil, nil, nil]
    lock.unlock()
  }

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    lock.lock()
    defer { lock.unlock() }
    guard !disposed, hasValidFrame, let front = buffers[frontIndex] else {
      return nil
    }
    return Unmanaged.passRetained(front)
  }

  func currentFrameCount() -> Int {
    lock.lock()
    let count = decodedFrames
    lock.unlock()
    return count
  }

  private func ensureBuffer(slot: Int, width: Int, height: Int) -> CVPixelBuffer? {
    if let existing = buffers[slot],
       CVPixelBufferGetWidth(existing) == width,
       CVPixelBufferGetHeight(existing) == height {
      return existing
    }
    let attrs: [CFString: Any] = [
      kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
      kCVPixelBufferMetalCompatibilityKey: true,
      kCVPixelBufferCGImageCompatibilityKey: true,
    ]
    var created: CVPixelBuffer?
    let status = CVPixelBufferCreate(
      kCFAllocatorDefault,
      width,
      height,
      kCVPixelFormatType_32BGRA,
      attrs as CFDictionary,
      &created
    )
    guard status == kCVReturnSuccess, let pb = created else {
      return nil
    }
    buffers[slot] = pb
    return pb
  }

  func presentBgra(src: UnsafePointer<UInt8>, width: Int, height: Int) -> Bool {
    guard width > 0, height > 0 else { return false }
    lock.lock()
    if disposed {
      lock.unlock()
      return false
    }
    let backIndex = (frontIndex + 1) % 3
    guard let back = ensureBuffer(slot: backIndex, width: width, height: height) else {
      lock.unlock()
      return false
    }
    guard CVPixelBufferLockBaseAddress(back, []) == kCVReturnSuccess else {
      lock.unlock()
      return false
    }
    if let dstBase = CVPixelBufferGetBaseAddress(back) {
      let dstStride = CVPixelBufferGetBytesPerRow(back)
      let srcRowBytes = width * 4
      if dstStride == srcRowBytes {
        memcpy(dstBase, src, srcRowBytes * height)
      } else {
        let dstBytes = dstBase.assumingMemoryBound(to: UInt8.self)
        for row in 0..<height {
          memcpy(dstBytes.advanced(by: row * dstStride), src.advanced(by: row * srcRowBytes), srcRowBytes)
        }
      }
    }
    CVPixelBufferUnlockBaseAddress(back, [])
    frontIndex = backIndex
    hasValidFrame = true
    decodedFrames &+= 1
    let shouldNotify = !notifyScheduled
    if shouldNotify {
      notifyScheduled = true
    }
    let texId = textureId
    let reg = registry
    lock.unlock()

    if shouldNotify && texId > 0 {
      DispatchQueue.main.async { [weak self, weak reg] in
        self?.clearNotifyFlag()
        reg?.textureFrameAvailable(texId)
      }
    }
    return true
  }

  private func clearNotifyFlag() {
    lock.lock()
    notifyScheduled = false
    lock.unlock()
  }
}

@_cdecl("rd_surface_present_bgra")
public func rdSurfacePresentBgra(
  _ winPtr: Int64,
  _ srcBgra: UnsafePointer<UInt8>?,
  _ width: Int32,
  _ height: Int32
) -> Int32 {
  guard winPtr != 0, let src = srcBgra, width > 0, height > 0 else {
    return -1
  }
  guard let surface = IosMetalSurfaceRegistry.shared.get(winPtr) else {
    return -2
  }
  return surface.presentBgra(src: src, width: Int(width), height: Int(height)) ? 0 : -3
}

@main
@objc class AppDelegate: FlutterAppDelegate, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
  private var hostChannel: FlutterMethodChannel?
  private weak var textureRegistry: FlutterTextureRegistry?
  private var activeSurfaceId: Int64 = 0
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
    textureRegistry = controller.engine?.textureRegistry
    hostChannel = FlutterMethodChannel(name: "remotedesk/host", binaryMessenger: controller.binaryMessenger)
    hostChannel?.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
    networkMonitor.start(queue: DispatchQueue(label: "RemoteDesk.Network"))
    DispatchQueue.global(qos: .utility).async {
      let fm = FileManager.default
      if let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
        try? fm.removeItem(at: caches.appendingPathComponent("ota", isDirectory: true))
      }
      let tmp = fm.temporaryDirectory
      if let items = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) {
        for item in items where item.lastPathComponent.hasPrefix("rd_stage_") {
          try? fm.removeItem(at: item)
        }
      }
    }
    try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
    try? AVAudioSession.sharedInstance().setActive(true)
    let launched = super.application(application, didFinishLaunchingWithOptions: launchOptions)
    if textureRegistry == nil {
      textureRegistry = controller.engine?.textureRegistry
    }
    return launched
  }

  override func applicationWillResignActive(_ application: UIApplication) {
    hostChannel?.invokeMethod("onHostWindowBlur", arguments: nil)
    super.applicationWillResignActive(application)
  }

  override func applicationWillTerminate(_ application: UIApplication) {
    let ids = IosMetalSurfaceRegistry.shared.removeAll()
    for id in ids {
      textureRegistry?.unregisterTexture(id)
    }
    activeSurfaceId = 0
    super.applicationWillTerminate(application)
  }

  override func application(_ application: UIApplication,
                            supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
    return orientationMask
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "getAppVersion":
      result(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
    case "getDeviceModel":
      result("\(UIDevice.current.model) (\(UIDevice.current.systemName) \(UIDevice.current.systemVersion))")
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
      if textureRegistry == nil {
        textureRegistry = (window?.rootViewController as? FlutterViewController)?.engine?.textureRegistry
      }
      guard let reg = textureRegistry else {
        result(nil)
        return
      }
      let args = call.arguments as? [String: Any]
      let initW = max(16, (args?["width"] as? NSNumber)?.intValue ?? 1920)
      let initH = max(16, (args?["height"] as? NSNumber)?.intValue ?? 1080)
      let surface = IosMetalVideoSurface(registry: reg, width: initW, height: initH)
      let texId = reg.register(surface)
      surface.textureId = texId
      IosMetalSurfaceRegistry.shared.register(surface, id: texId)
      activeSurfaceId = texId
      result(["textureId": texId, "windowPtr": texId])
    case "disposeVideoSurface":
      if let idNum = call.arguments as? NSNumber {
        let texId = idNum.int64Value
        IosMetalSurfaceRegistry.shared.remove(texId)
        if activeSurfaceId == texId { activeSurfaceId = 0 }
        let reg = textureRegistry
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
          reg?.unregisterTexture(texId)
        }
      }
      result(true)
    case "updateVideoSurfaceSize":
      result(true)
    case "getHwDecodedFrames":
      if activeSurfaceId != 0, let surf = IosMetalSurfaceRegistry.shared.get(activeSurfaceId) {
        result(surf.currentFrameCount())
      } else {
        result(0)
      }
    case "setOrientation":
      let landscape = call.arguments as? String == "landscape"
      orientationMask = landscape ? .landscape : .all
      if #available(iOS 16.0, *), let scene = window?.windowScene {
        window?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: orientationMask)) { _ in }
      } else {
        UIDevice.current.setValue(landscape ? UIInterfaceOrientation.landscapeRight.rawValue : UIInterfaceOrientation.portrait.rawValue, forKey: "orientation")
        UIViewController.attemptRotationToDeviceOrientation()
      }
      result(true)
    case "prepareOtaIpaPath":
      let fm = FileManager.default
      let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
      let otaDir = caches.appendingPathComponent("ota", isDirectory: true)
      try? fm.removeItem(at: otaDir)
      do {
        try fm.createDirectory(at: otaDir, withIntermediateDirectories: true)
        result(otaDir.appendingPathComponent("RemoteDesk.ipa").path)
      } catch {
        result("")
      }
    case "shareOtaIpa":
      guard let rawPath = call.arguments as? String, !rawPath.isEmpty,
            FileManager.default.fileExists(atPath: rawPath),
            let host = presenter else {
        result("missing_file")
        return
      }
      let fileUrl = URL(fileURLWithPath: rawPath)
      let activity = UIActivityViewController(activityItems: [fileUrl], applicationActivities: nil)
      if let pop = activity.popoverPresentationController {
        pop.sourceView = host.view
        pop.sourceRect = CGRect(x: host.view.bounds.midX, y: host.view.bounds.midY, width: 1, height: 1)
        pop.permittedArrowDirections = []
      }
      host.present(activity, animated: true) {
        result("share_launched")
      }
    case "openExternalUrl":
      guard let text = call.arguments as? String, let url = URL(string: text) else {
        result(false); return
      }
      UIApplication.shared.open(url, options: [:]) { result($0) }
    case "scanQr": scanQr(result)
    case "pickFileForUpload", "pickFilesForUpload", "pickFolderForUpload":
      guard pendingPicker == nil else { result(FlutterError(code: "busy", message: "文件选择器已打开", details: nil)); return }
      guard let host = presenter else { result(nil); return }
      pendingPicker = result
      pickerExport = false
      let folder = call.method == "pickFolderForUpload"
      let picker = UIDocumentPickerViewController(forOpeningContentTypes: folder ? [.folder] : [.item], asCopy: true)
      picker.allowsMultipleSelection = call.method == "pickFilesForUpload"
      picker.delegate = self
      picker.presentationController?.delegate = self
      picker.view.accessibilityIdentifier = folder ? "folder" : "files"
      host.present(picker, animated: true)
    case "exportDownloadedFile", "exportDownloadedFolder":
      guard pendingPicker == nil else { result(false); return }
      guard let args = call.arguments as? [String: Any], let path = args["path"] as? String,
            FileManager.default.fileExists(atPath: path),
            let host = presenter else { result(false); return }
      pendingPicker = result
      pickerExport = true
      let picker = UIDocumentPickerViewController(forExporting: [URL(fileURLWithPath: path)], asCopy: true)
      picker.delegate = self
      picker.presentationController?.delegate = self
      host.present(picker, animated: true)
    default: result(FlutterMethodNotImplemented)
    }
  }

  private var presenter: UIViewController? {
    var current = window?.rootViewController
    while let presented = current?.presentedViewController { current = presented }
    return current
  }

  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    if let callback = pendingPicker {
      pendingPicker = nil
      if pickerExport { callback(false) } else { callback(nil) }
    }
    if let scanCb = pendingScan {
      pendingScan = nil
      scanCb(nil)
    }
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
        scanner.presentationController?.delegate = self
        guard let host = self.presenter else {
          self.pendingScan = nil
          result(nil)
          return
        }
        host.present(scanner, animated: true)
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
