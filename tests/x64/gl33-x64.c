/* Acceptance test for desktop OpenGL 3.3 in x64 programs (Mesa on D3D12,
 * x86_64-opengl, env.MADEIRA_OPENGL = mesa; EmuPC #38, #42).
 *
 * Uses what Godot 3, LOVE and Teardown-class games need and gl4es (OpenGL 2.1)
 * does not have: a 3.3 core context, GLSL 330 textureSize, a uniform block,
 * instancing, two float render targets with depth, glMapBufferRange. Each step
 * reads its result back. Then it draws a spinning triangle for 10 seconds.
 *
 * Writes gl33-result.txt next to the exe. Exit code 43 = pass, else the step.
 * Build: tests/x64/build-gl33.sh
 */
#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>
#include <windows.h>
#include <GL/gl.h>
#include <GL/glext.h>
#include <GL/wglext.h>

#define W 640
#define H 360
#define FUNCS(X) \
    X(PFNGLCREATESHADERPROC, glCreateShader) X(PFNGLSHADERSOURCEPROC, glShaderSource) \
    X(PFNGLCOMPILESHADERPROC, glCompileShader) X(PFNGLGETSHADERIVPROC, glGetShaderiv) \
    X(PFNGLGETSHADERINFOLOGPROC, glGetShaderInfoLog) X(PFNGLCREATEPROGRAMPROC, glCreateProgram) \
    X(PFNGLATTACHSHADERPROC, glAttachShader) X(PFNGLLINKPROGRAMPROC, glLinkProgram) \
    X(PFNGLGETPROGRAMIVPROC, glGetProgramiv) X(PFNGLGETPROGRAMINFOLOGPROC, glGetProgramInfoLog) \
    X(PFNGLUSEPROGRAMPROC, glUseProgram) X(PFNGLGETUNIFORMLOCATIONPROC, glGetUniformLocation) \
    X(PFNGLUNIFORM1IPROC, glUniform1i) X(PFNGLUNIFORM1FPROC, glUniform1f) \
    X(PFNGLGENVERTEXARRAYSPROC, glGenVertexArrays) X(PFNGLBINDVERTEXARRAYPROC, glBindVertexArray) \
    X(PFNGLGENBUFFERSPROC, glGenBuffers) X(PFNGLBINDBUFFERPROC, glBindBuffer) \
    X(PFNGLBUFFERDATAPROC, glBufferData) X(PFNGLMAPBUFFERRANGEPROC, glMapBufferRange) \
    X(PFNGLUNMAPBUFFERPROC, glUnmapBuffer) X(PFNGLVERTEXATTRIBPOINTERPROC, glVertexAttribPointer) \
    X(PFNGLENABLEVERTEXATTRIBARRAYPROC, glEnableVertexAttribArray) \
    X(PFNGLVERTEXATTRIBDIVISORPROC, glVertexAttribDivisor) \
    X(PFNGLDRAWARRAYSINSTANCEDPROC, glDrawArraysInstanced) \
    X(PFNGLGETUNIFORMBLOCKINDEXPROC, glGetUniformBlockIndex) \
    X(PFNGLUNIFORMBLOCKBINDINGPROC, glUniformBlockBinding) X(PFNGLBINDBUFFERBASEPROC, glBindBufferBase) \
    X(PFNGLGENFRAMEBUFFERSPROC, glGenFramebuffers) X(PFNGLBINDFRAMEBUFFERPROC, glBindFramebuffer) \
    X(PFNGLFRAMEBUFFERTEXTURE2DPROC, glFramebufferTexture2D) \
    X(PFNGLCHECKFRAMEBUFFERSTATUSPROC, glCheckFramebufferStatus) \
    X(PFNGLDRAWBUFFERSPROC, glDrawBuffers) X(PFNGLGETSTRINGIPROC, glGetStringi)
#define DECL(t, n) static t p_##n;
FUNCS(DECL)

