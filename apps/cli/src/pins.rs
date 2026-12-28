//! The public pins of the two hubs the apps know (as `Hub.kt` / `Hub.swift`): taken when the hub is one of them and
//! no flag or environment gives its own. No private key here.

/// The hub a fresh `yo` talks to: the live one, as the store apps.
pub const DEFAULT_HUB: &str = "https://hub.justyo.app";

pub struct Pins {
    pub host: &'static str,
    /// In use and an offline spare, then those of the service seed and (live) its spare.
    pub trust_roots: &'static [&'static str],
    pub zk_params: &'static str,
}

pub const PINS: &[Pins] = &[
    Pins {
        host: "hub.justyo.app",
        trust_roots: &[
            "yj7lt_zG5IrePgCcIsK7gQoVqFDsmOBfUvO4NyK1GF0",
            "mJjpj2WXfUy95PRcuA4tl9b_gZxJzRZhyGFq9iVglHU",
            "3HgYx_QG93vH7s0dffekiDtUJklV1p2OLc8fJJUtjU8",
            "PDd2kPaQ6tFNeL6SjMIrdOFrXIRr5a6aGnAD4pF8mgc",
        ],
        zk_params: "ALb95DB0Ug3_2sTqjQrBkwhU80zTvUUOepEXF_UIP94kpNslgM89eclAFgszuPloThXdfYihyreYIu_4EH7R8yoOGMKgWiIwxjUcjjuX-n664-nDWet72Epx7NRonkZpBtCTv5Wdy6KVNrRwyb6gS5K3kkOLza9T2wx-jUUri-Q4auRulgrLoJ5WTldL5x2HIXeLvv2lQHjEfvbKUKl3dm-A92r8aHYBP2nsoAykAJ5U4oWvsDRGTnLdtMy-CIM4O5TuZLI7NB6mLOUSsCJKU4cZgz0LsglhzS6V9Jsa64kZzoIsqOIqJm9a-zsRCo7zkWTDRK1C5M77AtPil6OdejogIsru0LXoD74GYO0OjY8XEMPrxcRdqrcVUb1mhFxIGwJxGkaEx9Z-a0q4Oti8mO11d0R1OrTBrM8R_SAuo_FnlKRAkyHrya3EsJGeUenYsNgeYkGV8Dw2QZdKTJZKQHPQHnl1HuT0XJU8QzsXMTFMymujijlIPgF3-5X0TKqPE86rDH2fzXcmfo2nsckJ560DRW8VA2jV3wcKPa3i_hFqJklg7iqMm9Zi-s0dkLxgY6GK69MspMf5imJ7eVYLzlIY2Dr9AxIDIytElgpXsugufEtCC4gBn2N2dpfC6qiQKOpZ7_TL3wmFiFayGsplxPz4alSfEPvfEceIU0x7ZzxlfPsBh48ne0GtldAyg4v8t0C2Pmz5qZSVqQSfbhu_AS3O2gVOeRf1E0wqBkfuz97PPbX0R_MpUD9FmAFC2DTnTkS4kU-ygDsFRDe8bRTTHoXNfn9Caby2jlp5ZQKSfipR_HmLO5mG8PwyxzP5EQ0PVcBIozgHanfhgSUku_cXiDFOxLZfbhALRp3yWAYnG5myHGnLJhzld8RJtIxsJ0QnAA",
    },
    Pins {
        host: "dev.justyo.app",
        trust_roots: &[
            "kKVskVCuVwESdvLeYWAEVAQmT9mdwvkQ2uhOlnxXO3Q",
            "Fj-t9EAOsTDPSHPT1Y39FdbcIvl2I7aEEdqlcRAQc0c",
            "9YVoNTbrmBmKdRfmALnZkjI9_JUuJ3qJjTnRpy6z5zE",
        ],
        zk_params: "AABte-FyyNG7G0rm_Swi9dLOf6khh32C0-TmfHELCW5J4k4m_beuhn-LDZ6GFT19xzzza_-DQfEKUPdsKy99Knl4FgkgVTu8j8yZP5JoagLdul10PyCTaUcx649Z-JJuUWidD_T_ZYOgvSS61z9QixJQB6LAB_k0AYFY563qzWItEncY_vD68l2OUM1aTDNuXO6QeT0MgeRwrlsqLhF10C2SMQJotdkaEOGAMdr4E261qG0CNuVEua6ojEXs7BXCOpTIPvZhkxQf6N2-WWXVXyrm65kQSDkE32SYFSTxhP9dNNdVop_SDJE24rMYPJy1SH5DD1gs7Y67w0RNQIooUHmaUn3WlOjHXFMgwHpDDMGlDuMqgEMkz1D-ArhgAoYsXG6LduuWJgSRWi3KED6jZRm2QCUpd_LIkZKR2vmQp_Y68IvRf_myayJE33VuqTbfT0jp9KBeiJuIOdqubZBWb2vG_jI0ihgyFRJPTrFtpW0iv1tpngyN0m7_V3I-jUlzIGQSJRJDvDvlEvKPMDeA9Sc2Nh5tRY3JiMTqcFwCVMsbCujL_mhC4VBfXUFy-urGdLiqdTBZF53mInuT_yR8VFoSPLeTi7mHnRSlACAnh_GFnE80FlbXVEbW8EdMXzwycwLy3GajU4z0wOLmeI58jYlwZw8A-dNcB2CHG4zBwpkTiD2ZHZcdAL4kSljBUqE2Tml9cfKtGzqcvH7zrxOhjCL6Sn9IyV36TVf6lKf-oRjDHsPHP9pSp3apVZfG1dEdRQr2UEvHRHla3C8jQrte8e02zrqQwG0KxsUTueOVgiVsWtaUV3YohIHtxbSUOljwoaA-iRmPQsvUHgcpL2UoOghIMYvKSbwRIde_-NYhyQVSCBpcgz5bhRbHcc-uS_j7Qg",
    },
];

