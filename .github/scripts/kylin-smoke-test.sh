#!/usr/bin/env bash
# Start the packaged RustGrid binary inside a Kylin desktop V10 SP1 x86_64
# userland (glibc 2.31) and fail unless the window comes up.
#
# The userland is ghcr.io/distrotwin/kylin:v10sp1-base, a Kylin desktop V10 SP1
# environment bootstrapped from Kylin's public apt archive. The runner has no
# GPU, so this exercises the software GL path a Kylin desktop falls back to when
# its GPU has no usable Vulkan driver.
#
# Usage: kylin-smoke-test.sh /path/to/RustGrid
# Env: KYLIN_DIAG=1 also runs the EGL/Vulkan diagnostics.
set -euo pipefail

BIN=$(readlink -f "${1:?usage: kylin-smoke-test.sh /path/to/RustGrid}")
IMAGE=${KYLIN_IMAGE:-ghcr.io/distrotwin/kylin:v10sp1-base}
RUN_SECONDS=${KYLIN_RUN_SECONDS:-120}
DIAG=${KYLIN_DIAG:-0}
WORK=${KYLIN_WORK:-$(mktemp -d)}
mkdir -p "$WORK"

docker pull -q --platform linux/amd64 "$IMAGE"

docker run --rm --platform linux/amd64 \
  -v "$BIN:/opt/rustgrid/RustGrid:ro" \
  -v "$WORK:/out" \
  -e RUN_SECONDS="$RUN_SECONDS" \
  -e DIAG="$DIAG" \
  -e KYLIN_SKIP_NOTO="${KYLIN_SKIP_NOTO:-0}" \
  -e KYLIN_HIDE_CJK="${KYLIN_HIDE_CJK:-0}" \
  "$IMAGE" bash -c '
set -uo pipefail
export DEBIAN_FRONTEND=noninteractive
echo "stock fonts in the image:"
find /usr/share/fonts -type f 2>/dev/null | sort | head -n 40 || echo "(none)"
# A stalled connection to the Kylin archive used to hang for minutes; give apt a
# short timeout so it retries on a fresh connection instead.
APT="apt-get -o Acquire::http::Timeout=20 -o Acquire::Retries=6 -o Acquire::Check-Valid-Until=false"
$APT update -qq
FONT_PKGS="fonts-dejavu-core"
if [ "${KYLIN_SKIP_NOTO:-0}" != 1 ]; then
  FONT_PKGS="$FONT_PKGS fonts-noto-cjk fonts-noto-mono"
fi
$APT install -y -qq --no-install-recommends \
  xvfb xauth x11-apps x11-utils xdotool netpbm $FONT_PKGS \
  libxkbcommon0 libxkbcommon-x11-0 libxcb1 libxcb-xkb1 libxcb-render0 \
  libxcb-shape0 libxcb-xfixes0 libxcb-sync1 libxcb-shm0 libx11-6 libx11-xcb1 \
  libfontconfig1 libfreetype6 libxcursor1 libvulkan1 libegl1 libgles2 libglvnd0 \
  mesa-vulkan-drivers libgl1-mesa-dri

echo "glibc: $(ldd --version | head -n 1)"
echo "Vulkan ICDs:"; ls /usr/share/vulkan/icd.d/ 2>/dev/null || echo none
echo "DRI drivers:"; ls /usr/lib/x86_64-linux-gnu/dri/ 2>/dev/null | head -n 20 || echo none

if ldd /opt/rustgrid/RustGrid | grep -F "not found"; then
  : > /out/missing-libs
  exit 0
fi
ldd /opt/rustgrid/RustGrid | tee /out/ldd.txt

Xvfb :99 -screen 0 1600x1000x24 >/tmp/xvfb.log 2>&1 &
sleep 3
export DISPLAY=:99 RUST_LOG=info HOME=/root

if [ "${DIAG}" = 1 ]; then
  # Why can wgpu not use the GL adapter on this userland? Its gles backend only
  # treats a surface as presentable when an EGL config is EGL_NATIVE_RENDERABLE,
  # and Mesa on a GPU-less X server may only offer WINDOW_BIT configs. Probe the
  # three tiers wgpu-hal asks for, then try to present through the weak one.
  $APT install -y -qq --no-install-recommends gcc libc6-dev libegl1-mesa-dev libx11-dev >/dev/null
  cat > /tmp/eglprobe.c <<'"'"'EOF'"'"'
