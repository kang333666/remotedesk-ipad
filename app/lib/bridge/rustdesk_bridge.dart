// ignore_for_file: non_constant_identifier_names, camel_case_types

import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:ffi/ffi.dart' as pkg_ffi;
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart';
import 'package:uuid/uuid.dart';

typedef DartPostCObject = ffi.Pointer<
    ffi.NativeFunction<ffi.Bool Function(ffi.Int64, ffi.Pointer<ffi.Void>)>>;

sealed class RdUiEvent {
  const RdUiEvent();
}

class RdEventJson extends RdUiEvent {
  final String jsonText;
  const RdEventJson(this.jsonText);
}

class RdEventRgba extends RdUiEvent {
  final int display;
  const RdEventRgba(this.display);
}

class RdEventTexture extends RdUiEvent {
  final int display;
  final bool gpuTexture;
  const RdEventTexture(this.display, this.gpuTexture);
}

class RdEventCursor extends RdUiEvent {
  final String id;
  final int hotx;
  final int hoty;
  final int width;
  final int height;
  final Uint8List colors;

  const RdEventCursor({
    required this.id,
    required this.hotx,
    required this.hoty,
    required this.width,
    required this.height,
    required this.colors,
  });
}

final class wire_uint_8_list extends ffi.Struct {
  external ffi.Pointer<ffi.Uint8> ptr;

  @ffi.Int32()
  external int len;
}

final class wire_int_32_list extends ffi.Struct {
  external ffi.Pointer<ffi.Int32> ptr;

  @ffi.Int32()
  external int len;
}

typedef _RgbaNative = ffi.Pointer<ffi.Uint8> Function(
    ffi.Pointer<pkg_ffi.Utf8>, ffi.UintPtr);
typedef _RgbaDart = ffi.Pointer<ffi.Uint8> Function(
    ffi.Pointer<pkg_ffi.Utf8>, int);

class RustDeskWire extends FlutterRustBridgeWireBase {
  final ffi.DynamicLibrary _dylib;

  RustDeskWire(this._dylib);

  late final wire_main_get_data_dir_ios = _dylib.lookupFunction<
      WireSyncReturn Function(ffi.Pointer<wire_uint_8_list>),
      WireSyncReturn Function(ffi.Pointer<wire_uint_8_list>)>('wire_main_get_data_dir_ios');

  late final wire_session_send_clipboard_text = _dylib.lookupFunction<
      ffi.Void Function(ffi.Int64, ffi.Pointer<wire_uint_8_list>, ffi.Pointer<wire_uint_8_list>),
      void Function(int, ffi.Pointer<wire_uint_8_list>, ffi.Pointer<wire_uint_8_list>)>('wire_session_send_clipboard_text');

  late final _initFrbPtr = _dylib.lookup<
      ffi.NativeFunction<ffi.IntPtr Function(ffi.Pointer<ffi.Void>)>>(
    'init_frb_dart_api_dl',
  );
  late final init_frb_dart_api_dl =
      _initFrbPtr.asFunction<int Function(ffi.Pointer<ffi.Void>)>();

  late final _storePostPtr = _dylib.lookup<
      ffi.NativeFunction<ffi.Void Function(DartPostCObject)>>(
    'store_dart_post_cobject',
  );
  @override
  void store_dart_post_cobject(DartPostCObject ptr) =>
      _storePostPtr.asFunction<void Function(DartPostCObject)>()(ptr);

  late final _getDartObjPtr = _dylib
      .lookup<ffi.NativeFunction<ffi.Handle Function(ffi.UintPtr)>>(
        'get_dart_object',
      )
      .asFunction<Object Function(int)>();
  @override
  Object get_dart_object(int ptr) => _getDartObjPtr(ptr);

  late final _dropDartObjPtr = _dylib
      .lookup<ffi.NativeFunction<ffi.Void Function(ffi.UintPtr)>>(
        'drop_dart_object',
      )
      .asFunction<void Function(int)>();
  @override
  void drop_dart_object(int ptr) => _dropDartObjPtr(ptr);

  late final _newDartOpaquePtr = _dylib
      .lookup<ffi.NativeFunction<ffi.UintPtr Function(ffi.Handle)>>(
        'new_dart_opaque',
      )
      .asFunction<int Function(Object)>();
  @override
  int new_dart_opaque(Object obj) => _newDartOpaquePtr(obj);

  late final _freeSyncPtr = _dylib
      .lookup<ffi.NativeFunction<ffi.Void Function(WireSyncReturn)>>(
        'free_WireSyncReturn',
      )
      .asFunction<void Function(WireSyncReturn)>();
  @override
  void free_WireSyncReturn(WireSyncReturn val) => _freeSyncPtr(val);

  late final new_uint_8_list_0 = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Pointer<wire_uint_8_list> Function(ffi.Int32)>>(
        'new_uint_8_list_0',
      )
      .asFunction<ffi.Pointer<wire_uint_8_list> Function(int)>();

  late final new_int_32_list_0 = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Pointer<wire_int_32_list> Function(ffi.Int32)>>(
        'new_int_32_list_0',
      )
      .asFunction<ffi.Pointer<wire_int_32_list> Function(int)>();

