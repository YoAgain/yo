//! The trust roots every platform pins (spec 4.1), read from its source: the same ones, for each hub its own.

const LIVE: &str = "hub.justyo.app";
const DEV: &str = "dev.justyo.app";

/// In use, its offline spare, the service seed's, the spare seed's (the development hub has none).
const LIVE_ROOTS: [&str; 4] = [
    "yj7lt_zG5IrePgCcIsK7gQoVqFDsmOBfUvO4NyK1GF0",
    "mJjpj2WXfUy95PRcuA4tl9b_gZxJzRZhyGFq9iVglHU",
    "3HgYx_QG93vH7s0dffekiDtUJklV1p2OLc8fJJUtjU8",
    "PDd2kPaQ6tFNeL6SjMIrdOFrXIRr5a6aGnAD4pF8mgc",
];
const DEV_ROOTS: [&str; 3] = [
    "kKVskVCuVwESdvLeYWAEVAQmT9mdwvkQ2uhOlnxXO3Q",
    "Fj-t9EAOsTDPSHPT1Y39FdbcIvl2I7aEEdqlcRAQc0c",
    "9YVoNTbrmBmKdRfmALnZkjI9_JUuJ3qJjTnRpy6z5zE",
];

const SOURCES: [(&str, &str); 3] = [
    ("iOS", include_str!("../../../apps/ios/YoApp/Sources/YoApp/Shared/Hub.swift")),
    ("Android and Wear", include_str!("../../../apps/android/app/src/main/java/app/justyo/android/Hub.kt")),
    ("CLI", include_str!("../../../apps/cli/src/pins.rs")),
];

/// The quoted 32-byte keys (43 characters of base64url) of a source, each with the quoted host last named before it.
fn pinned(source: &str) -> Vec<(&str, &str)> {
    let mut host = "";
    let mut found = Vec::new();
    for (at, _) in source.match_indices('"') {
        let rest = &source[at + 1..];
        for known in [LIVE, DEV] {
            if rest.strip_prefix(known).is_some_and(|after| after.starts_with('"')) {
                host = known;
            }
        }
        let Some(key) = rest.get(..43).filter(|_| rest[43..].starts_with('"')) else { continue };
        if key.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_') {
            found.push((host, key));
        }
    }
    found
}

#[test]
fn every_platform_pins_the_same_trust_roots() {
    let want: Vec<_> =
        LIVE_ROOTS.iter().map(|root| (LIVE, *root)).chain(DEV_ROOTS.iter().map(|root| (DEV, *root))).collect();
    for (platform, source) in SOURCES {
        assert_eq!(pinned(source), want, "{platform}");
    }
    // The sending tool (`yo-send`) has the development hub's alone.
    let tool: Vec<_> = pinned(include_str!("../src/send.rs")).into_iter().map(|(_, root)| root).collect();
    assert_eq!(tool, DEV_ROOTS);
    // Each 32 bytes, none twice, none for both hubs.
    let mut roots: Vec<_> = want.iter().map(|(_, root)| oyip::unb64(root).unwrap()).collect();
    assert!(roots.iter().all(|root| root.len() == 32));
    roots.sort();
    roots.dedup();
    assert_eq!(roots.len(), LIVE_ROOTS.len() + DEV_ROOTS.len());
}