#include <EGL/egl.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static void try_tier(const char *name, EGLDisplay d, const EGLint *attrs) {
    EGLConfig cfg[512];
    EGLint n = 0;
    EGLBoolean ok = eglChooseConfig(d, attrs, cfg, 512, &n);
    printf("%-14s ok=%d configs=%d err=0x%x\n", name, ok, n, eglGetError());
    for (int i = 0; i < n && i < 3; i++) {
        EGLint vid = 0, native = 0, alpha = 0;
        eglGetConfigAttrib(d, cfg[i], EGL_NATIVE_VISUAL_ID, &vid);
        eglGetConfigAttrib(d, cfg[i], EGL_NATIVE_RENDERABLE, &native);
        eglGetConfigAttrib(d, cfg[i], EGL_ALPHA_SIZE, &alpha);
        printf("  cfg%d visual=0x%x native_renderable=%d alpha=%d\n", i, vid, native, alpha);
    }
}

static Window make_window(Display *x, Visual *visual, int depth) {
    XSetWindowAttributes swa;
    memset(&swa, 0, sizeof swa);
    swa.colormap = XCreateColormap(x, DefaultRootWindow(x), visual, AllocNone);
    swa.event_mask = StructureNotifyMask;
    Window w = XCreateWindow(x, DefaultRootWindow(x), 0, 0, 320, 200, 0, depth,
                             InputOutput, visual, CWColormap | CWEventMask, &swa);
    XMapWindow(x, w);
    XSync(x, False);
    return w;
}

static EGLSurface surf(EGLDisplay d, EGLConfig cfg, Window w, const char *how, int by_pointer) {
    EGLSurface s;
    if (by_pointer) {
        uint32_t id = (uint32_t)w;
        s = eglCreateWindowSurface(d, cfg, (EGLNativeWindowType)&id, NULL);
    } else {
        s = eglCreateWindowSurface(d, cfg, (EGLNativeWindowType)(uintptr_t)w, NULL);
    }
    printf("%-28s -> surface=%p err=0x%x\n", how, (void *)s, eglGetError());
    return s;
}