  late final session_get_rgba = _dylib
      .lookup<ffi.NativeFunction<_RgbaNative>>('session_get_rgba')
      .asFunction<_RgbaDart>();

  // Global / Main exports
  late final wire_start_global_event_stream = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(ffi.Int64, ffi.Pointer<wire_uint_8_list>)>>(
        'wire_start_global_event_stream',
      )
      .asFunction<void Function(int, ffi.Pointer<wire_uint_8_list>)>();

  late final wire_main_device_id = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(ffi.Int64, ffi.Pointer<wire_uint_8_list>)>>(
        'wire_main_device_id',
      )
      .asFunction<void Function(int, ffi.Pointer<wire_uint_8_list>)>();

  late final wire_main_device_name = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(ffi.Int64, ffi.Pointer<wire_uint_8_list>)>>(
        'wire_main_device_name',
      )
      .asFunction<void Function(int, ffi.Pointer<wire_uint_8_list>)>();

  late final wire_main_set_home_dir = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(ffi.Int64, ffi.Pointer<wire_uint_8_list>)>>(
        'wire_main_set_home_dir',
      )
      .asFunction<void Function(int, ffi.Pointer<wire_uint_8_list>)>();

  late final wire_main_init = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(
                ffi.Int64,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Pointer<wire_uint_8_list>,
              )>>(
        'wire_main_init',
      )
      .asFunction<
          void Function(
            int,
            ffi.Pointer<wire_uint_8_list>,
            ffi.Pointer<wire_uint_8_list>,
          )>();

  late final wire_main_stop_service = _dylib
      .lookup<ffi.NativeFunction<ffi.Void Function(ffi.Int64)>>(
        'wire_main_stop_service',
      )
      .asFunction<void Function(int)>();

  late final wire_main_set_option = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(
                ffi.Int64,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Pointer<wire_uint_8_list>,
              )>>(
        'wire_main_set_option',
      )
      .asFunction<
          void Function(
            int,
            ffi.Pointer<wire_uint_8_list>,
            ffi.Pointer<wire_uint_8_list>,
          )>();

  late final wire_main_get_option_sync = _dylib
      .lookup<
          ffi.NativeFunction<
              WireSyncReturn Function(ffi.Pointer<wire_uint_8_list>)>>(
        'wire_main_get_option_sync',
      )
      .asFunction<WireSyncReturn Function(ffi.Pointer<wire_uint_8_list>)>();

  late final wire_main_set_options = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(ffi.Int64, ffi.Pointer<wire_uint_8_list>)>>(
        'wire_main_set_options',
      )
      .asFunction<void Function(int, ffi.Pointer<wire_uint_8_list>)>();

  late final wire_main_get_options_sync = _dylib
      .lookup<ffi.NativeFunction<WireSyncReturn Function()>>(
        'wire_main_get_options_sync',
      )
      .asFunction<WireSyncReturn Function()>();

  late final wire_main_get_connect_status = _dylib
      .lookup<ffi.NativeFunction<ffi.Void Function(ffi.Int64)>>(
        'wire_main_get_connect_status',
      )
      .asFunction<void Function(int)>();

  // Session exports
  late final wire_session_add_sync = _dylib
      .lookup<
          ffi.NativeFunction<
              WireSyncReturn Function(
                ffi.Pointer<wire_uint_8_list>,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Bool,
                ffi.Bool,
                ffi.Bool,
                ffi.Bool,
                ffi.Bool,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Bool,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Bool,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Pointer<wire_uint_8_list>,
              )>>(
        'wire_session_add_sync',
      )
      .asFunction<
          WireSyncReturn Function(
            ffi.Pointer<wire_uint_8_list>,
            ffi.Pointer<wire_uint_8_list>,
            bool,
            bool,
            bool,
            bool,
            bool,
            ffi.Pointer<wire_uint_8_list>,
            bool,
            ffi.Pointer<wire_uint_8_list>,
            bool,
            ffi.Pointer<wire_uint_8_list>,
            ffi.Pointer<wire_uint_8_list>,
          )>();

  late final wire_session_start = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(
                ffi.Int64,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Pointer<wire_uint_8_list>,
              )>>(
        'wire_session_start',
      )
      .asFunction<
          void Function(
            int,
            ffi.Pointer<wire_uint_8_list>,
            ffi.Pointer<wire_uint_8_list>,
          )>();

  late final wire_session_login = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(
                ffi.Int64,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Bool,
              )>>(
        'wire_session_login',
      )
      .asFunction<
          void Function(
            int,
            ffi.Pointer<wire_uint_8_list>,
            ffi.Pointer<wire_uint_8_list>,
            ffi.Pointer<wire_uint_8_list>,
            ffi.Pointer<wire_uint_8_list>,
            bool,
          )>();

  late final wire_session_close = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(ffi.Int64, ffi.Pointer<wire_uint_8_list>)>>(
        'wire_session_close',
      )
      .asFunction<void Function(int, ffi.Pointer<wire_uint_8_list>)>();

