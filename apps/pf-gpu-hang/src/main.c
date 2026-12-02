/*
 * pf-gpu-hang — device-side probe for the pf-test gpu-hang-recovery collector.
 *
 * The contract is the "Device binary contract" section of
 * tests/pf-test/gpu-hang-recovery/README.md in pocketforge-automation
 * (bead tsp-mc9m.41.924.24.41.16.5.3):
 *
 *   - no arguments, no stdin;
 *   - one JSON object on stdout, free-form logs on stderr;
 *   - exit 0 when the hang + follow-up sequence ran, 1 on setup failure
 *     (a JSON report is still emitted when possible);
 *   - a surfaceless EGL OpenGL ES 3.1 context through the image's Mesa;
 *   - a never-terminating compute spin on a coherent SSBO that only a GPU
 *     reset can end, measured from dispatch to the bounded wait returning;
 *   - a trivial verified compute dispatch in a fresh context afterwards.
 *
 * The binary links only libc/libm/libdl. libEGL.so.1 and libGLESv2.so.2 are
 * dlopen'd and every entry point is resolved at run time, so the cross build
 * needs no Mesa sysroot. The EGL/GLES headers are vendored public Khronos
 * headers (see include/VENDORED).
 *
 * The GBM fallback for EGL setup is deliberately skipped: the sealed image's
 * Mesa exposes EGL_MESA_platform_surfaceless, and opening /dev/dri/renderD128
 * through libgbm would add a second runtime path without changing what the
 * collector measures. Surfaceless is the contract's primary path.
 */
#define _POSIX_C_SOURCE 200809L

#include <dlfcn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl31.h>
#include <GLES2/gl2ext.h>

#include "orchestrate.h"
#include "report.h"

#define HANG_WAIT_SLICE_NS 1000000000ULL
#define HANG_WAIT_CAP_S 110
#define FOLLOWUP_WAIT_SLICE_NS 1000000000ULL
#define FOLLOWUP_WAIT_CAP_S 10
/* Hang wait cap plus setup/teardown slack for the forked child. */
#define HANG_CHILD_TIMEOUT_S (HANG_WAIT_CAP_S + 40)

struct egl_api {
    PFNEGLGETPROCADDRESSPROC GetProcAddress;
    PFNEGLGETERRORPROC GetError;
    PFNEGLINITIALIZEPROC Initialize;
    PFNEGLTERMINATEPROC Terminate;
    PFNEGLQUERYSTRINGPROC QueryString;
    PFNEGLBINDAPIPROC BindAPI;
    PFNEGLCHOOSECONFIGPROC ChooseConfig;
    PFNEGLCREATECONTEXTPROC CreateContext;
    PFNEGLDESTROYCONTEXTPROC DestroyContext;
    PFNEGLMAKECURRENTPROC MakeCurrent;
    PFNEGLGETPLATFORMDISPLAYEXTPROC GetPlatformDisplay;
};

struct gl_api {
    PFNGLGETERRORPROC GetError;
    PFNGLGETSTRINGPROC GetString;
    PFNGLGETGRAPHICSRESETSTATUSKHRPROC GetGraphicsResetStatus;
    PFNGLCREATESHADERPROC CreateShader;
    PFNGLSHADERSOURCEPROC ShaderSource;
    PFNGLCOMPILESHADERPROC CompileShader;
    PFNGLGETSHADERIVPROC GetShaderiv;
    PFNGLGETSHADERINFOLOGPROC GetShaderInfoLog;
    PFNGLDELETESHADERPROC DeleteShader;
    PFNGLCREATEPROGRAMPROC CreateProgram;
    PFNGLATTACHSHADERPROC AttachShader;
    PFNGLLINKPROGRAMPROC LinkProgram;
    PFNGLGETPROGRAMIVPROC GetProgramiv;
    PFNGLGETPROGRAMINFOLOGPROC GetProgramInfoLog;
    PFNGLDELETEPROGRAMPROC DeleteProgram;
    PFNGLUSEPROGRAMPROC UseProgram;
    PFNGLGENBUFFERSPROC GenBuffers;
    PFNGLBINDBUFFERPROC BindBuffer;
    PFNGLBUFFERDATAPROC BufferData;
    PFNGLBINDBUFFERBASEPROC BindBufferBase;
    PFNGLDELETEBUFFERSPROC DeleteBuffers;
    PFNGLMAPBUFFERRANGEPROC MapBufferRange;
    PFNGLUNMAPBUFFERPROC UnmapBuffer;
    PFNGLDISPATCHCOMPUTEPROC DispatchCompute;
    PFNGLMEMORYBARRIERPROC MemoryBarrier;
    PFNGLFENCESYNCPROC FenceSync;
    PFNGLCLIENTWAITSYNCPROC ClientWaitSync;
    PFNGLDELETESYNCPROC DeleteSync;
    PFNGLFLUSHPROC Flush;
};