int main(void) {
    Display *x = XOpenDisplay(NULL);
    if (!x) { puts("probe: XOpenDisplay failed"); return 2; }
    EGLDisplay d = eglGetDisplay((EGLNativeDisplayType)x);
    EGLint maj, min;
    if (!eglInitialize(d, &maj, &min)) { printf("probe: eglInitialize failed 0x%x\n", eglGetError()); return 3; }
    printf("probe: EGL vendor=%s version=%s\n", eglQueryString(d, EGL_VENDOR), eglQueryString(d, EGL_VERSION));

    EGLint tier0[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT, EGL_NONE};
    EGLint tier1[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
                      EGL_SURFACE_TYPE, EGL_WINDOW_BIT, EGL_NONE};
    EGLint tier2[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
                      EGL_SURFACE_TYPE, EGL_WINDOW_BIT,
                      EGL_NATIVE_RENDERABLE, EGL_TRUE, EGL_NONE};
    /* What wgpu-hal actually asks for once it decides the framebuffer is sRGB. */
    EGLint wgpu_attrs[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
                           EGL_SURFACE_TYPE, EGL_WINDOW_BIT,
                           EGL_NATIVE_RENDERABLE, EGL_TRUE, EGL_ALPHA_SIZE, 8, EGL_NONE};
    try_tier("tier0", d, tier0);
    try_tier("tier1", d, tier1);
    try_tier("tier2", d, tier2);
    try_tier("wgpu", d, wgpu_attrs);

    EGLConfig cfg[512];
    EGLint n = 0, vid = 0;
    eglChooseConfig(d, wgpu_attrs, cfg, 512, &n);
    if (n == 0) return 0;
    eglGetConfigAttrib(d, cfg[0], EGL_NATIVE_VISUAL_ID, &vid);

    XVisualInfo vi = {0}, *vis = NULL;
    int cnt = 0;
    vi.visualid = (VisualID)vid;
    vis = XGetVisualInfo(x, VisualIDMask, &vi, &cnt);
    printf("probe: wgpu config visual=0x%x depth=%d found=%d\n", vid, cnt ? vis[0].depth : -1, cnt);
    if (cnt == 0) return 0;

    /* The window gpui creates is a 32-bit one; check the config can still take it. */
    XVisualInfo argb = {0}, *argb_vis = NULL;
    int argb_cnt = 0;
    XMatchVisualInfo(x, DefaultScreen(x), 32, TrueColor, &argb);
    if (argb.visualid) {
        argb_vis = XGetVisualInfo(x, VisualIDMask, &argb, &argb_cnt);
        printf("probe: depth-32 visual=0x%x found=%d\n", argb.visualid, argb_cnt);
    }

    Window w = make_window(x, vis[0].visual, vis[0].depth);
    EGLSurface s_value = surf(d, cfg[0], w, "matching window, by value", 0);
    EGLSurface s_ptr = surf(d, cfg[0], w, "matching window, by pointer", 1);

    EGLSurface ok = s_value != EGL_NO_SURFACE ? s_value : s_ptr;
    if (ok != EGL_NO_SURFACE) {
        EGLint ctx_attrs[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
        EGLContext ctx = eglCreateContext(d, cfg[0], EGL_NO_CONTEXT, ctx_attrs);
        printf("probe: eglCreateContext=%p err=0x%x\n", (void *)ctx, eglGetError());
        if (ctx != EGL_NO_CONTEXT) {
            printf("probe: eglMakeCurrent=%d err=0x%x\n", eglMakeCurrent(d, ok, ok, ctx), eglGetError());
            printf("probe: eglSwapBuffers=%d err=0x%x\n", eglSwapBuffers(d, ok), eglGetError());
        }
    }

    /* The patched wgpu-hal cannot pass a Display* it does not own, and Mesa 20 segfaults in
       eglGetPlatformDisplay(X11, NULL). Check that the default display path works instead. */
    EGLDisplay d2 = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    printf("probe: eglGetDisplay(NULL)=%p err=0x%x\n", (void *)d2, eglGetError());
    if (d2 != EGL_NO_DISPLAY && eglInitialize(d2, &maj, &min)) {
        EGLConfig cfg2[512];
        EGLint n2 = 0;
        eglChooseConfig(d2, wgpu_attrs, cfg2, 512, &n2);
        printf("probe: default-display wgpu configs=%d err=0x%x\n", n2, eglGetError());
        if (n2 > 0) {
            Window w2 = make_window(x, vis[0].visual, vis[0].depth);
            surf(d2, cfg2[0], w2, "default display, by value", 0);
        }
    }

    /* wgpu-hal prefers a desktop GL 3.3 context; llvmpipe caps there, and naga will not emit
       compute shaders for GLSL 330, which kills device creation. Check what GLES offers. */
    {
        extern const unsigned char *glGetString(unsigned int);
        EGLConfig cfg3[512];
        EGLint n3 = 0;
        eglBindAPI(EGL_OPENGL_ES_API);
        eglChooseConfig(d2, wgpu_attrs, cfg3, 512, &n3);
        for (int minor = 2; minor >= 0; minor--) {
            EGLint attrs[] = {EGL_CONTEXT_MAJOR_VERSION, 3, EGL_CONTEXT_MINOR_VERSION, minor, EGL_NONE};
            EGLContext c3 = eglCreateContext(d2, cfg3[0], EGL_NO_CONTEXT, attrs);
            printf("probe: GLES 3.%d context=%p err=0x%x\n", minor, (void *)c3, eglGetError());
            if (c3 == EGL_NO_CONTEXT) continue;
            if (eglMakeCurrent(d2, EGL_NO_SURFACE, EGL_NO_SURFACE, c3)) {
                printf("probe: GLES version=%s shading=%s\n",
                       glGetString(0x1F02), glGetString(0x8B8C));
            }
            break;
        }
        /* And the best desktop GL this driver will give us. */
        eglBindAPI(EGL_OPENGL_API);
        for (int major = 4; major >= 3; major--) {
            EGLint attrs[] = {EGL_CONTEXT_MAJOR_VERSION, major,
                              EGL_CONTEXT_MINOR_VERSION, major == 4 ? 3 : 3, EGL_NONE};
            EGLContext c4 = eglCreateContext(d2, cfg3[0], EGL_NO_CONTEXT, attrs);
            printf("probe: desktop GL %d.x context=%p err=0x%x\n", major, (void *)c4, eglGetError());
            if (c4 == EGL_NO_CONTEXT) continue;
            if (eglMakeCurrent(d2, EGL_NO_SURFACE, EGL_NO_SURFACE, c4)) {
                printf("probe: desktop version=%s shading=%s\n",
                       glGetString(0x1F02), glGetString(0x8B8C));
            }
            break;
        }
    }

    /* wgpu-hal calls eglCreatePlatformWindowSurface whenever its window kind is not Unknown.
       Our fallback display comes from eglGetDisplay, not a platform display; check whether
       mixing the two crashes Mesa 20. This runs last because it may segfault. */
    {
        typedef EGLSurface (*PlatSurf)(EGLDisplay, EGLConfig, void *, const EGLint *);
        PlatSurf fn = (PlatSurf)eglGetProcAddress("eglCreatePlatformWindowSurface");
        printf("probe: eglCreatePlatformWindowSurface=%p\n", (void *)fn);
        fflush(stdout);
        if (fn) {
            EGLConfig cfg4[64];
            EGLint n4 = 0;
            eglBindAPI(EGL_OPENGL_ES_API);
            eglChooseConfig(d2, wgpu_attrs, cfg4, 64, &n4);
            Window w4 = make_window(x, vis[0].visual, vis[0].depth);
            EGLSurface sp = fn(d2, cfg4[0], (void *)(uintptr_t)w4, NULL);
            printf("probe: platform surface on classic display=%p err=0x%x\n", (void *)sp, eglGetError());
        }
    }
    return 0;
}
EOF
  gcc -O1 -o /tmp/eglprobe /tmp/eglprobe.c -lEGL -lX11 -lGLESv2 -lGL && /tmp/eglprobe 2>&1 | tee /out/eglprobe.txt

  # Isolated Mesa check: upload a gradient texture four ways (client data vs PBO,
  # R8 vs RGBA/BGRA), draw it sampling the texture, and read the pixels back.
  $APT install -y -qq --no-install-recommends libgles2-mesa-dev >/dev/null 2>&1 || true
  cat > /tmp/texprobe.c <<'"'"'EOF'"'"'
#include <EGL/egl.h>
#include <GLES3/gl3.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const char *VS =
    "#version 300 es\n"
    "layout(location=0) in vec2 pos;\n"
    "layout(location=1) in vec2 uv;\n"
    "out vec2 vuv;\n"
    "void main(){ vuv = uv; gl_Position = vec4(pos, 0.0, 1.0); }\n";
static const char *FS =
    "#version 300 es\n"
    "precision mediump float;\n"
    "in vec2 vuv;\n"
    "out vec4 o;\n"
    "uniform sampler2D t;\n"
    "void main(){ o = texture(t, vuv); }\n";

static GLuint compile(GLenum type, const char *src) {
    GLuint s = glCreateShader(type);
    glShaderSource(s, 1, &src, NULL);
    glCompileShader(s);
    GLint ok = 0;
    glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char buf[1024];
        glGetShaderInfoLog(s, sizeof buf, NULL, buf);
        printf("shader log: %s\n", buf);
    }
    return s;
}

