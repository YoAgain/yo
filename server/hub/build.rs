//! Which yo and which Murmur this binary is built from (`yo-hub --version`): the git revision of this checkout and of
//! the Murmur path `Cargo.toml` names, "-dirty" if its tree has changes. `YO_HUB_REV` / `YO_MURMUR_REV` set at build
//! time win (a build without git, a container).
use std::path::{Path, PathBuf};
use std::process::Command;

fn git(dir: &Path, args: &[&str]) -> Option<String> {
    let out = Command::new("git").arg("-C").arg(dir).args(args).output().ok()?;
    out.status.success().then(|| String::from_utf8_lossy(&out.stdout).trim().to_owned())
}

/// The revision of the git checkout `dir` is in, "-dirty" when it has changes; and the files whose change means a
/// new revision (HEAD and the ref it names).
fn revision(dir: &Path) -> (String, Vec<PathBuf>) {
    let Some(head) = git(dir, &["rev-parse", "HEAD"]) else { return ("unknown".into(), Vec::new()) };
    let dirty = git(dir, &["status", "--porcelain", "--untracked-files=no"]).is_some_and(|s| !s.is_empty());
    let mut watched = Vec::new();
    if let Some(git_dir) = git(dir, &["rev-parse", "--absolute-git-dir"]) {
        let git_dir = PathBuf::from(git_dir);
        watched.push(git_dir.join("HEAD"));
        if let Some(name) = git(dir, &["symbolic-ref", "-q", "HEAD"]) {
            if let Some(common) = git(dir, &["rev-parse", "--git-common-dir"]) {
                let common = if Path::new(&common).is_absolute() { PathBuf::from(common) } else { dir.join(common) };
                watched.push(common.join(name));
            }
        }
    }
    (if dirty { format!("{head}-dirty") } else { head }, watched)
}

/// The Murmur path of `murmur = { path = "…" }` in this package's manifest, from the package's directory.
fn murmur_path(manifest_dir: &Path) -> Option<PathBuf> {
    let manifest = std::fs::read_to_string(manifest_dir.join("Cargo.toml")).ok()?;
    let line = manifest.lines().find(|l| l.trim_start().starts_with("murmur ") || l.trim_start().starts_with("murmur="))?;
    let path = line.split("path").nth(1)?.split('"').nth(1)?;
    Some(manifest_dir.join(path))
}

fn main() {
    let manifest_dir = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").expect("set by cargo"));
    println!("cargo:rerun-if-changed=Cargo.toml");
    for (name, dir) in [("YO_HUB_REV", Some(manifest_dir.clone())), ("YO_MURMUR_REV", murmur_path(&manifest_dir))] {
        println!("cargo:rerun-if-env-changed={name}");
        let rev = match (std::env::var(name), dir) {
            (Ok(given), _) if !given.is_empty() => given,
            (_, Some(dir)) => {
                let (rev, watched) = revision(&dir);
                for file in watched {
                    println!("cargo:rerun-if-changed={}", file.display());
                }
                if name == "YO_MURMUR_REV" {
                    // A change in Murmur's tree makes it "-dirty" (or no longer).
                    println!("cargo:rerun-if-changed={}", dir.join("src").display());
                    println!("cargo:rerun-if-changed={}", dir.join("Cargo.toml").display());
                }
                rev
            }
            _ => "unknown".into(),
        };
        println!("cargo:rustc-env={name}={rev}");
    }
}