static struct egl_api egl;
static struct gl_api gl;
static void *egl_library;
static void *gles_library;

static const char HANG_SHADER[] =
    "#version 310 es\n"
    "layout(local_size_x = 1) in;\n"
    "layout(std430, binding = 0) coherent buffer Ctl { uint stop; uint acc; } ctl;\n"
    "void main() {\n"
    "    while (atomicAdd(ctl.stop, 0u) == 0u) { ctl.acc += 1u; }\n"
    "}\n";

static const char FOLLOWUP_SHADER[] =
    "#version 310 es\n"
    "layout(local_size_x = 4) in;\n"
    "layout(std430, binding = 0) buffer Result { uint result[4]; };\n"
    "void main() {\n"
    "    result[gl_GlobalInvocationID.x] = gl_GlobalInvocationID.x + 1u;\n"
    "}\n";

static double monotonic_seconds(void)
{
    struct timespec now;

    if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) {
        return -1.0;
    }
    return (double)now.tv_sec + (double)now.tv_nsec / 1000000000.0;
}

static bool has_extension(const char *list, const char *name)
{
    size_t name_length = strlen(name);
    const char *cursor = list;

    if (list == NULL) {
        return false;
    }
    while (*cursor != '\0') {
        const char *end;
        size_t length;

        while (*cursor == ' ') {
            cursor++;
        }
        end = strchr(cursor, ' ');
        length = (end != NULL) ? (size_t)(end - cursor) : strlen(cursor);
        if (length == name_length && strncmp(cursor, name, length) == 0) {
            return true;
        }
        if (end == NULL) {
            break;
        }
        cursor = end + 1;
    }
    return false;
}

static bool load_libraries(void)
{
    egl_library = dlopen("libEGL.so.1", RTLD_NOW | RTLD_LOCAL);
    if (egl_library == NULL) {
        fprintf(stderr, "pf-gpu-hang: dlopen libEGL.so.1 failed: %s\n", dlerror());
        return false;
    }
    gles_library = dlopen("libGLESv2.so.2", RTLD_NOW | RTLD_LOCAL);
    if (gles_library == NULL) {
        fprintf(stderr, "pf-gpu-hang: dlopen libGLESv2.so.2 failed: %s\n", dlerror());
        return false;
    }

#define LOAD_EGL(entry, type, symbol)                                              \
    do {                                                                           \
        egl.entry = (type)dlsym(egl_library, symbol);                              \
        if (egl.entry == NULL) {                                                   \
            fprintf(stderr, "pf-gpu-hang: libEGL.so.1 lacks %s\n", symbol);        \
            return false;                                                          \
        }                                                                          \
    } while (0)

    LOAD_EGL(GetProcAddress, PFNEGLGETPROCADDRESSPROC, "eglGetProcAddress");
    LOAD_EGL(GetError, PFNEGLGETERRORPROC, "eglGetError");
    LOAD_EGL(Initialize, PFNEGLINITIALIZEPROC, "eglInitialize");
    LOAD_EGL(Terminate, PFNEGLTERMINATEPROC, "eglTerminate");
    LOAD_EGL(QueryString, PFNEGLQUERYSTRINGPROC, "eglQueryString");
    LOAD_EGL(BindAPI, PFNEGLBINDAPIPROC, "eglBindAPI");
    LOAD_EGL(ChooseConfig, PFNEGLCHOOSECONFIGPROC, "eglChooseConfig");
    LOAD_EGL(CreateContext, PFNEGLCREATECONTEXTPROC, "eglCreateContext");
    LOAD_EGL(DestroyContext, PFNEGLDESTROYCONTEXTPROC, "eglDestroyContext");
    LOAD_EGL(MakeCurrent, PFNEGLMAKECURRENTPROC, "eglMakeCurrent");

#undef LOAD_EGL

    /*
     * eglGetPlatformDisplayEXT is an EGL_EXT_platform_base entry point, not a
     * core export: neither the GLVND dispatcher's libEGL.so.1 nor Mesa's
     * libEGL_mesa.so.0 puts extension entry points in its dynamic symbol
     * table. Resolve it through eglGetProcAddress, like every other EGL
     * extension function.
     */
    egl.GetPlatformDisplay = (PFNEGLGETPLATFORMDISPLAYEXTPROC)
        egl.GetProcAddress("eglGetPlatformDisplayEXT");
    if (egl.GetPlatformDisplay == NULL) {
        fprintf(stderr,
                "pf-gpu-hang: eglGetProcAddress returned no eglGetPlatformDisplayEXT\n");
        return false;
    }

    return true;
}