static FILE *out;
static void say(const char *fmt, ...)
{
    char line[2600];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(line, sizeof line, fmt, ap);
    va_end(ap);
    fprintf(stderr, "MADEIRA-GL33: %s\n", line);
    fflush(stderr);
    if (out) { fprintf(out, "%s\n", line); fflush(out); }
}
static void fail(int code, const char *what)
{
    say("FAIL %d: %s (glGetError 0x%x)", code, what, glGetError());
    ExitProcess(code);
}
static LRESULT CALLBACK wnd_proc(HWND h, UINT m, WPARAM w, LPARAM l)
{
    if (m == WM_CLOSE) { PostQuitMessage(0); return 0; }
    return DefWindowProcA(h, m, w, l);
}
static GLuint program(const char *name, const char *vs, const char *fs, int code)
{
    const char *src[2] = { vs, fs };
    GLuint p = p_glCreateProgram();
    char log[2048] = "";
    GLint ok = 0;
    for (int i = 0; i < 2; i++)
    {
        GLuint s = p_glCreateShader(i ? GL_FRAGMENT_SHADER : GL_VERTEX_SHADER);
        p_glShaderSource(s, 1, &src[i], NULL);
        p_glCompileShader(s);
        p_glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
        if (!ok) { p_glGetShaderInfoLog(s, sizeof log, NULL, log); say("%s: %s", name, log); fail(code, "shader compile"); }
        p_glAttachShader(p, s);
    }
    p_glLinkProgram(p);
    p_glGetProgramiv(p, GL_LINK_STATUS, &ok);
    if (!ok) { p_glGetProgramInfoLog(p, sizeof log, NULL, log); say("%s: %s", name, log); fail(code, "program link"); }
    return p;
}
static void check(int code, const char *what, int x, int y, int r, int g, int b)
{
    unsigned char px[4] = { 0 };
    glReadPixels(x, y, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, px);
    if (abs(px[0] - r) > 8 || abs(px[1] - g) > 8 || abs(px[2] - b) > 8)
    {
        say("%s: got %d,%d,%d want %d,%d,%d", what, px[0], px[1], px[2], r, g, b);
        fail(code, what);
    }
    say("ok %s", what);
}

static const char *full_vs =
    "#version 330 core\n"
    "void main() { gl_Position = vec4(gl_VertexID == 1 ? 3.0 : -1.0, gl_VertexID == 2 ? 3.0 : -1.0, 0.5, 1.0); }\n";
static const char *size_fs =
    "#version 330 core\nuniform sampler2D tex; out vec4 color;\n"
    "void main() { ivec2 s = textureSize(tex, 0), m = textureSize(tex, 1);\n"
    "  bool ok = s == ivec2(8, 4) && m == ivec2(4, 2);\n"
    "  color = ok ? texelFetch(tex, ivec2(3, 1), 0) : vec4(1.0, 0.0, 1.0, 1.0); }\n";
static const char *mrt_fs =
    "#version 330 core\nlayout(std140) uniform Block { vec4 a; vec4 b[2]; };\n"
    "layout(location = 0) out vec4 c0; layout(location = 1) out vec4 c1;\n"
    "void main() { c0 = a * 4.0; c1 = b[1]; }\n";
static const char *copy_fs =
    "#version 330 core\nuniform sampler2D tex, tex2; out vec4 color;\n"
    "void main() { color = vec4(texture(tex, vec2(0.5)).r / 4.0, texture(tex2, vec2(0.5)).gb, 1.0); }\n";
static const char *inst_vs =
    "#version 330 core\nlayout(location = 0) in vec2 pos; layout(location = 1) in vec4 inst;\n"
    "flat out vec3 tint; void main() { tint = vec3(inst.zw, float(gl_InstanceID));\n"
    "  gl_Position = vec4(pos * 0.4 + inst.xy, 0.0, 1.0); }\n";
static const char *inst_fs =
    "#version 330 core\nflat in vec3 tint; out vec4 color; void main() { color = vec4(tint, 1.0); }\n";
static const char *spin_vs =
    "#version 330 core\nuniform float t; uniform float aspect; out vec3 c;\n"
    "void main() { float a = t + float(gl_VertexID) * 2.0943951;\n"
    "  gl_Position = vec4(cos(a) * 0.8 / aspect, sin(a) * 0.8, 0.0, 1.0);\n"
    "  c = vec3(gl_VertexID == 0, gl_VertexID == 1, gl_VertexID == 2); }\n";
static const char *spin_fs =
    "#version 330 core\nin vec3 c; out vec4 color; void main() { color = vec4(c, 1.0); }\n";

