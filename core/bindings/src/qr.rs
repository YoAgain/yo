//! QR codes for platforms without a built-in generator (watchOS has no CoreImage).

use qrcode::{Color, EcLevel};

/// A QR code's modules, row-major (1 = dark, 0 = light), without a quiet zone; the caller draws the quiet zone.
#[derive(Debug, PartialEq, Eq, uniffi::Record)]
pub struct QrCode {
    pub width: u32,
    pub modules: Vec<u8>,
}

/// The most bytes a QR code holds at level M (version 40); longer text is refused before it is parsed.
const MOST: usize = 2331;

/// Encodes `text` as a QR code at error-correction level M; `None` when it does not fit.
#[uniffi::export]
pub fn qr_code(text: String) -> Option<QrCode> {
    if text.len() > MOST {
        return None;
    }
    let code = qrcode::QrCode::with_error_correction_level(text.as_bytes(), EcLevel::M).ok()?;
    let width = u32::try_from(code.width()).ok()?;
    let modules = code.into_colors().into_iter().map(|c| u8::from(c == Color::Dark)).collect();
    Some(QrCode { width, modules })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn encodes_short_text_with_finder_corners() {
        let code = qr_code("yo".into()).expect("short text fits in a QR code");
        assert!(code.width == 21 || code.width == 25);
        let width = code.width as usize;
        assert_eq!(code.modules.len(), width * width);
        assert!(code.modules.iter().all(|&m| m == 0 || m == 1));
        // The three 7x7 finder patterns sit at top-left, top-right and bottom-left, each framed by dark corners.
        let at = |x: usize, y: usize| code.modules[y * width + x];
        for (ox, oy) in [(0, 0), (width - 7, 0), (0, width - 7)] {
            for (dx, dy) in [(0, 0), (6, 0), (0, 6), (6, 6)] {
                assert_eq!(at(ox + dx, oy + dy), 1, "finder corner at ({}, {})", ox + dx, oy + dy);
            }
        }
    }

    #[test]
    fn rejects_text_past_capacity() {
        assert_eq!(qr_code("a".repeat(5000)), None);
        assert!(qr_code("a".repeat(MOST)).is_some(), "the most bytes still fit");
        assert_eq!(qr_code("a".repeat(MOST + 1)), None);
    }
}