static GLuint run_case(const char *name, GLenum fmt, GLenum internal, int with_pbo,
                     const unsigned char *data, int nbytes) {
    const int W = 64, H = 64;
    GLuint tex;
    glGenTextures(1, &tex);
    glBindTexture(GL_TEXTURE_2D, tex);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glTexImage2D(GL_TEXTURE_2D, 0, internal, W, H, 0, fmt, GL_UNSIGNED_BYTE, NULL);
    if (with_pbo) {
        GLuint pbo;
        glGenBuffers(1, &pbo);
        glBindBuffer(GL_PIXEL_UNPACK_BUFFER, pbo);
        glBufferData(GL_PIXEL_UNPACK_BUFFER, nbytes, data, GL_STATIC_DRAW);
        glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, W, H, fmt, GL_UNSIGNED_BYTE, (void *)0);
        glBindBuffer(GL_PIXEL_UNPACK_BUFFER, 0);
        glDeleteBuffers(1, &pbo);
    } else {
        glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, W, H, fmt, GL_UNSIGNED_BYTE, data);
    }
    GLenum err = glGetError();
    printf("%-28s upload err=0x%x\n", name, err);
    fflush(stdout);
    return tex;
}

static GLuint prog, vao, dst_tex, fbo;

static void draw_and_read(const char *name, GLuint tex) {
    unsigned char px[64 * 64 * 4];
    glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    glViewport(0, 0, 64, 64);
    glUseProgram(prog);
    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_2D, tex);
    glUniform1i(glGetUniformLocation(prog, "t"), 0);
    glBindVertexArray(vao);
    glDrawArrays(GL_TRIANGLES, 0, 3);
    glFinish();
    glReadPixels(0, 0, 64, 64, GL_RGBA, GL_UNSIGNED_BYTE, px);
    long sum = 0;
    int nonzero = 0;
    for (int i = 0; i < 64 * 64; i++) {
        sum += px[i * 4];
        if (px[i * 4] || px[i * 4 + 1] || px[i * 4 + 2] || px[i * 4 + 3]) nonzero++;
    }
    printf("%-28s draw err=0x%x meanR=%.1f nonzero=%d first_row_r=%d,%d,%d,%d\n",
           name, glGetError(), (double)sum / (64 * 64), nonzero,
           px[0], px[4], px[8], px[12]);
    fflush(stdout);
}

