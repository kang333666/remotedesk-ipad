"""Keep every Dart FFI entry point alive in the iOS executable and verify it."""
from __future__ import annotations

import re
import shlex
import subprocess
import sys
from pathlib import Path


def required_symbols(app: Path) -> list[str]:
    source = (app / 'lib/bridge/rustdesk_bridge.dart').read_text(encoding='utf-8')
    candidates = re.findall(r"'([a-zA-Z_][a-zA-Z_0-9]*)'", source)
    symbols = sorted({s for s in candidates if (
        s.startswith('wire_') or re.fullmatch(r'new_\w+_0', s)
        or s in {'init_frb_dart_api_dl', 'store_dart_post_cobject', 'get_dart_object',
                 'drop_dart_object', 'new_dart_opaque', 'free_WireSyncReturn',
                 'session_get_rgba'}
    )})
    if not symbols or 'wire_session_send_mouse' not in symbols:
        raise RuntimeError('Cannot enumerate native FFI entry points')
    return ['_' + s for s in symbols]


def exported_symbols(path: Path) -> set[str]:
    output = subprocess.check_output(['xcrun', 'nm', '-gU', str(path)], text=True,
                                     stderr=subprocess.DEVNULL)
    return {line.split()[-1] for line in output.splitlines() if line.split()}


def main() -> None:
    app = Path(sys.argv[1]).resolve()
    required = required_symbols(app)
    verify = sys.argv[2] == '--verify'
    archive = Path(sys.argv[3]) if verify else app / 'ios/Native/liblibrustdesk.a'
    expected = set(required) | ({'_rd_surface_present_bgra'} if verify else set())
    missing = expected - exported_symbols(archive)
    if missing:
        raise RuntimeError('RustDesk ABI mismatch; missing symbols: ' + ', '.join(sorted(missing)))
    if verify:
        print(f'Verified {len(expected)} FFI entry points in Runner')
        return
    # Parse and re-quote so Xcode receives framework names and library flags intact.
    flags = shlex.join(native_link_flags(Path(sys.argv[2]).read_text(encoding='utf-8', errors='replace')))
    force_symbols = ' '.join('-Wl,-u,' + symbol for symbol in required)
    config = app / 'ios/Flutter/RustDesk.generated.xcconfig'
    config.write_text(
        'OTHER_LDFLAGS = $(inherited) -force_load "$(PROJECT_DIR)/Native/liblibrustdesk.a" '
        '"$(PROJECT_DIR)/Native/libjpeg.a" '
        + flags + ' -Wl,-export_dynamic ' + force_symbols + '\n'
        + 'DEAD_CODE_STRIPPING = NO\nSTRIP_INSTALLED_PRODUCT = NO\n', encoding='utf-8')
    print(f'Configured {len(required)} iOS FFI entry points')


def native_link_flags(log: str) -> list[str]:
    # GitHub's Rust cache action enables Cargo color even through tee. Xcode
    # treats the trailing color reset as part of the last library name.
    plain = re.sub(r'\x1b\[[0-?]*[ -/]*[@-~]', '', log)
    matches = re.findall(r'native-static-libs:[^\S\n]*([^\n]+)', plain)
    if not matches:
        raise RuntimeError('Rust did not report required native link libraries')
    return shlex.split(matches[-1])


if __name__ == '__main__':
    main()
