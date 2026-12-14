# xim-ctext patches

`vendor/xim-ctext` is the crates.io `xim-ctext` 0.3.0 release (the XIM COMPOUND_TEXT codec
behind `zed-xim`, used by GPUI's X11 input method support) with the changes below.

## Decode Chinese COMPOUND_TEXT (GB2312-80)

`src/lib.rs`, in `compound_text_to_utf8`: `ESC $ ( A` (GB2312-80 designated into G0) returned
`DecodeError::UnsupportedEncoding`, so any Chinese text an XIM input method sent in that
encoding failed to decode. `zed-xim` turned that error into a panic, aborting the app the
moment Chinese was typed into an editor. The bytes are 7-bit EUC-CN, so they are restored to
8-bit and decoded as GBK (a superset of GB2312), with `ESC ( B` switching back to ASCII.
Unit tests cover plain Chinese, Chinese followed by ASCII, and the UTF-8 path.

## No panic on a short UTF-8 escape sequence

The same function computed `left.len() - 3` to drop the `ESC % @` terminator; an unterminated
or short string underflowed and panicked. The terminator is now stripped only when present.