static void *gl_symbol(const char *name)
{
    void *symbol = NULL;

    if (egl.GetProcAddress != NULL) {
        symbol = (void *)egl.GetProcAddress(name);
    }
    if (symbol == NULL) {
        symbol = dlsym(gles_library, name);
    }
    return symbol;
}

static bool load_gl_entry_points(bool robust)
{
#define LOAD_GL(entry, type, symbol)                                               \
    do {                                                                           \
        gl.entry = (type)gl_symbol(symbol);                                        \
        if (gl.entry == NULL) {                                                    \
            fprintf(stderr, "pf-gpu-hang: libGLESv2.so.2 lacks %s\n", symbol);     \
            return false;                                                          \
        }                                                                          \
    } while (0)

    LOAD_GL(GetError, PFNGLGETERRORPROC, "glGetError");
    LOAD_GL(GetString, PFNGLGETSTRINGPROC, "glGetString");
    LOAD_GL(CreateShader, PFNGLCREATESHADERPROC, "glCreateShader");
    LOAD_GL(ShaderSource, PFNGLSHADERSOURCEPROC, "glShaderSource");
    LOAD_GL(CompileShader, PFNGLCOMPILESHADERPROC, "glCompileShader");
    LOAD_GL(GetShaderiv, PFNGLGETSHADERIVPROC, "glGetShaderiv");
    LOAD_GL(GetShaderInfoLog, PFNGLGETSHADERINFOLOGPROC, "glGetShaderInfoLog");
    LOAD_GL(DeleteShader, PFNGLDELETESHADERPROC, "glDeleteShader");
    LOAD_GL(CreateProgram, PFNGLCREATEPROGRAMPROC, "glCreateProgram");
    LOAD_GL(AttachShader, PFNGLATTACHSHADERPROC, "glAttachShader");
    LOAD_GL(LinkProgram, PFNGLLINKPROGRAMPROC, "glLinkProgram");
    LOAD_GL(GetProgramiv, PFNGLGETPROGRAMIVPROC, "glGetProgramiv");
    LOAD_GL(GetProgramInfoLog, PFNGLGETPROGRAMINFOLOGPROC, "glGetProgramInfoLog");
    LOAD_GL(DeleteProgram, PFNGLDELETEPROGRAMPROC, "glDeleteProgram");
    LOAD_GL(UseProgram, PFNGLUSEPROGRAMPROC, "glUseProgram");
    LOAD_GL(GenBuffers, PFNGLGENBUFFERSPROC, "glGenBuffers");
    LOAD_GL(BindBuffer, PFNGLBINDBUFFERPROC, "glBindBuffer");
    LOAD_GL(BufferData, PFNGLBUFFERDATAPROC, "glBufferData");
    LOAD_GL(BindBufferBase, PFNGLBINDBUFFERBASEPROC, "glBindBufferBase");
    LOAD_GL(DeleteBuffers, PFNGLDELETEBUFFERSPROC, "glDeleteBuffers");
    LOAD_GL(MapBufferRange, PFNGLMAPBUFFERRANGEPROC, "glMapBufferRange");
    LOAD_GL(UnmapBuffer, PFNGLUNMAPBUFFERPROC, "glUnmapBuffer");
    LOAD_GL(DispatchCompute, PFNGLDISPATCHCOMPUTEPROC, "glDispatchCompute");
    LOAD_GL(MemoryBarrier, PFNGLMEMORYBARRIERPROC, "glMemoryBarrier");
    LOAD_GL(FenceSync, PFNGLFENCESYNCPROC, "glFenceSync");
    LOAD_GL(ClientWaitSync, PFNGLCLIENTWAITSYNCPROC, "glClientWaitSync");
    LOAD_GL(DeleteSync, PFNGLDELETESYNCPROC, "glDeleteSync");
    LOAD_GL(Flush, PFNGLFLUSHPROC, "glFlush");

#undef LOAD_GL

    gl.GetGraphicsResetStatus = NULL;
    if (robust) {
        void *reset_status = gl_symbol("glGetGraphicsResetStatusKHR");

        if (reset_status == NULL) {
            reset_status = gl_symbol("glGetGraphicsResetStatusEXT");
        }
        gl.GetGraphicsResetStatus = (PFNGLGETGRAPHICSRESETSTATUSKHRPROC)reset_status;
    }
    return true;
}