  late final wire_session_reconnect = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(
                ffi.Int64,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Bool,
              )>>(
        'wire_session_reconnect',
      )
      .asFunction<void Function(int, ffi.Pointer<wire_uint_8_list>, bool)>();

  late final wire_session_set_size = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(
                ffi.Int64,
                ffi.Pointer<wire_uint_8_list>,
                ffi.UintPtr,
                ffi.UintPtr,
                ffi.UintPtr,
              )>>(
        'wire_session_set_size',
      )
      .asFunction<
          void Function(int, ffi.Pointer<wire_uint_8_list>, int, int, int)>();

  late final wire_session_change_resolution = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(
                ffi.Int64,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Int32,
                ffi.Int32,
                ffi.Int32,
              )>>(
        'wire_session_change_resolution',
      )
      .asFunction<
          void Function(int, ffi.Pointer<wire_uint_8_list>, int, int, int)>();

  late final wire_session_get_rgba_size = _dylib
      .lookup<
          ffi.NativeFunction<
              WireSyncReturn Function(
                ffi.Pointer<wire_uint_8_list>,
                ffi.UintPtr,
              )>>(
        'wire_session_get_rgba_size',
      )
      .asFunction<
          WireSyncReturn Function(ffi.Pointer<wire_uint_8_list>, int)>();

  late final wire_session_next_rgba = _dylib
      .lookup<
          ffi.NativeFunction<
              WireSyncReturn Function(
                ffi.Pointer<wire_uint_8_list>,
                ffi.UintPtr,
              )>>(
        'wire_session_next_rgba',
      )
      .asFunction<
          WireSyncReturn Function(ffi.Pointer<wire_uint_8_list>, int)>();

  late final wire_session_send_mouse = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(
                ffi.Int64,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Pointer<wire_uint_8_list>,
              )>>(
        'wire_session_send_mouse',
      )
      .asFunction<
          void Function(
            int,
            ffi.Pointer<wire_uint_8_list>,
            ffi.Pointer<wire_uint_8_list>,
          )>();

  late final wire_session_input_key = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(
                ffi.Int64,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Bool,
                ffi.Bool,
                ffi.Bool,
                ffi.Bool,
                ffi.Bool,
                ffi.Bool,
              )>>(
        'wire_session_input_key',
      )
      .asFunction<
          void Function(
            int,
            ffi.Pointer<wire_uint_8_list>,
            ffi.Pointer<wire_uint_8_list>,
            bool,
            bool,
            bool,
            bool,
            bool,
            bool,
          )>();

  late final wire_session_input_string = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(
                ffi.Int64,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Pointer<wire_uint_8_list>,
              )>>(
        'wire_session_input_string',
      )
      .asFunction<
          void Function(
            int,
            ffi.Pointer<wire_uint_8_list>,
            ffi.Pointer<wire_uint_8_list>,
          )>();

  late final wire_session_set_image_quality = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(
                ffi.Int64,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Pointer<wire_uint_8_list>,
              )>>(
        'wire_session_set_image_quality',
      )
      .asFunction<
          void Function(
            int,
            ffi.Pointer<wire_uint_8_list>,
            ffi.Pointer<wire_uint_8_list>,
          )>();

  late final wire_session_set_custom_image_quality = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(
                ffi.Int64,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Int32,
              )>>(
        'wire_session_set_custom_image_quality',
      )
      .asFunction<void Function(int, ffi.Pointer<wire_uint_8_list>, int)>();

  late final wire_session_set_custom_fps = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(
                ffi.Int64,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Int32,
              )>>(
        'wire_session_set_custom_fps',
      )
      .asFunction<void Function(int, ffi.Pointer<wire_uint_8_list>, int)>();

  late final wire_session_get_cursor_shape = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(
                ffi.Int64,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Pointer<wire_uint_8_list>,
              )>>(
        'wire_session_get_cursor_shape',
      )
      .asFunction<
          void Function(
            int,
            ffi.Pointer<wire_uint_8_list>,
            ffi.Pointer<wire_uint_8_list>,
          )>();

  late final wire_session_toggle_option = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(
                ffi.Int64,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Pointer<wire_uint_8_list>,
              )>>(
        'wire_session_toggle_option',
      )
      .asFunction<
          void Function(
            int,
            ffi.Pointer<wire_uint_8_list>,
            ffi.Pointer<wire_uint_8_list>,
          )>();

  late final wire_session_get_toggle_option_sync = _dylib
      .lookup<
          ffi.NativeFunction<
              WireSyncReturn Function(
                ffi.Pointer<wire_uint_8_list>,
                ffi.Pointer<wire_uint_8_list>,
              )>>(
        'wire_session_get_toggle_option_sync',
      )
      .asFunction<
          WireSyncReturn Function(
            ffi.Pointer<wire_uint_8_list>,
            ffi.Pointer<wire_uint_8_list>,
          )>();

  late final wire_session_switch_display = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(
                ffi.Int64,
                ffi.Bool,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Pointer<wire_int_32_list>,
              )>>(
        'wire_session_switch_display',
      )
      .asFunction<
          void Function(
            int,
            bool,
            ffi.Pointer<wire_uint_8_list>,
            ffi.Pointer<wire_int_32_list>,
          )>();