int main(void) {
    EGLDisplay d = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    EGLint maj = 0, min = 0;
    if (!eglInitialize(d, &maj, &min)) { printf("texprobe: eglInitialize failed 0x%x\n", eglGetError()); return 1; }
    eglBindAPI(EGL_OPENGL_ES_API);
    EGLint cfg_attrs[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
                          EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8, EGL_NONE};
    EGLConfig cfg;
    EGLint n = 0;
    if (!eglChooseConfig(d, cfg_attrs, &cfg, 1, &n) || n == 0) { printf("texprobe: no config 0x%x\n", eglGetError()); return 1; }
    EGLint pb[] = {EGL_WIDTH, 64, EGL_HEIGHT, 64, EGL_NONE};
    EGLSurface surf = eglCreatePbufferSurface(d, cfg, pb);
    EGLint ctx_attrs[] = {EGL_CONTEXT_MAJOR_VERSION, 3, EGL_CONTEXT_MINOR_VERSION, 1, EGL_NONE};
    EGLContext ctx = eglCreateContext(d, cfg, EGL_NO_CONTEXT, ctx_attrs);
    if (ctx == EGL_NO_CONTEXT || !eglMakeCurrent(d, surf, surf, ctx)) {
        printf("texprobe: context failed 0x%x\n", eglGetError());
        return 1;
    }
    printf("texprobe: GL_VERSION=%s\n", glGetString(GL_VERSION));

    prog = glCreateProgram();
    glAttachShader(prog, compile(GL_VERTEX_SHADER, VS));
    glAttachShader(prog, compile(GL_FRAGMENT_SHADER, FS));
    glLinkProgram(prog);
    GLint linked = 0;
    glGetProgramiv(prog, GL_LINK_STATUS, &linked);
    printf("texprobe: program linked=%d err=0x%x\n", linked, glGetError());

    static const float verts[] = {-1,-1, 0,0,  3,-1, 2,0,  -1,3, 0,2};
    glGenVertexArrays(1, &vao);
    glBindVertexArray(vao);
    GLuint vbo;
    glGenBuffers(1, &vbo);
    glBindBuffer(GL_ARRAY_BUFFER, vbo);
    glBufferData(GL_ARRAY_BUFFER, sizeof verts, verts, GL_STATIC_DRAW);
    glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 16, (void *)0);
    glEnableVertexAttribArray(0);
    glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE, 16, (void *)8);
    glEnableVertexAttribArray(1);

    glGenTextures(1, &dst_tex);
    glBindTexture(GL_TEXTURE_2D, dst_tex);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, 64, 64, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    glGenFramebuffers(1, &fbo);
    glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, dst_tex, 0);
    printf("texprobe: fbo status=0x%x\n", glCheckFramebufferStatus(GL_FRAMEBUFFER));

    static unsigned char grad_r8[64 * 64];
    static unsigned char grad_rgba[64 * 64 * 4];
    for (int y = 0; y < 64; y++)
        for (int x = 0; x < 64; x++) {
            grad_r8[y * 64 + x] = (unsigned char)(x * 4);
            unsigned char *px = &grad_rgba[(y * 64 + x) * 4];
            px[0] = (unsigned char)(x * 4);
            px[1] = 128;
            px[2] = 255;
            px[3] = 255;
        }

    GLuint t;
    t = run_case("R8 client", GL_RED, GL_R8, 0, grad_r8, sizeof grad_r8);
    draw_and_read("R8 client", t);
    t = run_case("R8 pbo", GL_RED, GL_R8, 1, grad_r8, sizeof grad_r8);
    draw_and_read("R8 pbo", t);
    t = run_case("RGBA client", GL_RGBA, GL_RGBA8, 0, grad_rgba, sizeof grad_rgba);
    draw_and_read("RGBA client", t);
    t = run_case("RGBA pbo", GL_RGBA, GL_RGBA8, 1, grad_rgba, sizeof grad_rgba);
    draw_and_read("RGBA pbo", t);
    t = run_case("BGRA client", 0x80E1, GL_RGBA8, 0, grad_rgba, sizeof grad_rgba);
    draw_and_read("BGRA client", t);
    return 0;
}
EOF
  gcc -O1 -o /tmp/texprobe /tmp/texprobe.c -lEGL -lGLESv2 && /tmp/texprobe 2>&1 | tee /out/texprobe.txt || true
  gcc -O1 -o /tmp/eglprobe /tmp/eglprobe.c -lEGL -lX11 -lGLESv2 -lGL && /tmp/eglprobe 2>&1 | tee /out/eglprobe.txt
