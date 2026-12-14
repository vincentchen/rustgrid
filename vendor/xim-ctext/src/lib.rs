//! Currently only support utf8 mode

#![no_std]

extern crate alloc;

#[cfg(feature = "std")]
extern crate std;

use alloc::string::String;
use alloc::vec::Vec;
use core::fmt;

#[cfg(feature = "std")]
use std::io::{self, Write};

const UTF8_START: &[u8] = &[0x1B, 0x25, 0x47];
const UTF8_END: &[u8] = &[0x1B, 0x25, 0x40];

/// Wrapper for reduce allocation
#[derive(Clone, Copy)]
#[repr(transparent)]
pub struct CText<'s> {
    utf8: &'s str,
}

impl<'s> fmt::Debug for CText<'s> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.utf8)
    }
}

impl<'s> fmt::Display for CText<'s> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.utf8)
    }
}

impl<'s> CText<'s> {
    pub const fn new(utf8: &'s str) -> Self {
        Self { utf8 }
    }

    pub const fn len(self) -> usize {
        self.utf8.len() + UTF8_START.len() + UTF8_END.len()
    }

    #[cfg(feature = "std")]
    pub fn write(self, mut out: impl Write) -> io::Result<usize> {
        let mut writed = 0;
        writed += out.write(UTF8_START)?;
        writed += out.write(self.utf8.as_bytes())?;
        writed += out.write(UTF8_END)?;
        Ok(writed)
    }
}

/// Encoding utf8 to COMPOUND_TEXT with utf8 escape
pub fn utf8_to_compound_text(text: &str) -> Vec<u8> {
    let mut ret = Vec::with_capacity(text.len() + 6);
    ret.extend_from_slice(UTF8_START);
    ret.extend_from_slice(text.as_bytes());
    ret.extend_from_slice(UTF8_END);
    ret
}

#[derive(Debug, Clone)]
pub enum DecodeError {
    InvalidEncoding,
    UnsupportedEncoding,
    Utf8Error(alloc::string::FromUtf8Error),
}

impl From<alloc::string::FromUtf8Error> for DecodeError {
    fn from(err: alloc::string::FromUtf8Error) -> Self {
        DecodeError::Utf8Error(err)
    }
}

impl fmt::Display for DecodeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidEncoding => write!(f, "Invalid compound text"),
            Self::UnsupportedEncoding => write!(f, "This encoding is not supported yet"),
            Self::Utf8Error(e) => write!(f, "Not a valid utf8 {}", e),
        }
    }
}

macro_rules! decode {
    ($decoder:expr, $out:expr, $bytes:expr, $last:expr) => {
        loop {
            let (ret, _, _) = $decoder.decode_to_string($bytes, $out, $last);

            match ret {
                encoding_rs::CoderResult::InputEmpty => break,
                encoding_rs::CoderResult::OutputFull => {
                    $out.reserve(
                        $decoder
                            .max_utf8_buffer_length($bytes.len())
                            .unwrap_or_default(),
                    );
                }
            }
        }
    };
}

pub fn compound_text_to_utf8(bytes: &[u8]) -> Result<String, DecodeError> {
    let mut iter = bytes.iter();

    match iter.next() {
        None => Ok(String::new()),
        Some(0x1B) => {
            match (iter.next(), iter.next()) {
                // UTF-8
                (Some(0x25), Some(0x47)) => {
                    let left = iter.as_slice();
                    // RUSTGRID_PATCH: the terminator is optional in practice; subtracting
                    // unconditionally panicked (overflow) on a short or unterminated string.
                    let text = left.strip_suffix(UTF8_END).unwrap_or(left);
                    Ok(String::from_utf8(text.to_vec())?)
                }
                // 94N
                (Some(0x24), Some(0x28)) => match iter.next() {
                    // JP
                    Some(0x42) => {
                        let left = iter.as_slice();
                        let mut decoder =
                            encoding_rs::ISO_2022_JP.new_decoder_without_bom_handling();
                        let mut out = String::new();

                        decode!(decoder, &mut out, &[0x1B, 0x24, 0x42], false);
                        decode!(decoder, &mut out, left, true);

                        Ok(out)
                    }

                    // CN
                    // RUSTGRID_PATCH: GB2312-80 in G0 (7-bit EUC-CN) used to be rejected,
                    // and zed-xim turned the error into a panic: typing Chinese with an
                    // XIM input method aborted the app.
                    Some(0x41) => Ok(decode_gb2312_7bit(iter.as_slice())),

                    // KR
                    Some(0x43) => Err(DecodeError::UnsupportedEncoding),

                    _ => Err(DecodeError::InvalidEncoding),
                },
                // Invalid encode
                _ => Err(DecodeError::InvalidEncoding),
            }
        }
        // unescaped string
        Some(_) => Ok(String::from_utf8(bytes.to_vec())?),
    }
}

