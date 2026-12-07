//! shortcut: no layout data yet, as Linux without an X display: null layout and an empty raw mapping, so the
//! fallback keyboard mapper dispatches on key codes; port/ledger.md M24 row app/src/keyboard_layout.rs:7
//! (native-keymap's keyboard_win.cc).

use serde_json::{Map, Value};

use super::KeyEvent;

pub fn current_key_event() -> Option<KeyEvent> {
    None
}

pub fn current_layout_info() -> Value {
    Value::Null
}

pub fn current_raw_mapping() -> Value {
    Value::Object(Map::new())
}
