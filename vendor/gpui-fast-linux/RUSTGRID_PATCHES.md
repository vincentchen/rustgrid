# gpui-fast-linux patches

`vendor/gpui-fast-linux` is the crates.io `gpui-fast-linux` 0.1.22 release (the Linux backend of
`gpui-fast` 0.1.22, the engine RustGrid builds against) with the change below. When the engine pin
moves, take the new release's sources and re-apply the hunk.

## Ask for an ARGB visual only when something can present it

`src/linux/x11/window.rs`, in `X11WindowState::new`: the window always used the first visual with
an alpha channel (a depth-32 ARGB visual) and fell back to the root visual only if the server had
none. On a session without a compositing GPU — a virtual machine, or llvmpipe where Mesa 20's EGL
has no config for an ARGB visual — wgpu's GL backend then had no presentable surface and the app
died while opening its main window:

```
ERROR wgpu_hal::vulkan::instance: enumerate_adapters: Initialization of an object has failed
 INFO gpui_wgpu::wgpu_context: Adapter llvmpipe (LLVM 11.0.0, 128 bits) (Gl) failed: no compatible surface formats
thread 'main' panicked: failed to open the main window: No GPU adapter found that can configure the display surface
```

The patched selection keeps the ARGB visual when the session has a compositor *and* the compositor
reports a GPU (the same `CompositorGpuHint` that adapter sorting already uses), and otherwise takes
the opaque visual. Without a compositing GPU the alpha channel was never composited anyway, so the
only visible difference is that window corners are no longer translucent.

Drop this patch when the pinned gpui-fast-linux stops requiring an ARGB visual unconditionally.
