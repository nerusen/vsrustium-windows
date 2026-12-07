use std::path::Path;
use std::sync::mpsc::Receiver;
use std::sync::{Arc, Mutex};

use config::registry::Registry;
use config::service::Settings;
use exthost::scan::scan_extension;
use gpui::{TestAppContext, VisualTestContext};

use super::*;
use crate::host_sync::{HostMessage, HostSync};
use crate::languages::Languages;
use crate::theme::load_theme;

/// Answers every `$provideDocumentColors` asked so far, `after` it was asked; whether one was.
fn answer_colors(receiver: &Receiver<HostMessage>, after: Duration, cx: &mut VisualTestContext) -> bool {
    cx.run_until_parked();
    let requests: Vec<HostMessage> = receiver.try_iter().filter(|message| message.method == "$provideDocumentColors").collect();
    cx.executor().advance_clock(after);
    let asked = !requests.is_empty();
    for request in requests {
        let _ = request.reply.expect("a call").send(Ok(json!([])));
    }
    cx.run_until_parked();
    asked
}

/// 'Document Colors' debounce: after six answers of 3000ms an edit computes the colors again after 3000ms, not after
/// `RECOMPUTE_TIME`.
#[gpui::test]
fn the_delay_follows_the_providers_answer_time(cx: &mut TestAppContext) {
    let app_root = Path::new(env!("VSCODE_SRC")).to_path_buf();
    let themes = scan_extension(&app_root.join("extensions/theme-defaults"), true).unwrap();
    let theme = load_theme(&[themes], "Dark Modern").unwrap();
    let dir = std::env::temp_dir().join(format!("code-gpui-color-detector-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("a.txt"), "red\n").unwrap();
    let workspace = config::workspace::Workspace::folder(dir.clone());
    let settings = Arc::new(Mutex::new(Settings::load(Registry::with_extensions(&[]), dir.join("User"), Some(workspace.clone()))));
    let (sender, receiver) = std::sync::mpsc::channel();
    let (workbench, cx) = cx.add_window_view(|window, cx| {
        let mut workbench = Workbench::new(theme, app_root.clone(), Some(workspace), Languages::new(&[]), settings, HostSync::new(sender), cx);
        workbench.open_file(dir.join("a.txt"), true, window, cx);
        workbench.language_features.register(REGISTER, vec![json!(1), json!("*")]);
        workbench.color_detector_model_changed(cx);
        workbench.color_providers_changed(cx);
        workbench
    });
    let answer_time = Duration::from_millis(3000);
    assert!(answer_colors(&receiver, answer_time, cx));
    for _ in 0..5 {
        let delay = workbench.update(cx, |workbench, cx| {
            workbench.color_detector_content_changed(cx);
            let key = workbench.color_debounce_key(workbench.editors.active().unwrap());
            workbench.color_detector.debounce.get(&key)
        });
        cx.executor().advance_clock(delay);
        assert!(answer_colors(&receiver, answer_time, cx));
    }
    workbench.update(cx, |workbench, cx| workbench.color_detector_content_changed(cx));
    cx.executor().advance_clock(answer_time - Duration::from_millis(1));
    assert!(!answer_colors(&receiver, Duration::ZERO, cx), "the answers took 3000ms, so the debounce is 3000ms, not RECOMPUTE_TIME");
    cx.executor().advance_clock(Duration::from_millis(1));
    assert!(answer_colors(&receiver, Duration::ZERO, cx));
}