  late final wire_session_refresh = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(
                ffi.Int64,
                ffi.Pointer<wire_uint_8_list>,
                ffi.UintPtr,
              )>>(
        'wire_session_refresh',
      )
      .asFunction<void Function(int, ffi.Pointer<wire_uint_8_list>, int)>();

  late final wire_session_ctrl_alt_del = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(ffi.Int64, ffi.Pointer<wire_uint_8_list>)>>(
        'wire_session_ctrl_alt_del',
      )
      .asFunction<void Function(int, ffi.Pointer<wire_uint_8_list>)>();

  late final wire_session_lock_screen = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(ffi.Int64, ffi.Pointer<wire_uint_8_list>)>>(
        'wire_session_lock_screen',
      )
      .asFunction<void Function(int, ffi.Pointer<wire_uint_8_list>)>();

  late final wire_session_read_remote_dir = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(
                ffi.Int64,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Bool,
              )>>(
        'wire_session_read_remote_dir',
      )
      .asFunction<
          void Function(
            int,
            ffi.Pointer<wire_uint_8_list>,
            ffi.Pointer<wire_uint_8_list>,
            bool,
          )>();

  late final wire_session_send_files = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(
                ffi.Int64,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Int32,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Int32,
                ffi.Bool,
                ffi.Bool,
                ffi.Bool,
              )>>(
        'wire_session_send_files',
      )
      .asFunction<
          void Function(
            int,
            ffi.Pointer<wire_uint_8_list>,
            int,
            ffi.Pointer<wire_uint_8_list>,
            ffi.Pointer<wire_uint_8_list>,
            int,
            bool,
            bool,
            bool,
          )>();

  late final wire_session_set_confirm_override_file = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(
                ffi.Int64,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Int32,
                ffi.Int32,
                ffi.Bool,
                ffi.Bool,
                ffi.Bool,
              )>>(
        'wire_session_set_confirm_override_file',
      )
      .asFunction<
          void Function(
            int,
            ffi.Pointer<wire_uint_8_list>,
            int,
            int,
            bool,
            bool,
            bool,
          )>();

  late final wire_session_cancel_job = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(
                ffi.Int64,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Int32,
              )>>(
        'wire_session_cancel_job',
      )
      .asFunction<void Function(int, ffi.Pointer<wire_uint_8_list>, int)>();

  late final wire_main_check_hwcodec = _dylib
      .lookup<ffi.NativeFunction<ffi.Void Function(ffi.Int64)>>(
        'wire_main_check_hwcodec',
      )
      .asFunction<void Function(int)>();

  late final wire_main_supported_hwdecodings = _dylib
      .lookup<ffi.NativeFunction<WireSyncReturn Function()>>(
        'wire_main_supported_hwdecodings',
      )
      .asFunction<WireSyncReturn Function()>();

  late final wire_session_change_prefer_codec = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(ffi.Int64, ffi.Pointer<wire_uint_8_list>)>>(
        'wire_session_change_prefer_codec',
      )
      .asFunction<void Function(int, ffi.Pointer<wire_uint_8_list>)>();

  late final wire_session_peer_option = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(
                ffi.Int64,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Pointer<wire_uint_8_list>,
              )>>(
        'wire_session_peer_option',
      )
      .asFunction<
          void Function(
            int,
            ffi.Pointer<wire_uint_8_list>,
            ffi.Pointer<wire_uint_8_list>,
            ffi.Pointer<wire_uint_8_list>,
          )>();

  late final wire_session_toggle_privacy_mode = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(
                ffi.Int64,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Bool,
              )>>(
        'wire_session_toggle_privacy_mode',
      )
      .asFunction<
          void Function(
            int,
            ffi.Pointer<wire_uint_8_list>,
            ffi.Pointer<wire_uint_8_list>,
            bool,
          )>();

  late final wire_session_handle_flutter_key_event = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(
                ffi.Int64,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Int32,
                ffi.Int32,
                ffi.Bool,
              )>>(
        'wire_session_handle_flutter_key_event',
      )
      .asFunction<
          void Function(
            int,
            ffi.Pointer<wire_uint_8_list>,
            ffi.Pointer<wire_uint_8_list>,
            int,
            int,
            bool,
          )>();

  late final wire_session_create_dir = _dylib
      .lookup<
          ffi.NativeFunction<
              ffi.Void Function(
                ffi.Int64,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Int32,
                ffi.Pointer<wire_uint_8_list>,
                ffi.Bool,
              )>>(
        'wire_session_create_dir',
      )
      .asFunction<
          void Function(
            int,
            ffi.Pointer<wire_uint_8_list>,
            int,
            ffi.Pointer<wire_uint_8_list>,
            bool,
          )>();
}

class RustDeskNativeBridge extends FlutterRustBridgeBase<RustDeskWire> {
  static RustDeskNativeBridge? _instance;