fi

if [ "${DIAG}" = 1 ]; then
  # Is any text actually drawn? Staying alive for 120 s does not prove the renderer
  # painted glyphs, so screenshot the Xvfb root while the app runs: a blank window
  # has a handful of unique colours, a rendered UI has thousands.
  $APT install -y -qq --no-install-recommends x11-apps x11-utils xdotool netpbm fontconfig 2>&1 | tail -n 3 || true
  which import xwd xwininfo xdotool xwdtopnm python3 || true
  echo "font families covering Chinese (fontconfig):"
  fc-list :lang=zh family 2>/dev/null | sort -u | head -n 20 || true
  if [ "${KYLIN_HIDE_CJK:-0}" = 1 ]; then
    mkdir -p /tmp/fontstash
    find /usr/share/fonts -iname "*cjk*" -exec mv -t /tmp/fontstash {} + 2>/dev/null || true
    echo "hid CJK font files:"
    ls /tmp/fontstash 2>/dev/null | head -n 20 || true
    fc-list :lang=zh family 2>/dev/null | sort -u | head -n 20 || true
  fi
  MESA_DEBUG=1 LIBGL_DEBUG=verbose RUST_LOG=info /opt/rustgrid/RustGrid >/tmp/app-shot.log 2>&1 &
  shot_pid=$!
  sleep 20
  xwininfo -root -children 2>/dev/null | head -n 40 || true
  wid=$(xdotool search --name RustGrid 2>/dev/null | head -n 1 || true)
  echo "app window id: ${wid:-none}"
  if [ -n "${wid:-}" ]; then
    xdotool getwindowname "$wid" 2>/dev/null || true
    xdotool getwindowgeometry "$wid" 2>/dev/null || true
  fi
  : > /tmp/import.err
  if [ -n "${wid:-}" ] && command -v xwd >/dev/null && command -v xwdtopnm >/dev/null; then
    xwd -silent -id "$wid" -out /tmp/screen.xwd 2>>/tmp/import.err || true
    xwdtopnm /tmp/screen.xwd > /tmp/screen.ppm 2>>/tmp/import.err || true
  elif command -v xwd >/dev/null && command -v xwdtopnm >/dev/null; then
    xwd -root -silent -out /tmp/screen.xwd 2>>/tmp/import.err || true
    xwdtopnm /tmp/screen.xwd > /tmp/screen.ppm 2>>/tmp/import.err || true
  fi
  cat /tmp/import.err || true
  kill "$shot_pid" 2>/dev/null || true
  sleep 2
  kill -9 "$shot_pid" 2>/dev/null || true
  tail -c 2000 /tmp/app-shot.log || true
  cp /tmp/app-shot.log /out/app-shot.log || true
  if [ -f /tmp/screen.ppm ]; then
    cp /tmp/screen.ppm /out/screen.ppm || true
    python3 - /tmp/screen.ppm <<'"'"'PYEOF'"'"' || true
