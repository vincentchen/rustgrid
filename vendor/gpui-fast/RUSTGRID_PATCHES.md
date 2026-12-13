# gpui-fast patches

`vendor/gpui-fast` (0.1.22, for this fork's main) and `vendor/gpui-fast-0.1.19` (for upstream
tags up to v0.1.23) are the crates.io `gpui-fast` releases with the change below. The sync
workflow picks the copy whose version matches the tag's `Cargo.lock` and fails rather than
guess if a future tag pins a version that has not been vendored yet.

## Put CJK families in the fallback stack before DejaVu Sans

`src/text_system.rs`, in `TextSystem::new`: the hard-coded fallback stack tried every family
that is not installed in order — IBM Plex Sans (via `.ZedSans`), Helvetica, Segoe UI, Ubuntu,
Adwaita Sans, Cantarell, Noto Sans, DejaVu Sans, Arial. On a Chinese desktop such as Kylin
V10 SP1 none of the early entries is installed under those exact family names (Kylin's font
is "Noto Sans CJK SC"), so resolution landed on DejaVu Sans. DejaVu has no CJK glyphs, and
the UI font probe in gpui-component then names DejaVu Sans on the theme: the window opens,
but every Chinese character is missing.

The patch inserts "Noto Sans CJK SC", "Noto Sans CJK TC", "Noto Sans CJK", "Noto Sans SC",
"WenQuanYi Micro Hei" and "Droid Sans Fallback" between "Noto Sans" and "DejaVu Sans". On a
desktop with any of those installed they now win; everywhere else they simply miss and the
stack behaves as before.

Drop this patch when the pinned gpui-fast ships a CJK-capable fallback stack.