static void drain_gl_errors(const char *where)
{
    GLenum error;

    while ((error = gl.GetError()) != GL_NO_ERROR) {
        fprintf(stderr, "pf-gpu-hang: %s: drained GL error 0x%04x\n", where, error);
    }
    while (egl.GetError() != EGL_SUCCESS) {
        /* Drain stale EGL errors so the wait loop only sees new ones. */
    }
}

static EGLConfig pick_config(EGLDisplay display)
{
    const EGLint attributes[] = {
        EGL_SURFACE_TYPE, EGL_PBUFFER_BIT,
        EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT,
        EGL_NONE
    };
    EGLConfig config = EGL_NO_CONFIG_KHR;
    EGLint count = 0;

    if (egl.ChooseConfig(display, attributes, &config, 1, &count) == EGL_TRUE &&
        count > 0) {
        return config;
    }
    fprintf(stderr, "pf-gpu-hang: eglChooseConfig found no config, using EGL_NO_CONFIG_KHR\n");
    return EGL_NO_CONFIG_KHR;
}

static EGLContext create_es31_context(EGLDisplay display, EGLConfig config, bool robust)
{
    EGLint attributes[8];
    int index = 0;

    attributes[index++] = EGL_CONTEXT_MAJOR_VERSION;
    attributes[index++] = 3;
    attributes[index++] = EGL_CONTEXT_MINOR_VERSION;
    attributes[index++] = 1;
    if (robust) {
        attributes[index++] = EGL_CONTEXT_OPENGL_RESET_NOTIFICATION_STRATEGY_EXT;
        attributes[index++] = EGL_LOSE_CONTEXT_ON_RESET_EXT;
    }
    attributes[index++] = EGL_NONE;

    return egl.CreateContext(display, config, EGL_NO_CONTEXT, attributes);
}