  factory RustDeskNativeBridge.open() {
    if (_instance != null) return _instance!;
    // iOS links the Rust engine into Runner; Android loads its shared object.
    final dylib = Platform.isIOS
        ? ffi.DynamicLibrary.process()
        : ffi.DynamicLibrary.open('librustdesk.so');
    final wire = RustDeskWire(dylib);
    DartApiDl(wire.init_frb_dart_api_dl).initApi();
    _instance = RustDeskNativeBridge._(wire);
    return _instance!;
  }

  RustDeskNativeBridge._(super.inner);

  ffi.Pointer<wire_uint_8_list> _u8List(Uint8List raw) {
    final ans = inner.new_uint_8_list_0(raw.length);
    if (raw.isNotEmpty) {
      ans.ref.ptr.asTypedList(raw.length).setAll(0, raw);
    }
    return ans;
  }

  ffi.Pointer<wire_uint_8_list> _str(String s) =>
      _u8List(Uint8List.fromList(utf8.encode(s)));

  ffi.Pointer<wire_uint_8_list> _uuid(UuidValue id) => _u8List(id.toBytes());

  ffi.Pointer<wire_int_32_list> _i32List(List<int> vals) {
    final ans = inner.new_int_32_list_0(vals.length);
    if (vals.isNotEmpty) {
      ans.ref.ptr.asTypedList(vals.length).setAll(0, vals);
    }
    return ans;
  }

  FlutterRustBridgeTaskConstMeta _meta(String name) =>
      FlutterRustBridgeTaskConstMeta(debugName: name, argNames: const []);

  ffi.Pointer<ffi.Uint8> getSessionRgbaPointer(UuidValue sessionId, int display) {
    final ptrStr = sessionId.toString().toNativeUtf8();
    try {
      return inner.session_get_rgba(ptrStr, display);
    } finally {
      pkg_ffi.malloc.free(ptrStr);
    }
  }

  Uint8List? getSessionRgbaView(UuidValue sessionId, int display, int size) {
    if (size <= 0) return null;
    final buf = getSessionRgbaPointer(sessionId, display);
    if (buf == ffi.nullptr) return null;
    return buf.asTypedList(size);
  }

  Stream<String> startGlobalEventStream(String appType) => executeStream(
        FlutterRustBridgeTask(
          callFfi: (port) =>
              inner.wire_start_global_event_stream(port, _str(appType)),
          parseSuccessData: (d) => d as String,
          constMeta: _meta('start_global_event_stream'),
          argValues: [appType],
          hint: null,
        ),
      );

