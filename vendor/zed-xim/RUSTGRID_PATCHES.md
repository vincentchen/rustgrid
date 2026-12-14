# zed-xim patches

`vendor/zed-xim` is the crates.io `zed-xim` 0.4.0-zed release (the XIM protocol parser GPUI's
X11 input method support is built on) with the change below.

## Never abort on undecodable IME text

`src/client.rs`: the reset-IC, commit and preedit-draw replies decoded the IME's text with
`xim_ctext::compound_text_to_utf8(...).expect("Encoding Error")`. Any encoding the codec did
not understand therefore panicked and took the whole app down; Chinese COMPOUND_TEXT was one
of them (see `../xim-ctext/RUSTGRID_PATCHES.md`). A decode failure is now logged as a warning
and treated as empty text, so at worst that one IME update is dropped.

Drop this patch when the pinned zed-xim stops using `expect` there.