static GLuint build_program(const char *source, const char *label)
{
    GLuint shader = gl.CreateShader(GL_COMPUTE_SHADER);
    GLuint program;
    GLint status = GL_FALSE;

    if (shader == 0) {
        fprintf(stderr, "pf-gpu-hang: %s: glCreateShader failed\n", label);
        return 0;
    }
    gl.ShaderSource(shader, 1, &source, NULL);
    gl.CompileShader(shader);
    gl.GetShaderiv(shader, GL_COMPILE_STATUS, &status);
    if (status != GL_TRUE) {
        char info[1024];
        GLsizei length = 0;

        info[0] = '\0';
        gl.GetShaderInfoLog(shader, (GLsizei)sizeof info, &length, info);
        if (length < 0 || (size_t)length >= sizeof info) {
            length = (GLsizei)strlen(info);
        }
        fprintf(stderr, "pf-gpu-hang: %s shader compile failed: %.*s\n",
                label, (int)length, info);
        gl.DeleteShader(shader);
        return 0;
    }

    program = gl.CreateProgram();
    if (program == 0) {
        fprintf(stderr, "pf-gpu-hang: %s: glCreateProgram failed\n", label);
        gl.DeleteShader(shader);
        return 0;
    }
    gl.AttachShader(program, shader);
    gl.LinkProgram(program);
    gl.GetProgramiv(program, GL_LINK_STATUS, &status);
    gl.DeleteShader(shader);
    if (status != GL_TRUE) {
        char info[1024];
        GLsizei length = 0;

        info[0] = '\0';
        gl.GetProgramInfoLog(program, (GLsizei)sizeof info, &length, info);
        if (length < 0 || (size_t)length >= sizeof info) {
            length = (GLsizei)strlen(info);
        }
        fprintf(stderr, "pf-gpu-hang: %s program link failed: %.*s\n",
                label, (int)length, info);
        gl.DeleteProgram(program);
        return 0;
    }
    return program;
}

static GLenum query_reset_status(bool robust)
{
    if (!robust || gl.GetGraphicsResetStatus == NULL) {
        return GL_NO_ERROR;
    }
    return gl.GetGraphicsResetStatus();
}

/*
 * Runs the never-terminating compute job and maps the wait outcome to the
 * contract's hang.status. Returns false only when the sequence could not be
 * submitted (setup failure); a reset is a successful run (exit 0).
 */
static bool run_hang(struct pf_hang_report *report, bool robust)
{
    const uint32_t initial[2] = {0u, 0u};
    GLuint buffer = 0;
    GLuint program;
    GLsync fence;
    GLenum wait_status = 0;
    bool wait_done = false;
    GLenum reset = GL_NO_ERROR;
    GLenum gl_error = GL_NO_ERROR;
    EGLint egl_error = EGL_SUCCESS;
    bool reset_seen = false;
    bool gl_error_seen = false;
    bool egl_error_seen = false;
    double start;
    double deadline;
    double elapsed;

    program = build_program(HANG_SHADER, "hang");
    if (program == 0) {
        return false;
    }

    gl.GenBuffers(1, &buffer);
    gl.BindBuffer(GL_SHADER_STORAGE_BUFFER, buffer);
    gl.BufferData(GL_SHADER_STORAGE_BUFFER, (GLsizeiptr)sizeof initial, initial,
                  GL_DYNAMIC_COPY);
    gl.BindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, buffer);
    gl.UseProgram(program);
    drain_gl_errors("hang setup");

    start = monotonic_seconds();
    gl.DispatchCompute(1, 1, 1);
    gl.MemoryBarrier(GL_SHADER_STORAGE_BARRIER_BIT);
    fence = gl.FenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
    gl.Flush();
    if (fence == NULL) {
        fprintf(stderr, "pf-gpu-hang: glFenceSync failed\n");
        report->status = PF_HANG_STATUS_ERROR;
        report->hang_returned = false;
        report->submit_to_return_s = 0.0;
        return false;
    }

    deadline = start + (double)HANG_WAIT_CAP_S;
    for (;;) {
        wait_status = gl.ClientWaitSync(fence, GL_SYNC_FLUSH_COMMANDS_BIT,
                                        HANG_WAIT_SLICE_NS);
        if (wait_status == GL_ALREADY_SIGNALED ||
            wait_status == GL_CONDITION_SATISFIED ||
            wait_status == GL_WAIT_FAILED) {
            wait_done = true;
            break;
        }
        /* GL_TIMEOUT_EXPIRED: a reset usually shows up here before the fence
         * ever signals, so inspect both the reset status and GL/EGL errors.
         * Keep the first non-clean value of each channel: glGetError clears
         * the flag it returns, and a reset status is reported only once. */
        {
            GLenum observed_reset = query_reset_status(robust);
            GLenum observed_gl = gl.GetError();
            EGLint observed_egl = egl.GetError();

            if (!reset_seen && observed_reset != GL_NO_ERROR) {
                reset = observed_reset;
                reset_seen = true;
            }
            if (!gl_error_seen && observed_gl != GL_NO_ERROR) {
                gl_error = observed_gl;
                gl_error_seen = true;
            }
            if (!egl_error_seen && observed_egl != EGL_SUCCESS) {
                egl_error = observed_egl;
                egl_error_seen = true;
            }
            if (reset_seen || gl_error_seen || egl_error_seen) {
                wait_done = true;
                break;
            }
        }
        if (monotonic_seconds() >= deadline) {
            break;
        }
    }

    /* Top up channels not yet observed, exactly once. A reset that has
     * completed may already read NO_ERROR, and glGetError clears its flag,
     * so a value captured in the loop is never re-read or overwritten. */
    if (!reset_seen) {
        reset = query_reset_status(robust);
    }
    if (!gl_error_seen) {
        gl_error = gl.GetError();
    }
    if (!egl_error_seen) {
        egl_error = egl.GetError();
    }

    elapsed = monotonic_seconds() - start;
    if (elapsed <= 0.0) {
        elapsed = 0.000001;
    }
    report->submit_to_return_s = elapsed;

    {
        bool returned = false;

        report->status = pf_hang_classify(wait_status, wait_done, reset,
                                          gl_error, egl_error, &returned);
        report->hang_returned = returned;
    }

    gl.DeleteSync(fence);
    gl.DeleteBuffers(1, &buffer);
    gl.DeleteProgram(program);
    return true;
}