/// The dev hub's network: a test network, where its operator may reset the vaults (they are made again here).
pub const TEST_NETWORK: &str = "dev.justyo.app";

/// A hub URL's host, lowercase: after the scheme, before the path, without user info or port. None for one
/// without a scheme of `http`/`https` or with a bracketed (IPv6) host.
pub fn host(url: &str) -> Option<String> {
    let (scheme, rest) = url.split_once("://")?;
    if !scheme.eq_ignore_ascii_case("https") && !scheme.eq_ignore_ascii_case("http") {
        return None;
    }
    let authority = rest.split(['/', '?', '#']).next()?;
    let host = authority.rsplit_once('@').map_or(authority, |(_, host)| host);
    if host.starts_with('[') {
        return None;
    }
    let host = host.split(':').next()?.to_ascii_lowercase();
    (!host.is_empty()).then_some(host)
}

/// The pins for a hub URL, if it is one of the known hubs.
pub fn for_hub(url: &str) -> Option<&'static Pins> {
    let host = host(url)?;
    PINS.iter().find(|p| p.host == host)
}

/// The known hub whose trust roots all of `roots` are: its network, whatever address it is reached at (a service's
/// `127.0.0.1`). A hub of other roots gives no sender a certificate that holds here.
pub fn network_of(roots: &[[u8; 32]]) -> Option<&'static str> {
    let pinned = |pins: &Pins, root: &[u8; 32]| pins.trust_roots.iter().any(|pin| *pin == oyip::b64(root));
    PINS.iter().find(|pins| !roots.is_empty() && roots.iter().all(|root| pinned(pins, root))).map(|pins| pins.host)
}

#[cfg(test)]
mod tests {
    use super::host;

    #[test]
    fn a_hub_urls_host() {
        assert_eq!(host("https://hub.justyo.app").as_deref(), Some("hub.justyo.app"));
        assert_eq!(host("HTTPS://Dev.JustYo.app:443/v1").as_deref(), Some("dev.justyo.app"));
        assert_eq!(host("http://127.0.0.1:8080").as_deref(), Some("127.0.0.1"));
        // User info is not the host: this is the live hub, not the dev one.
        assert_eq!(host("https://dev.justyo.app:pw@hub.justyo.app").as_deref(), Some("hub.justyo.app"));
        assert_eq!(host("hub.justyo.app"), None);
        assert_eq!(host("ftp://hub.justyo.app"), None);
        assert_eq!(host("http://[::1]:8080"), None);
    }
}
