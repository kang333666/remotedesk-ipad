"""Patch RustDesk 1.5.3 for iPadOS: explicit clipboard wire, IrDA guard, and Apple Silicon VideoToolbox hardware decode."""
from __future__ import annotations

import os
import sys
from pathlib import Path


def patch_ios_cargo_crates(cargo_home: Path) -> None:
    # 1. system-configuration 0.5.1 references a macOS-only IrDA constant on iOS.
    crates = sorted(cargo_home.glob('registry/src/*/system-configuration-0.5.1/src/network_configuration.rs'))
    if not crates:
        raise RuntimeError('system-configuration 0.5.1 was not fetched')
    previous_irda = (
        '            } else if id_is_equal_to(kSCNetworkInterfaceTypeIrDA) {\n'
        '                Some(SCNetworkInterfaceType::IrDA)\n'
    )
    replacement_irda = (
        '            } else if {\n'
        '                #[cfg(target_os = "macos")]\n'
        '                { id_is_equal_to(kSCNetworkInterfaceTypeIrDA) }\n'
        '                #[cfg(not(target_os = "macos"))]\n'
        '                { false }\n'
        '            } {\n'
        '                Some(SCNetworkInterfaceType::IrDA)\n'
    )
    for crate in crates:
        code = crate.read_text(encoding='utf-8')
        if replacement_irda not in code:
            if code.count(previous_irda) != 1:
                raise RuntimeError('Unexpected system-configuration source')
            crate.write_text(code.replace(previous_irda, replacement_irda), encoding='utf-8')

    # 2. Unlock Apple Silicon VideoToolbox H.264 / H.265 hardware decoding on iOS/iPadOS in hwcodec.
    hw_decoders = sorted([
        *cargo_home.glob('git/checkouts/hwcodec-*/*/src/ffmpeg_ram/decode.rs'),
        *cargo_home.glob('registry/src/*/hwcodec-*/src/ffmpeg_ram/decode.rs'),
    ])
    if not hw_decoders:
        raise RuntimeError('hwcodec crate decode.rs was not fetched')

    prev_prio = (
        '#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos"))]\n'
        'use super::Priority;'
    )
    repl_prio = (
        '#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos", target_os = "ios"))]\n'
        'use super::Priority;'
    )
    ios_vt_block = (
        '        #[cfg(target_os = "ios")]\n'
        '        {\n'
        '            codecs.push(CodecInfo {\n'
        '                name: "h264".to_owned(),\n'
        '                format: H264,\n'
        '                hwdevice: AV_HWDEVICE_TYPE_VIDEOTOOLBOX,\n'
        '                priority: Priority::Best as _,\n'
        '                ..Default::default()\n'
        '            });\n'
        '            codecs.push(CodecInfo {\n'
        '                name: "hevc".to_owned(),\n'
        '                format: H265,\n'
        '                hwdevice: AV_HWDEVICE_TYPE_VIDEOTOOLBOX,\n'
        '                priority: Priority::Best as _,\n'
        '                ..Default::default()\n'
        '            });\n'
        '        }\n\n'
    )
    macos_anchor = '        #[cfg(target_os = "macos")]\n'
    for dec_file in hw_decoders:
        code = dec_file.read_text(encoding='utf-8')
        if repl_prio not in code:
            if prev_prio not in code:
                raise RuntimeError(f'Unexpected Priority cfg in {dec_file}')
            code = code.replace(prev_prio, repl_prio, 1)
        if '#[cfg(target_os = "ios")]' not in code:
            anchor_idx = code.find('pub fn available_decoders(')
            if anchor_idx < 0:
                anchor_idx = code.find('fn available_decoders(')
            if anchor_idx >= 0:
                pos = code.find(macos_anchor, anchor_idx)
                if pos < 0:
                    raise RuntimeError(f'Missing macos VideoToolbox anchor inside available_decoders in {dec_file}')
                code = code[:pos] + ios_vt_block + code[pos:]
            else:
                if code.count(macos_anchor) != 1:
                    raise RuntimeError(f'Ambiguous macos VideoToolbox anchor in {dec_file}')
                code = code.replace(macos_anchor, ios_vt_block + macos_anchor, 1)
        dec_file.write_text(code, encoding='utf-8')


def patch_engine_tree(engine: Path) -> None:
    # 1. Add iOS explicit clipboard synchronization wire (no Android JNI dependency).
    ffi_path = engine / 'src/flutter_ffi.rs'
    ffi_source = ffi_path.read_text(encoding='utf-8')
    if 'pub fn session_send_clipboard_text(' not in ffi_source:
        ffi_source += '''

// RemoteDesk iOS explicit clipboard synchronization (no Android JNI dependency).
pub fn session_send_clipboard_text(session_id: SessionID, text: String) {
    use crate::client::{Data, Interface};
    use base::message_proto::{Clipboard, ClipboardFormat, Message};
    if text.len() > 4 * 1024 * 1024 { return; }
    if let Some(session) = sessions::get_session_by_session_id(&session_id) {
        let mut msg = Message::new();
        msg.set_clipboard(Clipboard {
            content: text.into_bytes().into(),
            format: ClipboardFormat::Text.into(),
            ..Default::default()
        });
        session.send(Data::Message(msg));
    }
}
'''
        ffi_path.write_text(ffi_source, encoding='utf-8')

    # 2. Enable in-process cached VideoToolbox hardware decoder discovery on iOS in libs/scrap.
    scrap_hw = engine / 'libs/scrap/src/common/hwcodec.rs'
    if scrap_hw.is_file():
        hw_code = scrap_hw.read_text(encoding='utf-8')
        prev_ios_cfg = (
            '        #[cfg(target_os = "ios")]\n'
            '        {\n'
            '            HwCodecConfig::default()\n'
            '        }'
        )
        repl_ios_cfg = (
            '        #[cfg(target_os = "ios")]\n'
            '        {\n'
            '            let cached = CONFIG.lock().unwrap_or_else(|e| e.into_inner()).clone();\n'
            '            if let Some(c) = cached {\n'
            '                c\n'
            '            } else {\n'
            '                // Probe VideoToolbox outside CONFIG mutex so UI threads never deadlock or poison.\n'
            '                let c = HwCodecConfig {\n'
            '                    ram_decode: Decoder::available_decoders(),\n'
            '                    ..Default::default()\n'
            '                };\n'
            '                *CONFIG.lock().unwrap_or_else(|e| e.into_inner()) = Some(c.clone());\n'
            '                c\n'
            '            }\n'
            '        }'
        )
        marker = '// Probe VideoToolbox outside CONFIG mutex'
        if marker not in hw_code:
            if prev_ios_cfg not in hw_code:
                raise RuntimeError(f'Missing iOS HwCodecConfig anchor in {scrap_hw}')
            scrap_hw.write_text(hw_code.replace(prev_ios_cfg, repl_ios_cfg, 1), encoding='utf-8')


def main() -> None:
    if len(sys.argv) == 2 and sys.argv[1] == '--ios-crates':
        cargo_home = Path(os.environ.get('CARGO_HOME', Path.home() / '.cargo'))
        patch_ios_cargo_crates(cargo_home)
        return
    patch_engine_tree(Path(sys.argv[1]))


if __name__ == '__main__':
    main()