/// Decode the 7-bit GB2312 stream that follows a `ESC $ ( A` designation.
///
/// The 7-bit form is EUC-CN with the high bit cleared, so each byte gets it back
/// and the pairs are decoded as GBK (a superset of GB2312). `ESC ( B` switches
/// back to ASCII; other escape sequences are skipped.
fn decode_gb2312_7bit(bytes: &[u8]) -> String {
    let mut out = String::new();
    let mut chinese = true;
    let mut pending: Vec<u8> = Vec::new();
    let mut index = 0;
    while index < bytes.len() {
        let byte = bytes[index];
        if byte == 0x1B {
            flush_gb2312(&mut out, &mut pending, chinese);
            if bytes.get(index + 1) == Some(&0x24) && bytes.get(index + 2) == Some(&0x28) {
                chinese = bytes.get(index + 3) == Some(&0x41);
                index += 4;
            } else if bytes.get(index + 1) == Some(&0x28) {
                chinese = false;
                index += 3;
            } else {
                index += 1;
            }
            continue;
        }
        if chinese && (0x21..=0x7E).contains(&byte) {
            pending.push(byte | 0x80);
        } else if chinese {
            flush_gb2312(&mut out, &mut pending, true);
            out.push(char::from(byte));
        } else {
            pending.push(byte);
        }
        index += 1;
    }
    flush_gb2312(&mut out, &mut pending, chinese);
    out
}

fn flush_gb2312(out: &mut String, pending: &mut Vec<u8>, chinese: bool) {
    if pending.is_empty() {
        return;
    }
    if chinese {
        let mut decoder = encoding_rs::GBK.new_decoder_without_bom_handling();
        let mut decoded = String::new();
        decode!(decoder, &mut decoded, pending.as_slice(), true);
        out.push_str(&decoded);
    } else {
        out.push_str(&String::from_utf8_lossy(pending));
    }
    pending.clear();
}

#[cfg(test)]
mod tests {
    #[test]
    fn korean() {
        const UTF8: &str = "가나다";
        const COMP: &[u8] = &[
            27, 37, 71, 234, 176, 128, 235, 130, 152, 235, 139, 164, 27, 37, 64,
        ];
        assert_eq!(crate::utf8_to_compound_text(UTF8), COMP);
        assert_eq!(crate::compound_text_to_utf8(COMP).unwrap(), UTF8);
    }

    #[test]
    fn iso_2011_jp() {
        const UTF8: &str = "東京";
        const COMP: &[u8] = &[27, 36, 40, 66, 69, 108, 53, 126];
        assert_eq!(crate::compound_text_to_utf8(COMP).unwrap(), UTF8);
    }

    #[test]
    fn gb2312_chinese() {
        // ESC $ ( A, then 中文 in 7-bit EUC-CN (GB2312 D6D0 CEC4 minus 0x80).
        const COMP: &[u8] = &[27, 36, 40, 65, 86, 80, 78, 68];
        assert_eq!(crate::compound_text_to_utf8(COMP).unwrap(), "中文");
    }

    #[test]
    fn gb2312_then_ascii() {
        // ESC $ ( A 中文 ESC ( B abc
        const COMP: &[u8] = &[
            27, 36, 40, 65, 86, 80, 78, 68, 27, 40, 66, 97, 98, 99,
        ];
        assert_eq!(crate::compound_text_to_utf8(COMP).unwrap(), "中文abc");
    }

    #[test]
    fn utf8_without_terminator() {
        const COMP: &[u8] = &[27, 37, 71, 228, 184, 173];
        assert_eq!(crate::compound_text_to_utf8(COMP).unwrap(), "中");
    }
}
