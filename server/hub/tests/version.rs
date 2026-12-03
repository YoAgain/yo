//! `yo-hub --version` names the git revision of the Murmur it was built with, so a run can prove which Murmur is inside.
use std::path::Path;
use std::process::Command;

fn git(dir: &Path, args: &[&str]) -> String {
    let out = Command::new("git").arg("-C").arg(dir).args(args).output().unwrap();
    String::from_utf8(out.stdout).unwrap().trim().to_owned()
}

#[test]
fn version_names_the_hub_and_the_murmur_revision_it_was_built_with() {
    let out = Command::new(env!("CARGO_BIN_EXE_yo-hub")).arg("--version").env_clear().output().unwrap();
    assert!(out.status.success());
    let text = String::from_utf8(out.stdout).unwrap();
    let again = Command::new(env!("CARGO_BIN_EXE_yo-hub")).arg("version").env_clear().output().unwrap();
    assert_eq!(String::from_utf8(again.stdout).unwrap(), text, "the subcommand says the same");
    assert!(text.starts_with(&format!("yo-hub {} (yo ", env!("CARGO_PKG_VERSION"))), "{text}");
    // The Murmur path this package's manifest names, as build.rs reads it.
    let manifest = std::fs::read_to_string(Path::new(env!("CARGO_MANIFEST_DIR")).join("Cargo.toml")).unwrap();
    let line = manifest.lines().find(|l| l.trim_start().starts_with("murmur ")).unwrap();
    let murmur = Path::new(env!("CARGO_MANIFEST_DIR")).join(line.split('"').nth(1).unwrap());
    let head = git(&murmur, &["rev-parse", "HEAD"]);
    assert_eq!(head.len(), 40, "{head}");
    let named = text.trim().rsplit("murmur ").next().unwrap();
    assert!(named == head || named == format!("{head}-dirty"), "{text} vs {head}");
}