/*
 * Trivial verified compute in the fresh context:
 * result[i] = i + 1 over four uints. Returns false when the dispatch could
 * not be read back (the report still carries followup.dispatched).
 */
static bool run_followup(struct pf_hang_report *report)
{
    const uint32_t zeros[PF_GPU_HANG_FOLLOWUP_VALUES] = {0u, 0u, 0u, 0u};
    GLuint buffer = 0;
    GLuint program;
    GLsync fence;
    void *mapped;
    bool fence_ok = false;
    double deadline;

    program = build_program(FOLLOWUP_SHADER, "follow-up");
    if (program == 0) {
        return false;
    }

    gl.GenBuffers(1, &buffer);
    gl.BindBuffer(GL_SHADER_STORAGE_BUFFER, buffer);
    gl.BufferData(GL_SHADER_STORAGE_BUFFER, (GLsizeiptr)sizeof zeros, zeros,
                  GL_DYNAMIC_COPY);
    gl.BindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, buffer);
    gl.UseProgram(program);
    drain_gl_errors("follow-up setup");

    gl.DispatchCompute(1, 1, 1);
    report->followup_dispatched = true;
    gl.MemoryBarrier(GL_SHADER_STORAGE_BARRIER_BIT | GL_BUFFER_UPDATE_BARRIER_BIT);

    fence = gl.FenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
    if (fence == NULL) {
        fprintf(stderr, "pf-gpu-hang: follow-up glFenceSync failed\n");
        gl.DeleteBuffers(1, &buffer);
        gl.DeleteProgram(program);
        return false;
    }
    deadline = monotonic_seconds() + (double)FOLLOWUP_WAIT_CAP_S;
    for (;;) {
        GLenum status = gl.ClientWaitSync(fence, GL_SYNC_FLUSH_COMMANDS_BIT,
                                          FOLLOWUP_WAIT_SLICE_NS);

        if (status == GL_ALREADY_SIGNALED || status == GL_CONDITION_SATISFIED) {
            fence_ok = true;
            break;
        }
        if (status != GL_TIMEOUT_EXPIRED || monotonic_seconds() >= deadline) {
            break;
        }
    }
    gl.DeleteSync(fence);
    if (!fence_ok) {
        fprintf(stderr, "pf-gpu-hang: follow-up dispatch did not complete\n");
        gl.DeleteBuffers(1, &buffer);
        gl.DeleteProgram(program);
        return false;
    }

    mapped = gl.MapBufferRange(GL_SHADER_STORAGE_BUFFER, 0,
                               (GLsizeiptr)sizeof report->actual, GL_MAP_READ_BIT);
    if (mapped == NULL) {
        fprintf(stderr, "pf-gpu-hang: follow-up readback map failed\n");
        gl.DeleteBuffers(1, &buffer);
        gl.DeleteProgram(program);
        return false;
    }
    memcpy(report->actual, mapped, sizeof report->actual);
    gl.UnmapBuffer(GL_SHADER_STORAGE_BUFFER);

    report->followup_verified =
        memcmp(report->expected, report->actual, sizeof report->actual) == 0;
    fprintf(stderr, "pf-gpu-hang: follow-up expected [%u,%u,%u,%u] actual [%u,%u,%u,%u]\n",
            (unsigned)report->expected[0], (unsigned)report->expected[1],
            (unsigned)report->expected[2], (unsigned)report->expected[3],
            (unsigned)report->actual[0], (unsigned)report->actual[1],
            (unsigned)report->actual[2], (unsigned)report->actual[3]);

    gl.DeleteBuffers(1, &buffer);
    gl.DeleteProgram(program);
    return true;
}

