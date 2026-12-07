use std::path::PathBuf;

use exthost::scan::{ScannedExtension, scan_extension};

struct Fixture {
    root: PathBuf,
}

impl Fixture {
    fn new(name: &str) -> Self {
        let root = std::env::temp_dir().join(format!("cli-process-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&root).unwrap();
        Fixture { root }
    }

    fn built_in(&self, name: &str) -> ScannedExtension {
        let folder = self.root.join("builtin").join(name);
        std::fs::create_dir_all(&folder).unwrap();
        let manifest = serde_json::json!({ "name": name, "publisher": "vscode", "version": "1.0.0", "engines": { "vscode": "^1.0.0" } });
        std::fs::write(folder.join("package.json"), manifest.to_string()).unwrap();
        scan_extension(&folder, true).unwrap()
    }

    fn run(&self, args: &[&str], system: &[ScannedExtension]) -> anyhow::Result<String> {
        let args: Vec<String> = args.iter().map(|arg| arg.to_string()).collect();
        let (parsed, _) = crate::argv::parse_and_validate(&args).unwrap();
        let mut out = Vec::new();
        super::run(&parsed, &self.root, &self.root, system, &mut out)?;
        Ok(String::from_utf8(out).unwrap())
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

#[test]
fn locate_extension_finds_a_built_in() {
    let fixture = Fixture::new("locate");
    let git = fixture.built_in("git");
    let located = fixture.run(&["--locate-extension", "vscode.git"], &[git]).unwrap();
    assert_eq!(located, format!("{}\n", fixture.root.join("builtin").join("git").display()));
}

#[test]
fn uninstall_extension_refuses_a_built_in() {
    let fixture = Fixture::new("uninstall-builtin");
    let git = fixture.built_in("git");
    let output = fixture.run(&["--uninstall-extension", "vscode.git"], &[git]).unwrap();
    assert_eq!(output, "Extension 'vscode.git' is a Built-in extension and cannot be uninstalled\n");
}

#[test]
fn install_source_alone_runs_in_the_cli_process() {
    let fixture = Fixture::new("install-source");
    let args = vec!["--install-source".to_string(), "setup".to_string()];
    assert!(super::handles(&crate::argv::parse_and_validate(&args).unwrap().0));
    assert_eq!(fixture.run(&["--install-source", "setup"], &[]).unwrap(), "");
}

#[test]
fn signature_verification_follows_the_user_setting() {
    let fixture = Fixture::new("verify-signature");
    let settings = fixture.root.join("settings.json");
    assert!(super::verify_signature(&settings), "on without a settings file");
    std::fs::write(&settings, "{\n  // off for a private gallery\n  \"extensions.verifySignature\": false,\n}").unwrap();
    assert!(!super::verify_signature(&settings));
    std::fs::write(&settings, "{ \"extensions.verifySignature\": \"no\" }").unwrap();
    assert!(super::verify_signature(&settings), "a value that is not a boolean keeps it on");
}