int main(void)
{
    char path[MAX_PATH], *slash;
    GetModuleFileNameA(NULL, path, sizeof path);
    if ((slash = strrchr(path, '\\'))) strcpy(slash + 1, "gl33-result.txt");
    out = fopen(path, "w");
    say("starting");

    WNDCLASSA wc = { 0 };
    wc.style = CS_OWNDC; wc.lpfnWndProc = wnd_proc; wc.hInstance = GetModuleHandleA(NULL); wc.lpszClassName = "gl33";
    RegisterClassA(&wc);
    HWND hwnd = CreateWindowA("gl33", "OpenGL 3.3 test", WS_POPUP | WS_VISIBLE, 0, 0, W, H, NULL, NULL, wc.hInstance, NULL);
    HDC dc = GetDC(hwnd);
    PIXELFORMATDESCRIPTOR pfd = { sizeof pfd, 1, PFD_DRAW_TO_WINDOW | PFD_SUPPORT_OPENGL | PFD_DOUBLEBUFFER, PFD_TYPE_RGBA, 32 };
    pfd.cDepthBits = 24; pfd.cStencilBits = 8;
    int format = ChoosePixelFormat(dc, &pfd);
    if (!format || !SetPixelFormat(dc, format, &pfd)) { say("GetLastError %lu", GetLastError()); fail(1, "pixel format"); }
    HGLRC first = wglCreateContext(dc);
    if (!first || !wglMakeCurrent(dc, first)) { say("GetLastError %lu", GetLastError()); fail(2, "first context"); }
    say("legacy context: %s | %s | %s", glGetString(GL_VERSION), glGetString(GL_RENDERER), glGetString(GL_VENDOR));
    PFNWGLCREATECONTEXTATTRIBSARBPROC create = (void *)wglGetProcAddress("wglCreateContextAttribsARB");
    if (!create) fail(3, "no wglCreateContextAttribsARB");
    const int attribs[] = { WGL_CONTEXT_MAJOR_VERSION_ARB, 3, WGL_CONTEXT_MINOR_VERSION_ARB, 3,
                            WGL_CONTEXT_PROFILE_MASK_ARB, WGL_CONTEXT_CORE_PROFILE_BIT_ARB, 0 };
    HGLRC rc = create(dc, NULL, attribs);
    if (!rc) { say("GetLastError 0x%lx", GetLastError()); fail(4, "no OpenGL 3.3 core context"); }
    wglMakeCurrent(dc, rc);
    wglDeleteContext(first);
    say("core context: %s | GLSL %s", glGetString(GL_VERSION), glGetString(GL_SHADING_LANGUAGE_VERSION));
#define LOAD(t, n) if (!(p_##n = (t)(void *)wglGetProcAddress(#n))) fail(5, "missing " #n);
    FUNCS(LOAD)

    GLuint vao, tex[4], buf[4], fbo;
    p_glGenVertexArrays(1, &vao);
    p_glBindVertexArray(vao);
    glViewport(0, 0, W, H);
    glClearColor(1, 0, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    check(10, "clear", W / 2, H / 2, 255, 0, 0);

    /* textureSize and texelFetch on a mipmapped texture */
    unsigned char texels[8 * 4 * 4];
    for (int i = 0; i < 32; i++) { texels[i * 4] = i == 11 ? 0 : 255; texels[i * 4 + 1] = i == 11 ? 200 : 0; texels[i * 4 + 2] = 0; texels[i * 4 + 3] = 255; }
    glGenTextures(4, tex);
    glBindTexture(GL_TEXTURE_2D, tex[0]);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, 8, 4, 0, GL_RGBA, GL_UNSIGNED_BYTE, texels);
    glTexImage2D(GL_TEXTURE_2D, 1, GL_RGBA8, 4, 2, 0, GL_RGBA, GL_UNSIGNED_BYTE, texels);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAX_LEVEL, 1);
    GLuint size_prog = program("textureSize", full_vs, size_fs, 11);
    p_glUseProgram(size_prog);
    p_glUniform1i(p_glGetUniformLocation(size_prog, "tex"), 0);
    glDrawArrays(GL_TRIANGLES, 0, 3);
    check(12, "textureSize + texelFetch", W / 2, H / 2, 0, 200, 0);

    /* uniform block into two render targets (one float) with a depth buffer */
    glBindTexture(GL_TEXTURE_2D, tex[1]);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA16F, 64, 64, 0, GL_RGBA, GL_FLOAT, NULL);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glBindTexture(GL_TEXTURE_2D, tex[2]);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, 64, 64, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glBindTexture(GL_TEXTURE_2D, tex[3]);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_DEPTH24_STENCIL8, 64, 64, 0, GL_DEPTH_STENCIL, GL_UNSIGNED_INT_24_8, NULL);
    p_glGenFramebuffers(1, &fbo);
    p_glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    p_glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, tex[1], 0);
    p_glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT1, GL_TEXTURE_2D, tex[2], 0);
    p_glFramebufferTexture2D(GL_FRAMEBUFFER, GL_DEPTH_STENCIL_ATTACHMENT, GL_TEXTURE_2D, tex[3], 0);
    const GLenum targets[2] = { GL_COLOR_ATTACHMENT0, GL_COLOR_ATTACHMENT1 };
    p_glDrawBuffers(2, targets);
    if (p_glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) fail(20, "framebuffer incomplete");
    const float block[12] = { 0.5f, 0, 0, 1,  1, 1, 1, 1,  0, 0.25f, 0.75f, 1 };
    p_glGenBuffers(4, buf);
    p_glBindBuffer(GL_UNIFORM_BUFFER, buf[0]);
    p_glBufferData(GL_UNIFORM_BUFFER, sizeof block, block, GL_STATIC_DRAW);
    p_glBindBufferBase(GL_UNIFORM_BUFFER, 2, buf[0]);
    GLuint mrt = program("uniform block", full_vs, mrt_fs, 21);
    p_glUniformBlockBinding(mrt, p_glGetUniformBlockIndex(mrt, "Block"), 2);
    p_glUseProgram(mrt);
    glViewport(0, 0, 64, 64);
    glEnable(GL_DEPTH_TEST);
    glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT);
    glDrawArrays(GL_TRIANGLES, 0, 3);
    glDisable(GL_DEPTH_TEST);
    p_glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glViewport(0, 0, W, H);
    GLuint copy = program("sample targets", full_vs, copy_fs, 22);
    p_glUseProgram(copy);
    PFNGLACTIVETEXTUREPROC active = (void *)wglGetProcAddress("glActiveTexture");
    active(GL_TEXTURE1); glBindTexture(GL_TEXTURE_2D, tex[2]);
    active(GL_TEXTURE0); glBindTexture(GL_TEXTURE_2D, tex[1]);
    p_glUniform1i(p_glGetUniformLocation(copy, "tex"), 0);
    p_glUniform1i(p_glGetUniformLocation(copy, "tex2"), 1);
    glDrawArrays(GL_TRIANGLES, 0, 3);
    check(23, "uniform block, float target, two targets", W / 2, H / 2, 128, 64, 191);

    /* instancing, with the instance data written through glMapBufferRange */
    static const float quad[12] = { -1, -1, 1, -1, 1, 1, -1, -1, 1, 1, -1, 1 };
    static const float inst[8] = { -0.5f, 0, 0, 1,  0.5f, 0, 1, 0 };
    p_glBindBuffer(GL_ARRAY_BUFFER, buf[1]);
    p_glBufferData(GL_ARRAY_BUFFER, sizeof quad, quad, GL_STATIC_DRAW);
    p_glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, NULL);
    p_glEnableVertexAttribArray(0);
    p_glBindBuffer(GL_ARRAY_BUFFER, buf[2]);
    p_glBufferData(GL_ARRAY_BUFFER, sizeof inst, NULL, GL_DYNAMIC_DRAW);
    void *map = p_glMapBufferRange(GL_ARRAY_BUFFER, 0, sizeof inst, GL_MAP_WRITE_BIT | GL_MAP_INVALIDATE_BUFFER_BIT);
    if (!map) fail(30, "glMapBufferRange");
    memcpy(map, inst, sizeof inst);
    p_glUnmapBuffer(GL_ARRAY_BUFFER);
    p_glVertexAttribPointer(1, 4, GL_FLOAT, GL_FALSE, 0, NULL);
    p_glEnableVertexAttribArray(1);
    p_glVertexAttribDivisor(1, 1);
    p_glUseProgram(program("instancing", inst_vs, inst_fs, 31));
    glClearColor(0, 0, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    p_glDrawArraysInstanced(GL_TRIANGLES, 0, 6, 2);
    check(32, "first instance", W / 4, H / 2, 0, 255, 0);
    check(33, "second instance", W * 3 / 4, H / 2, 255, 0, 255);
    if (glGetError()) fail(34, "GL error after the checks");

    /* on screen */
    GLuint spin = program("spin", spin_vs, spin_fs, 40);
    p_glUseProgram(spin);
    p_glUniform1f(p_glGetUniformLocation(spin, "aspect"), (float)W / H);
    GLint t = p_glGetUniformLocation(spin, "t");
    glClearColor(0.05f, 0.08f, 0.2f, 1);
    DWORD start = GetTickCount(), now;
    unsigned frames = 0;
    MSG msg;
    while ((now = GetTickCount() - start) < 10000)
    {
        while (PeekMessageA(&msg, NULL, 0, 0, PM_REMOVE)) { TranslateMessage(&msg); DispatchMessageA(&msg); }
        glClear(GL_COLOR_BUFFER_BIT);
        p_glUniform1f(t, now / 1000.0f);
        glDrawArrays(GL_TRIANGLES, 0, 3);
        if (!SwapBuffers(dc)) fail(41, "SwapBuffers");
        frames++;
    }
    say("PASS: %u frames in %lu ms", frames, now);
    ExitProcess(43);
}