import sys
data = open(sys.argv[1], "rb").read()
tokens = []
i = 0
while len(tokens) < 4:
    while i < len(data) and data[i] in (32, 9, 13, 10):
        i += 1
    if data[i:i+1] == b"#":
        while i < len(data) and data[i] not in (10, 13):
            i += 1
        continue
    j = i
    while i < len(data) and data[i] not in (32, 9, 13, 10):
        i += 1
    tokens.append(data[j:i])
    if len(tokens) == 4:
        i += 1
        break
w, h = int(tokens[1]), int(tokens[2])
px = data[i:i + w * h * 3]
from collections import Counter
counts = Counter()
minx, miny, maxx, maxy = w, h, -1, -1
bg = None
for y in range(h):
    row = y * w * 3
    for x in range(w):
        k = row + x * 3
        if k + 2 >= len(px):
            break
        counts[(px[k], px[k + 1], px[k + 2])] += 1
print("screenshot: %dx%d unique_colours=%d" % (w, h, len(counts)))
for col, cnt in counts.most_common(8):
    print("  colour #%02x%02x%02x pixels=%d (%.2f%%)" % (col[0], col[1], col[2], cnt, 100.0 * cnt / (w * h)))
bg = counts.most_common(1)[0][0]
for y in range(h):
    row = y * w * 3
    for x in range(w):
        k = row + x * 3
        if k + 2 >= len(px):
            break
        if (px[k], px[k + 1], px[k + 2]) != bg:
            if x < minx: minx = x
            if x > maxx: maxx = x
            if y < miny: miny = y
            if y > maxy: maxy = y
print("  non-background bbox: x=%d..%d y=%d..%d" % (minx, maxx, miny, maxy))
PYEOF
  else
    echo "screenshot: FAILED to capture"
  fi
  # Ask wgpu why the GL adapter has no surface formats: core reports
  # create_surface failures at debug, hal reports the EGL tier it settled on.
  RUN_SECONDS=10 RUST_LOG="info,wgpu_core=debug,wgpu_hal=debug" timeout 10 /opt/rustgrid/RustGrid >/tmp/app-diag.log 2>&1
  echo "diagnostic run exit: $?"
  # A crash inside Mesa or the EGL loader leaves no Rust log behind; get a backtrace.
  $APT install -y -qq --no-install-recommends gdb >/dev/null 2>&1 || true
  if command -v gdb >/dev/null; then
    RUST_LOG="info,wgpu_core=debug,wgpu_hal=debug" timeout 120 gdb -batch \
      -ex run -ex bt -ex "x/i \$pc" -ex "info sharedlibrary" -ex "thread apply all bt 8" \
      --args /opt/rustgrid/RustGrid > /tmp/app-gdb.log 2>&1 || true
    echo "gdb run done"
    grep -A40 "received signal" /tmp/app-gdb.log || true
    grep -E "libEGL|libGLES|swrast" /tmp/app-gdb.log | head -5 || true
    cp /tmp/app-gdb.log /out/app-gdb.log || true
  fi
fi

if [ "${DIAG}" != 1 ]; then
  # Text visibility pre-check: staying alive does not prove glyphs were drawn (on the
  # GLES context the window appeared but text was effectively transparent). Launch
  # briefly, screenshot the app window, and require a healthy number of dark pixels.
  cat > /tmp/analyze_ppm.py <<'"'"'PYEOF'"'"'
