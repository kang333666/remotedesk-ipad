"""Add the clipboard wire needed by the custom iOS client before FRB generation."""
from pathlib import Path
import sys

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
