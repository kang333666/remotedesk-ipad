import 'dart:ffi' as ffi;
import 'dart:io';

typedef _PresentBgraNative = ffi.Int32 Function(
  ffi.Int64 winPtr,
  ffi.Pointer<ffi.Uint8> srcBgra,
  ffi.Int32 width,
  ffi.Int32 height,
);

typedef _PresentBgraDart = int Function(
  int winPtr,
  ffi.Pointer<ffi.Uint8> srcBgra,
  int width,
  int height,
);

/// Direct leaf FFI binding to `libremotedesk_tex.so` (Android `ANativeWindow`)
/// or iOS `Runner` (`IosMetalVideoSurface` `IOSurface`-backed `CVPixelBuffer`).
/// Blits BGRA8888 decoded frames straight into GPU texture memory in <1ms with zero Dart copies.
class NativeSurfaceBridge {
  static NativeSurfaceBridge? _instance;
  static bool _loadAttempted = false;

  final _PresentBgraDart _presentBgra;
  bool lastPresentSkippedForHw = false;

  NativeSurfaceBridge._(this._presentBgra);

  static NativeSurfaceBridge? tryOpen() {
    if (!Platform.isAndroid && !Platform.isIOS) return null;
    if (_instance != null) return _instance;
    if (_loadAttempted) return null;
    _loadAttempted = true;
    try {
      final dylib = Platform.isIOS
          ? ffi.DynamicLibrary.process()
          : ffi.DynamicLibrary.open('libremotedesk_tex.so');
      final fn = dylib
          .lookupFunction<_PresentBgraNative, _PresentBgraDart>(
            'rd_surface_present_bgra',
            isLeaf: true,
          );
      _instance = NativeSurfaceBridge._(fn);
      return _instance;
    } catch (_) {
      return null;
    }
  }

  bool presentBgra({
    required int windowPtr,
    required ffi.Pointer<ffi.Uint8> srcBgra,
    required int width,
    required int height,
  }) {
    if (windowPtr == 0 || srcBgra == ffi.nullptr || width <= 0 || height <= 0) {
      lastPresentSkippedForHw = false;
      return false;
    }
    final rc = _presentBgra(windowPtr, srcBgra, width, height);
    lastPresentSkippedForHw = rc == -4;
    return rc == 0;
  }
}
