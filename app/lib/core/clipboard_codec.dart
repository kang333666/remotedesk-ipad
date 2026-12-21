import 'dart:convert';
import 'dart:typed_data';

/// Minimal zero-dependency protobuf codec for RustDesk `MultiClipboards` (`message.proto`):
/// - `MultiClipboards { repeated Clipboard clipboards = 1; }`
/// - `Clipboard { bool compress = 1; bytes content = 2; int32 width = 3; int32 height = 4; ClipboardFormat format = 5; }`
///   where `ClipboardFormat.Text = 0` (default enum 0 in proto3).
class RdClipboardCodec {
  static Uint8List encodeClientFrame(String text) {
    final contentBytes = utf8.encode(text);
    final clipBuilder = BytesBuilder(copy: false);
    // Field 2 (content): wire type 2 (length-delimited) -> tag = (2 << 3) | 2 = 0x12
    clipBuilder.addByte(0x12);
    _writeVarint(clipBuilder, contentBytes.length);
    clipBuilder.add(contentBytes);
    final clipMsg = clipBuilder.toBytes();

    final out = BytesBuilder(copy: false);
    // Leading byte 1 = client clipboard flag expected by Java_ffi_FFI_onClipboardUpdate
    out.addByte(1);
    // MultiClipboards field 1 (clipboards): tag = (1 << 3) | 2 = 0x0A
    out.addByte(0x0A);
    _writeVarint(out, clipMsg.length);
    out.add(clipMsg);
    return out.toBytes();
  }

  static String? decodeMultiClipboards(Uint8List raw) {
    int offset = 0;
    String? plainText;
    while (offset < raw.length) {
      final tagRes = _readVarint(raw, offset);
      if (tagRes == null) break;
      final tag = tagRes.$1;
      offset = tagRes.$2;
      final fieldNum = tag >> 3;
      final wireType = tag & 0x07;

      if (wireType == 2) {
        final lenRes = _readVarint(raw, offset);
        if (lenRes == null) break;
        final len = lenRes.$1;
        offset = lenRes.$2;
        if (len < 0 || offset + len > raw.length) break;
        if (fieldNum == 1) {
          final clipSlice = Uint8List.sublistView(raw, offset, offset + len);
          final parsed = _decodeSingleClipboard(clipSlice);
          if (parsed != null && parsed.$1 == 0) {
            return parsed.$2;
          }
          plainText ??= parsed?.$2;
        }
        offset += len;
      } else {
        offset = _skipField(raw, offset, wireType);
        if (offset < 0) break;
      }
    }
    return plainText;
  }

  static (int, String)? _decodeSingleClipboard(Uint8List buf) {
    int offset = 0;
    int format = 0; // Text = 0 default
    Uint8List? content;
    bool compressed = false;

    while (offset < buf.length) {
      final tagRes = _readVarint(buf, offset);
      if (tagRes == null) break;
      final tag = tagRes.$1;
      offset = tagRes.$2;
      final fieldNum = tag >> 3;
      final wireType = tag & 0x07;

      if (wireType == 0) {
        final valRes = _readVarint(buf, offset);
        if (valRes == null) break;
        offset = valRes.$2;
        if (fieldNum == 1) compressed = valRes.$1 != 0;
        if (fieldNum == 5) format = valRes.$1;
      } else if (wireType == 2) {
        final lenRes = _readVarint(buf, offset);
        if (lenRes == null) break;
        final len = lenRes.$1;
        offset = lenRes.$2;
        if (len < 0 || offset + len > buf.length) break;
        if (fieldNum == 2) {
          content = Uint8List.sublistView(buf, offset, offset + len);
        }
        offset += len;
      } else {
        offset = _skipField(buf, offset, wireType);
        if (offset < 0) break;
      }
    }

    if (compressed || content == null || (format != 0 && format != 2)) {
      return null;
    }
    return (format, utf8.decode(content, allowMalformed: true));
  }

  static void _writeVarint(BytesBuilder out, int value) {
    var v = value;
    while (v >= 0x80) {
      out.addByte((v & 0x7F) | 0x80);
      v >>= 7;
    }
    out.addByte(v & 0x7F);
  }

  static (int, int)? _readVarint(Uint8List buf, int start) {
    int result = 0;
    int shift = 0;
    int pos = start;
    while (pos < buf.length && shift < 64) {
      final b = buf[pos++];
      result |= (b & 0x7F) << shift;
      if ((b & 0x80) == 0) return (result, pos);
      shift += 7;
    }
    return null;
  }

  static int _skipField(Uint8List buf, int offset, int wireType) {
    switch (wireType) {
      case 0:
        final r = _readVarint(buf, offset);
        return r == null ? -1 : r.$2;
      case 1:
        return offset + 8 <= buf.length ? offset + 8 : -1;
      case 5:
        return offset + 4 <= buf.length ? offset + 4 : -1;
      default:
        return -1;
    }
  }
}
