"""Add the clipboard wire needed by the custom iOS client before FRB generation."""
from pathlib import Path
import os
import sys

if len(sys.argv) == 2 and sys.argv[1] == '--ios-crates':
    # This dependency queries a Mac-only infrared interface constant on iOS.
    # Keep its macOS behavior while omitting that classification on mobile.
    cargo_home = Path(os.environ.get('CARGO_HOME', Path.home() / '.cargo'))
    crates = sorted(cargo_home.glob('registry/src/*/system-configuration-0.5.1/src/network_configuration.rs'))
    if not crates:
        raise RuntimeError('system-configuration 0.5.1 was not fetched')
    previous = '''            } else if id_is_equal_to(kSCNetworkInterfaceTypeIrDA) {
                Some(SCNetworkInterfaceType::IrDA)
'''
    replacement = '''            } else if {
                #[cfg(target_os = "macos")]
                { id_is_equal_to(kSCNetworkInterfaceTypeIrDA) }
                #[cfg(not(target_os = "macos"))]
                { false }
            } {
                Some(SCNetworkInterfaceType::IrDA)
'''
    for crate in crates:
        code = crate.read_text(encoding='utf-8')
        if replacement in code:
            continue
        if code.count(previous) != 1:
            raise RuntimeError('Unexpected system-configuration source')
        crate.write_text(code.replace(previous, replacement), encoding='utf-8')
    sys.exit(0)

path = Path(sys.argv[1]) / 'src/flutter_ffi.rs'
source = path.read_text(encoding='utf-8')
if 'pub fn session_send_clipboard_text(' not in source:
    source += '''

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
    path.write_text(source, encoding='utf-8')