  Future<void> mainDeviceId(String id) => executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) => inner.wire_main_device_id(port, _str(id)),
          parseSuccessData: (_) {},
          constMeta: _meta('main_device_id'),
          argValues: [id],
          hint: null,
        ),
      );

  Future<void> mainDeviceName(String name) => executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) => inner.wire_main_device_name(port, _str(name)),
          parseSuccessData: (_) {},
          constMeta: _meta('main_device_name'),
          argValues: [name],
          hint: null,
        ),
      );

  Future<void> mainSetHomeDir(String home) => executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) => inner.wire_main_set_home_dir(port, _str(home)),
          parseSuccessData: (_) {},
          constMeta: _meta('main_set_home_dir'),
          argValues: [home],
          hint: null,
        ),
      );

  String mainGetDataDirIos(String appDir) => executeSync(
        FlutterRustBridgeSyncTask(
          callFfi: () => inner.wire_main_get_data_dir_ios(_str(appDir)),
          parseSuccessData: (d) => d as String,
          constMeta: _meta('main_get_data_dir_ios'),
          argValues: [appDir],
          hint: null,
        ),
      );

  Future<void> mainInit(String appDir) => executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) => inner.wire_main_init(port, _str(appDir), _str('')),
          parseSuccessData: (_) {},
          constMeta: _meta('main_init'),
          argValues: [appDir],
          hint: null,
        ),
      );

  Future<void> mainStopService() => executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) => inner.wire_main_stop_service(port),
          parseSuccessData: (_) {},
          constMeta: _meta('main_stop_service'),
          argValues: const [],
          hint: null,
        ),
      );

  Future<void> mainSetOption(String key, String value) => executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) =>
              inner.wire_main_set_option(port, _str(key), _str(value)),
          parseSuccessData: (_) {},
          constMeta: _meta('main_set_option'),
          argValues: [key, value],
          hint: null,
        ),
      );

  String mainGetOptionSync(String key) => executeSync(
        FlutterRustBridgeSyncTask(
          callFfi: () => inner.wire_main_get_option_sync(_str(key)),
          parseSuccessData: (d) => d as String,
          constMeta: _meta('main_get_option_sync'),
          argValues: [key],
          hint: null,
        ),
      );

  Future<void> mainSetOptions(Map<String, String> opts) => executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) =>
              inner.wire_main_set_options(port, _str(jsonEncode(opts))),
          parseSuccessData: (_) {},
          constMeta: _meta('main_set_options'),
          argValues: [opts],
          hint: null,
        ),
      );

  String mainGetOptionsSync() => executeSync(
        FlutterRustBridgeSyncTask(
          callFfi: () => inner.wire_main_get_options_sync(),
          parseSuccessData: (d) => d as String,
          constMeta: _meta('main_get_options_sync'),
          argValues: const [],
          hint: null,
        ),
      );

  Future<String> mainGetConnectStatus() => executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) => inner.wire_main_get_connect_status(port),
          parseSuccessData: (d) => d as String,
          constMeta: _meta('main_get_connect_status'),
          argValues: const [],
          hint: null,
        ),
      );

  String sessionAddSync({
    required UuidValue sessionId,
    required String peerId,
    required String password,
    bool isFileTransfer = false,
    bool forceRelay = false,
  }) =>
      executeSync(
        FlutterRustBridgeSyncTask(
          callFfi: () => inner.wire_session_add_sync(
            _uuid(sessionId),
            _str(peerId),
            isFileTransfer,
            false,
            false,
            false,
            false,
            _str(''),
            forceRelay,
            _str(password),
            false,
            ffi.nullptr,
            _str(''),
          ),
          parseSuccessData: (d) => d as String,
          constMeta: _meta('session_add_sync'),
          argValues: [sessionId, peerId, isFileTransfer],
          hint: null,
        ),
      );

  Stream<RdUiEvent> sessionStart(UuidValue sessionId, String peerId) =>
      executeStream(
        FlutterRustBridgeTask(
          callFfi: (port) =>
              inner.wire_session_start(port, _uuid(sessionId), _str(peerId)),
          parseSuccessData: _wire2UiEvent,
          constMeta: _meta('session_start'),
          argValues: [sessionId, peerId],
          hint: null,
        ),
      );

  RdUiEvent _wire2UiEvent(dynamic raw) {
    final list = raw as List<dynamic>;
    final tag = list[0] as int;
    switch (tag) {
      case 0:
        return RdEventJson(list[1] as String);
      case 1:
        return RdEventRgba((list[1] as num).toInt());
      case 2:
        return RdEventTexture((list[1] as num).toInt(), list[2] as bool);
      case 3:
        return RdEventCursor(
          id: list[1] as String,
          hotx: (list[2] as num).toInt(),
          hoty: (list[3] as num).toInt(),
          width: (list[4] as num).toInt(),
          height: (list[5] as num).toInt(),
          colors: list[6] is Uint8List
              ? list[6] as Uint8List
              : Uint8List.fromList(List<int>.from(list[6] as List)),
        );
      default:
        return const RdEventJson('{}');
    }
  }

  Future<void> sessionLogin(UuidValue sessionId, String password) =>
      executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) => inner.wire_session_login(
            port,
            _uuid(sessionId),
            _str(''),
            _str(''),
            _str(password),
            true,
          ),
          parseSuccessData: (_) {},
          constMeta: _meta('session_login'),
          argValues: [sessionId],
          hint: null,
        ),
      );

  Future<void> sessionClose(UuidValue sessionId) => executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) => inner.wire_session_close(port, _uuid(sessionId)),
          parseSuccessData: (_) {},
          constMeta: _meta('session_close'),
          argValues: [sessionId],
          hint: null,
        ),
      );

  Future<void> sessionReconnect(UuidValue sessionId, {bool forceRelay = false}) =>
      executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) =>
              inner.wire_session_reconnect(port, _uuid(sessionId), forceRelay),
          parseSuccessData: (_) {},
          constMeta: _meta('session_reconnect'),
          argValues: [sessionId, forceRelay],
          hint: null,
        ),
      );

  Future<void> sessionSetSize(
          UuidValue sessionId, int display, int width, int height) =>
      executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) => inner.wire_session_set_size(
              port, _uuid(sessionId), display, width, height),
          parseSuccessData: (_) {},
          constMeta: _meta('session_set_size'),
          argValues: [sessionId, display, width, height],
          hint: null,
        ),
      );

  int sessionGetRgbaSize(UuidValue sessionId, int display) => executeSync(
        FlutterRustBridgeSyncTask(
          callFfi: () =>
              inner.wire_session_get_rgba_size(_uuid(sessionId), display),
          parseSuccessData: (d) => (d as num).toInt(),
          constMeta: _meta('session_get_rgba_size'),
          argValues: [sessionId, display],
          hint: null,
        ),
      );

  void sessionNextRgba(UuidValue sessionId, int display) => executeSync(
        FlutterRustBridgeSyncTask(
          callFfi: () => inner.wire_session_next_rgba(_uuid(sessionId), display),
          parseSuccessData: (_) {},
          constMeta: _meta('session_next_rgba'),
          argValues: [sessionId, display],
          hint: null,
        ),
      );

  Future<void> sessionSendMouse(UuidValue sessionId, Map<String, String> msg) =>
      executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) => inner.wire_session_send_mouse(
              port, _uuid(sessionId), _str(jsonEncode(msg))),
          parseSuccessData: (_) {},
          constMeta: _meta('session_send_mouse'),
          argValues: [sessionId, msg],
          hint: null,
        ),
      );

  Future<void> sessionSendClipboardText(UuidValue sessionId, String text) => executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) => inner.wire_session_send_clipboard_text(port, _uuid(sessionId), _str(text)),
          parseSuccessData: (_) {},
          constMeta: _meta('session_send_clipboard_text'),
          argValues: [sessionId, text],
          hint: null,
        ),
      );

  Future<void> sessionInputKey({
    required UuidValue sessionId,
    required String name,
    bool down = true,
    bool press = true,
    bool alt = false,
    bool ctrl = false,
    bool shift = false,
    bool command = false,
  }) =>
      executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) => inner.wire_session_input_key(
            port,
            _uuid(sessionId),
            _str(name),
            down,
            press,
            alt,
            ctrl,
            shift,
            command,
          ),
          parseSuccessData: (_) {},
          constMeta: _meta('session_input_key'),
          argValues: [sessionId, name],
          hint: null,
        ),
      );

  Future<void> sessionInputString(UuidValue sessionId, String text) =>
      executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) => inner.wire_session_input_string(
              port, _uuid(sessionId), _str(text)),
          parseSuccessData: (_) {},
          constMeta: _meta('session_input_string'),
          argValues: [sessionId, text],
          hint: null,
        ),
      );

  Future<void> sessionSetImageQuality(UuidValue sessionId, String quality) =>
      executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) => inner.wire_session_set_image_quality(
              port, _uuid(sessionId), _str(quality)),
          parseSuccessData: (_) {},
          constMeta: _meta('session_set_image_quality'),
          argValues: [sessionId, quality],
          hint: null,
        ),
      );

  Future<void> sessionSetCustomImageQuality(UuidValue sessionId, int value) =>
      executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) => inner.wire_session_set_custom_image_quality(
              port, _uuid(sessionId), value),
          parseSuccessData: (_) {},
          constMeta: _meta('session_set_custom_image_quality'),
          argValues: [sessionId, value],
          hint: null,
        ),
      );

  Future<void> sessionSetCustomFps(UuidValue sessionId, int fps) =>
      executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) =>
              inner.wire_session_set_custom_fps(port, _uuid(sessionId), fps),
          parseSuccessData: (_) {},
          constMeta: _meta('session_set_custom_fps'),
          argValues: [sessionId, fps],
          hint: null,
        ),
      );

  Future<RdEventCursor?> sessionGetCursorShape(
          UuidValue sessionId, String cursorId) =>
      executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) => inner.wire_session_get_cursor_shape(
              port, _uuid(sessionId), _str(cursorId)),
          parseSuccessData: (raw) {
            if (raw == null || raw is! List || raw.length < 5) return null;
            final colors = raw[4] is Uint8List
                ? raw[4] as Uint8List
                : Uint8List.fromList(List<int>.from(raw[4] as List));
            return RdEventCursor(
              id: cursorId,
              hotx: (raw[0] as num).toInt(),
              hoty: (raw[1] as num).toInt(),
              width: (raw[2] as num).toInt(),
              height: (raw[3] as num).toInt(),
              colors: colors,
            );
          },
          constMeta: _meta('session_get_cursor_shape'),
          argValues: [sessionId, cursorId],
          hint: null,
        ),
      );

  Future<void> sessionToggleOption(UuidValue sessionId, String opt) =>
      executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) => inner.wire_session_toggle_option(
              port, _uuid(sessionId), _str(opt)),
          parseSuccessData: (_) {},
          constMeta: _meta('session_toggle_option'),
          argValues: [sessionId, opt],
          hint: null,
        ),
      );

  bool sessionGetToggleOptionSync(UuidValue sessionId, String opt) =>
      executeSync(
        FlutterRustBridgeSyncTask(
          callFfi: () => inner.wire_session_get_toggle_option_sync(
              _uuid(sessionId), _str(opt)),
          parseSuccessData: (d) => d as bool,
          constMeta: _meta('session_get_toggle_option_sync'),
          argValues: [sessionId, opt],
          hint: null,
        ),
      );

  Future<void> sessionSwitchDisplay(UuidValue sessionId, int displayIndex) =>
      executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) => inner.wire_session_switch_display(
              port, false, _uuid(sessionId), _i32List([displayIndex])),
          parseSuccessData: (_) {},
          constMeta: _meta('session_switch_display'),
          argValues: [sessionId, displayIndex],
          hint: null,
        ),
      );

  Future<void> sessionRefresh(UuidValue sessionId, int display) => executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) =>
              inner.wire_session_refresh(port, _uuid(sessionId), display),
          parseSuccessData: (_) {},
          constMeta: _meta('session_refresh'),
          argValues: [sessionId, display],
          hint: null,
        ),
      );

  Future<void> sessionChangeResolution(
    UuidValue sessionId,
    int display,
    int width,
    int height,
  ) =>
      executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) => inner.wire_session_change_resolution(
              port, _uuid(sessionId), display, width, height),
          parseSuccessData: (_) {},
          constMeta: _meta('session_change_resolution'),
          argValues: [sessionId, display, width, height],
          hint: null,
        ),
      );

  Future<void> sessionCtrlAltDel(UuidValue sessionId) => executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) =>
              inner.wire_session_ctrl_alt_del(port, _uuid(sessionId)),
          parseSuccessData: (_) {},
          constMeta: _meta('session_ctrl_alt_del'),
          argValues: [sessionId],
          hint: null,
        ),
      );

  Future<void> sessionLockScreen(UuidValue sessionId) => executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) =>
              inner.wire_session_lock_screen(port, _uuid(sessionId)),
          parseSuccessData: (_) {},
          constMeta: _meta('session_lock_screen'),
          argValues: [sessionId],
          hint: null,
        ),
      );

  Future<void> sessionReadRemoteDir(
          UuidValue sessionId, String path, {bool includeHidden = false}) =>
      executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) => inner.wire_session_read_remote_dir(
              port, _uuid(sessionId), _str(path), includeHidden),
          parseSuccessData: (_) {},
          constMeta: _meta('session_read_remote_dir'),
          argValues: [sessionId, path, includeHidden],
          hint: null,
        ),
      );

  Future<void> sessionSendFiles({
    required UuidValue sessionId,
    required int actId,
    required String path,
    required String to,
    int fileNum = 0,
    bool includeHidden = false,
    required bool isRemote,
    bool isDir = false,
  }) =>
      executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) => inner.wire_session_send_files(
            port,
            _uuid(sessionId),
            actId,
            _str(path),
            _str(to),
            fileNum,
            includeHidden,
            isRemote,
            isDir,
          ),
          parseSuccessData: (_) {},
          constMeta: _meta('session_send_files'),
          argValues: [sessionId, actId, path, to, isRemote],
          hint: null,
        ),
      );

  Future<void> sessionConfirmOverrideFile({
    required UuidValue sessionId,
    required int actId,
    required int fileNum,
    required bool needOverride,
    bool remember = true,
    required bool isUpload,
  }) =>
      executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) => inner.wire_session_set_confirm_override_file(
            port,
            _uuid(sessionId),
            actId,
            fileNum,
            needOverride,
            remember,
            isUpload,
          ),
          parseSuccessData: (_) {},
          constMeta: _meta('session_set_confirm_override_file'),
          argValues: [sessionId, actId],
          hint: null,
        ),
      );

  Future<void> sessionCancelJob(UuidValue sessionId, int actId) => executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) =>
              inner.wire_session_cancel_job(port, _uuid(sessionId), actId),
          parseSuccessData: (_) {},
          constMeta: _meta('session_cancel_job'),
          argValues: [sessionId, actId],
          hint: null,
        ),
      );

  Future<void> mainCheckHwcodec() => executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) => inner.wire_main_check_hwcodec(port),
          parseSuccessData: (_) {},
          constMeta: _meta('main_check_hwcodec'),
          argValues: const [],
          hint: null,
        ),
      );

  String mainSupportedHwdecodingsSync() => executeSync(
        FlutterRustBridgeSyncTask(
          callFfi: () => inner.wire_main_supported_hwdecodings(),
          parseSuccessData: (d) => d as String,
          constMeta: _meta('main_supported_hwdecodings'),
          argValues: const [],
          hint: null,
        ),
      );

  Future<void> sessionChangePreferCodec(UuidValue sessionId) => executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) =>
              inner.wire_session_change_prefer_codec(port, _uuid(sessionId)),
          parseSuccessData: (_) {},
          constMeta: _meta('session_change_prefer_codec'),
          argValues: [sessionId],
          hint: null,
        ),
      );

  Future<void> sessionPeerOption(
          UuidValue sessionId, String name, String value) =>
      executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) => inner.wire_session_peer_option(
              port, _uuid(sessionId), _str(name), _str(value)),
          parseSuccessData: (_) {},
          constMeta: _meta('session_peer_option'),
          argValues: [sessionId, name, value],
          hint: null,
        ),
      );

  Future<void> sessionTogglePrivacyMode(
          UuidValue sessionId, String implKey, bool on) =>
      executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) => inner.wire_session_toggle_privacy_mode(
              port, _uuid(sessionId), _str(implKey), on),
          parseSuccessData: (_) {},
          constMeta: _meta('session_toggle_privacy_mode'),
          argValues: [sessionId, implKey, on],
          hint: null,
        ),
      );

  Future<void> sessionHandleFlutterKeyEvent({
    required UuidValue sessionId,
    required String character,
    required int usbHid,
    required int lockModes,
    required bool downOrUp,
  }) =>
      executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) => inner.wire_session_handle_flutter_key_event(
            port,
            _uuid(sessionId),
            _str(character),
            usbHid,
            lockModes,
            downOrUp,
          ),
          parseSuccessData: (_) {},
          constMeta: _meta('session_handle_flutter_key_event'),
          argValues: [sessionId, character, usbHid, lockModes, downOrUp],
          hint: null,
        ),
      );

  Future<void> sessionCreateRemoteDir({
    required UuidValue sessionId,
    required int actId,
    required String path,
  }) =>
      executeNormal(
        FlutterRustBridgeTask(
          callFfi: (port) => inner.wire_session_create_dir(
              port, _uuid(sessionId), actId, _str(path), true),
          parseSuccessData: (_) {},
          constMeta: _meta('session_create_dir'),
          argValues: [sessionId, actId, path],
          hint: null,
        ),
      );
}