static void emit_report(const struct pf_hang_report *report)
{
    char buffer[512];
    int needed = pf_hang_report_format(report, buffer, sizeof buffer);

    if (needed < 0 || (size_t)needed >= sizeof buffer) {
        fprintf(stderr, "pf-gpu-hang: report formatting failed\n");
        return;
    }
    fwrite(buffer, 1, (size_t)needed, stdout);
    fflush(stdout);
}

/* One EGL display + ES 3.1 context. Opened fresh in each process/phase. */
struct session {
    EGLDisplay display;
    EGLContext context;
    bool display_initialized;
    bool context_current;
    bool robust;
};

static void session_close(struct session *session)
{
    if (session->context_current) {
        egl.MakeCurrent(session->display, EGL_NO_SURFACE, EGL_NO_SURFACE,
                        EGL_NO_CONTEXT);
        session->context_current = false;
    }
    if (session->context != EGL_NO_CONTEXT) {
        egl.DestroyContext(session->display, session->context);
        session->context = EGL_NO_CONTEXT;
    }
    if (session->display_initialized) {
        egl.Terminate(session->display);
        session->display_initialized = false;
    }
    if (gles_library != NULL) {
        dlclose(gles_library);
        gles_library = NULL;
    }
    if (egl_library != NULL) {
        dlclose(egl_library);
        egl_library = NULL;
    }
}

/* Loads the libraries and brings up a current context; false on any failure
 * (the caller must still session_close). */