import sys
from collections import Counter
data = open(sys.argv[1], "rb").read()
tokens = []
i = 0
while len(tokens) < 4:
    while i < len(data) and data[i] in (32, 9, 13, 10):
        i += 1
    if data[i:i+1] == b"#":
        while i < len(data) and data[i] not in (10, 13):
            i += 1
        continue
    j = i
    while i < len(data) and data[i] not in (32, 9, 13, 10):
        i += 1
    tokens.append(data[j:i])
    if len(tokens) == 4:
        i += 1
        break
w, h = int(tokens[1]), int(tokens[2])
px = data[i:i + w * h * 3]
counts = Counter()
dark = 0
for k in range(0, len(px) - 2, 3):
    r, g, b = px[k], px[k + 1], px[k + 2]
    counts[(r, g, b)] += 1
    if 0.2126 * r + 0.7152 * g + 0.0722 * b < 100:
        dark += 1
print("SCREENSTAT unique_colours=%d dark_pixels=%d total=%d" % (len(counts), dark, w * h))
PYEOF
  RUST_LOG=info /opt/rustgrid/RustGrid >/tmp/app-pre.log 2>&1 &
  pre_pid=$!
  sleep 20
  wid=$(xdotool search --name RustGrid 2>/dev/null | head -n 1 || true)
  if [ -n "${wid:-}" ] && command -v xwd >/dev/null && command -v xwdtopnm >/dev/null; then
    xwd -silent -id "$wid" -out /tmp/screen.xwd 2>/dev/null || true
    xwdtopnm /tmp/screen.xwd > /tmp/screen.ppm 2>/dev/null || true
  fi
  kill "$pre_pid" 2>/dev/null || true
  sleep 2
  kill -9 "$pre_pid" 2>/dev/null || true
  if [ -f /tmp/screen.ppm ]; then
    python3 /tmp/analyze_ppm.py /tmp/screen.ppm | tee /out/textstats || true
    cp /tmp/screen.ppm /out/screen.ppm || true
  else
    echo "SCREENSTAT capture_failed=1" | tee /out/textstats || true
  fi
fi

timeout "$RUN_SECONDS" /opt/rustgrid/RustGrid >/tmp/app.log 2>&1
echo "$?" > /out/rc
grep -E "GPU adapter|Selected GPU|panicked|No GPU|ERROR|resolves to" /tmp/app.log || true
tail -c 4000 /tmp/app.log
cp /tmp/app.log /out/app.log
[ -f /tmp/app-diag.log ] && cp /tmp/app-diag.log /out/app-diag.log || true
[ -f /tmp/app-diag.log ] && cat /tmp/app-diag.log || true
exit 0
' || true

if [ -f "$WORK/missing-libs" ]; then
  echo '::error::RustGrid needs shared libraries this Kylin userland does not provide' >&2
  exit 1
fi
rc=$(cat "$WORK/rc" 2>/dev/null || echo 1)
echo "app exit code: $rc (124 = still running when the window closed)"
if [ "$rc" != 124 ]; then
  echo '::error::RustGrid exited on Kylin before the test window closed; see the log above' >&2
  exit 1
fi
if grep -qiE 'panicked|No GPU adapter' "$WORK/app.log"; then
  echo '::error::RustGrid did not reach a renderer on Kylin; see the log above' >&2
  exit 1
fi
if grep -q "failed to resolve font" "$WORK/app.log"; then
  echo '::error::RustGrid could not resolve a font on Kylin; text would be invisible, see the log above' >&2
  exit 1
fi
if [ -f "$WORK/textstats" ]; then
  cat "$WORK/textstats"
  uc=$(grep -oE 'unique_colours=[0-9]+' "$WORK/textstats" | head -n 1 | cut -d= -f2 || true)
  dp=$(grep -oE 'dark_pixels=[0-9]+' "$WORK/textstats" | head -n 1 | cut -d= -f2 || true)
  echo "text visibility: unique_colours=${uc:-?} dark_pixels=${dp:-?}"
  if [ -z "${uc:-}" ] || [ -z "${dp:-}" ] || [ "$uc" -lt 1000 ] || [ "$dp" -lt 800 ]; then
    echo '::error::the app window on Kylin has no readable text (too few dark pixels); see the screenshot stats above' >&2
    exit 1
  fi
fi

echo 'OK: RustGrid stayed up on Kylin desktop V10 SP1'
