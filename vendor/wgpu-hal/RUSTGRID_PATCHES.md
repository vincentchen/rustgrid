# wgpu-hal patches

`vendor/wgpu-hal` is the crates.io `wgpu-hal` 30.0.1 release (the version `gpui-fast-wgpu`
0.1.19 pins) with the change below. Keep it in step with that release: when the pin moves, take
the new release's sources and re-apply the hunk rather than merging this copy forward.

## Present to an XCB window on Mesa before 21

`src/gles/egl.rs`, in `Instance::init`: when the window reports an `Xcb` display handle and the
EGL client exposes `EGL_EXT_platform_x11` but not `EGL_EXT_platform_xcb`, the instance used to
fall through to the surfaceless platform. Surfaceless has no window configs, so
`choose_config` (also in this file) settled on an off-screen config, the surface was marked
`presentable: false`, and `Surface::get_capabilities` reported no formats. An application with
only the GL backend — no working Vulkan driver — then could not open a window at all:

```
ERROR wgpu_hal::vulkan::instance: enumerate_adapters: Initialization of an object has failed
 INFO gpui_wgpu::wgpu_context: Adapter llvmpipe (LLVM 11.0.0, 128 bits) (Gl) failed: no compatible surface formats
thread 'main' panicked: failed to open the main window: No GPU adapter found that can configure the display surface
```

Mesa 21 and newer expose `EGL_EXT_platform_xcb` and never reached the fallback. Kylin V10 SP1
ships Mesa 20.0.8, so on a Kylin machine whose GPU has no Vulkan driver (a VM with llvmpipe, or
a GPU the shipped ICDs do not cover) the app died on start. The patched arm takes the default display (`eglGetDisplay(EGL_DEFAULT_DISPLAY)`) instead.
Window ids are valid on any connection to the same server, so the surface can present. Asking
for the platform display does not work: Mesa 20.0.8 segfaults inside
`eglGetPlatformDisplay(EGL_PLATFORM_X11_KHR, NULL, ...)` because it dereferences the null
`Display*` we would have to pass (verified on Kylin V10 SP1 under Xvfb, and the
`eglGetDisplay(NULL)` path verified the other way).

Drop this patch once the pinned wgpu-hal no longer needs it.

## Prefer a context that can compile compute shaders

`src/gles/egl.rs`, in `Inner::create`: upstream tries a desktop OpenGL 3.3 context first and
only falls back to OpenGL ES if that fails. A 3.3 core context has no compute shaders in its
GLSL version (3.30), so naga refuses the internal compute pipelines wgpu-core creates for
indirect-draw validation, the device is lost during `request_device`, and no adapter is usable:

```
ERROR wgpu_core::indirect_validation: indirect-validation error: ComputePipeline(Internal("The selected version doesn't support Features(BUFFER_STORAGE | COMPUTE_SHADER | DYNAMIC_ARRAY_SIZE)"))
 INFO gpui_wgpu::wgpu_context: Adapter llvmpipe (LLVM 11.0.0, 128 bits) (Gl) failed: Failed to create wgpu device: Parent device is lost
```

llvmpipe in Mesa 20.0.8 tops out at desktop GL 3.3 core, but offers GLES 3.1 (GLSL ES 3.10),
which does have compute shaders. The patched order is desktop GL 4.3, then GLES 3.x, then
desktop GL 3.3 as a last resort for drivers with no GLES context at all. On drivers with a
modern desktop GL nothing changes.

## Pass an XCB window id to EGL by value, and stay off the platform-surface entry point

`src/gles/egl.rs`, in `Surface::configure`: an `Xcb` window was handed to
`eglCreateWindowSurface` as a pointer to its id. EGL's native window type for a window is the
id itself, and Mesa's X11 platform reads the value as the XID, so it rejected the pointer
with `EGL_BAD_NATIVE_WINDOW`.

The fallback arm in `Instance::init` also reports `WindowKind::Unknown` rather than `X11`.
Reporting `X11` routes surface creation through `eglCreatePlatformWindowSurface`, and Mesa
20.0.8 segfaults in that entry point when the display came from `eglGetDisplay` instead of
`eglGetPlatformDisplay` (verified on Kylin V10 SP1; the classic `eglCreateWindowSurface` on
the same display and window works). With both changes the GL backend creates a surface on
Mesa 20; without either, a Vulkan-less Kylin machine still cannot open a window. A surfaceless
display cannot present in the first place, so passing the id by value there changes nothing.

