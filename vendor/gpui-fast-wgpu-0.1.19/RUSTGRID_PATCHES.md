# gpui-fast-wgpu patches

`vendor/gpui-fast-wgpu` (0.1.22, for this fork's main) and `vendor/gpui-fast-wgpu-0.1.19` (for
upstream tags up to v0.1.23) are the crates.io `gpui-fast-wgpu` releases with the change below.
The sync workflow picks the copy whose version matches the tag's `Cargo.lock` and fails rather
than guess if a future tag pins a version that has not been vendored yet.

## Do not enable wgpu's indirect-draw validation

`src/wgpu_context.rs`, in `WgpuContext::instance`: the instance was created with
`wgpu::InstanceFlags::default()`. In release builds that default is exactly
`VALIDATION_INDIRECT_CALL`, which makes wgpu-core compile two internal compute pipelines (to
validate indirect draw/dispatch arguments on the GPU) as part of device creation.

On Kylin V10 SP1's Mesa 20.0.8, llvmpipe segfaults while compiling those ES 3.1 compute
shaders (crash in `libEGL_mesa` dispatch, verified under gdb on Kylin V10 SP1):

```
 INFO gpui_wgpu::wgpu_context: Testing adapter: llvmpipe (LLVM 11.0.0, 128 bits) (Gl)...
DEBUG wgpu_hal::gles::device: Naga generated shader: #version 310 es ...
Segmentation fault (in libEGL_mesa)
```

That happens before any window appears, so a machine whose only adapter is llvmpipe cannot
start the app at all. The validation pipelines are a debugging aid — they check indirect
buffers before a draw, they do not change what is drawn — so the instance now asks for no
flags. Drop this patch (i.e. go back to `default()`) once the pinned wgpu no longer turns
indirect validation on by default in release builds, or once the target Mesa compiles these
shaders without crashing.

## Fall back to an installed monospace family

`src/cosmic_text_system.rs`, in `load_family`: a requested family with no face in the
database produced an empty candidate list ("no font found"). RustGrid's editor font on Linux
defaults to "Droid Sans Mono", which Ubuntu and Kylin do not ship; the miss then resolved
through the text system's proportional fallback stack (text in the wrong, proportional font,
when it rendered at all). When the requested name says "mono" and nothing matched, the
loader now retries with the monospace families desktops actually install — DejaVu Sans Mono,
Noto Sans Mono, Liberation Mono, Ubuntu Mono, Noto Sans Mono CJK — in that order. Sans
families are untouched: their fallback is the text system's stack, which knows the kind
being asked for.

## Prefer Rgba8Unorm atlas textures on the GL backend

`src/wgpu_context.rs`, in `select_color_texture_format`: the GL→Rgba8Unorm preference
existed only for wasm. On native GL the Bgra8Unorm atlas format was picked whenever the
adapter allowed it. wgpu-hal maps Bgra8Unorm to internal format RGBA8 with external
format BGRA (`src/gles/conv.rs`), and Mesa 20.0.8 llvmpipe (GLES 3.1 context) rejects
that combination in `glTexSubImage2D` with GL_INVALID_OPERATION — verified with an
isolated GLES probe on Kylin V10 SP1: R8 and RGBA uploads (client data or PBO) round-trip
correctly, BGRA fails and the texture stays zeroed. The window, borders and untextured
shapes render, but text glyphs and icons — everything drawn from the color atlas — are
invisible (window screenshot: 221 dark pixels in the whole window). Preferring
Rgba8Unorm on GL as well takes the swizzled upload path in `wgpu_atlas` and renders
correctly there. Vulkan is unaffected.