static bool session_open(struct session *session, const char *phase)
{
    EGLConfig config;

    memset(session, 0, sizeof *session);
    session->display = EGL_NO_DISPLAY;
    session->context = EGL_NO_CONTEXT;
    fprintf(stderr, "pf-gpu-hang: %s: opening a fresh EGL session (pid %ld)\n",
            phase, (long)getpid());

    if (!load_libraries()) {
        return false;
    }

    /*
     * eglGetPlatformDisplayEXT exists only when the client extension string
     * advertises EGL_EXT_platform_base, and the surfaceless platform also
     * needs EGL_MESA_platform_surfaceless. Query EGL_NO_DISPLAY before the
     * call so a missing extension is a typed setup failure rather than a
     * silent EGL_NO_DISPLAY.
     */
    {
        const char *client_extensions =
            egl.QueryString(EGL_NO_DISPLAY, EGL_EXTENSIONS);
        bool client_ok = true;

        if (!has_extension(client_extensions, "EGL_EXT_platform_base")) {
            fprintf(stderr,
                    "pf-gpu-hang: missing client EGL extension EGL_EXT_platform_base\n");
            client_ok = false;
        }
        if (!has_extension(client_extensions,
                           "EGL_MESA_platform_surfaceless")) {
            fprintf(stderr,
                    "pf-gpu-hang: missing client EGL extension EGL_MESA_platform_surfaceless\n");
            client_ok = false;
        }
        if (!client_ok) {
            return false;
        }
    }

    session->display = egl.GetPlatformDisplay(EGL_PLATFORM_SURFACELESS_MESA,
                                              EGL_DEFAULT_DISPLAY, NULL);
    if (session->display == EGL_NO_DISPLAY) {
        fprintf(stderr, "pf-gpu-hang: eglGetPlatformDisplayEXT(surfaceless) failed\n");
        return false;
    }
    {
        EGLint major = 0;
        EGLint minor = 0;

        if (egl.Initialize(session->display, &major, &minor) != EGL_TRUE) {
            fprintf(stderr, "pf-gpu-hang: eglInitialize failed: 0x%04x\n", egl.GetError());
            return false;
        }
        session->display_initialized = true;
        fprintf(stderr, "pf-gpu-hang: EGL %d.%d\n", (int)major, (int)minor);
    }

    session->robust = has_extension(egl.QueryString(session->display, EGL_EXTENSIONS),
                                    "EGL_EXT_create_context_robustness");
    fprintf(stderr, "pf-gpu-hang: EGL_EXT_create_context_robustness=%s\n",
            session->robust ? "yes" : "no");
    config = pick_config(session->display);
    if (egl.BindAPI(EGL_OPENGL_ES_API) != EGL_TRUE) {
        fprintf(stderr, "pf-gpu-hang: eglBindAPI failed: 0x%04x\n", egl.GetError());
        return false;
    }

    session->context = create_es31_context(session->display, config, session->robust);
    if (session->context == EGL_NO_CONTEXT) {
        fprintf(stderr, "pf-gpu-hang: %s: ES 3.1 context creation failed: 0x%04x\n",
                phase, egl.GetError());
        return false;
    }
    if (egl.MakeCurrent(session->display, EGL_NO_SURFACE, EGL_NO_SURFACE,
                        session->context) != EGL_TRUE) {
        fprintf(stderr, "pf-gpu-hang: %s: eglMakeCurrent failed: 0x%04x\n",
                phase, egl.GetError());
        return false;
    }
    session->context_current = true;

    if (!load_gl_entry_points(session->robust)) {
        return false;
    }
    {
        const GLubyte *version = gl.GetString(GL_VERSION);

        fprintf(stderr, "pf-gpu-hang: GL_VERSION=%s\n",
                version != NULL ? (const char *)version : "<null>");
    }
    drain_gl_errors("context setup");
    return true;
}

/*
 * Hang phase, run in a forked child before the parent has touched EGL. Device
 * loss is sticky for the session that observed it, so nothing here may be
 * reused by the follow-up; the child exits right after reporting.
 */
static bool hang_phase(void *ctx, struct pf_hang_child_result *out)
{
    struct session session;
    struct pf_hang_report scratch;
    bool ok = false;

    (void)ctx;
    memset(&scratch, 0, sizeof scratch);
    scratch.status = PF_HANG_STATUS_ERROR;
    if (session_open(&session, "hang") && run_hang(&scratch, session.robust)) {
        out->setup_ok = true;
        out->status = scratch.status;
        out->returned = scratch.hang_returned;
        out->submit_to_return_s = scratch.submit_to_return_s;
        ok = true;
    }
    session_close(&session);
    return ok;
}

/* Follow-up phase, run in the parent in its own fresh EGL display/context. */
static bool followup_phase(void *ctx, struct pf_hang_report *report)
{
    struct session session;
    bool ok;

    (void)ctx;
    ok = session_open(&session, "follow-up") && run_followup(report);
    session_close(&session);
    return ok;
}

int main(void)
{
    struct pf_hang_report report;
    struct pf_hang_ops ops;
    int rc;

    memset(&report, 0, sizeof report);
    report.status = PF_HANG_STATUS_ERROR;
    report.expected[0] = 1;
    report.expected[1] = 2;
    report.expected[2] = 3;
    report.expected[3] = 4;

    ops.ctx = NULL;
    ops.run_hang = hang_phase;
    ops.run_followup = followup_phase;
    /* Fork before any EGL init: the parent stays GPU-clean until the child
     * has reported. */
    rc = pf_hang_orchestrate(&ops, &report, HANG_CHILD_TIMEOUT_S);

    emit_report(&report);
    return rc;
}
