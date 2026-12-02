#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
app="${root}/apps/pf-gpu-hang"
rootfs_builder="${root}/scripts/build-rootfs.sh"
artifact_checker="${root}/scripts/verify-no-gpu-artifacts.sh"
workflow="${root}/.github/workflows/hermetic-tests.yml"
makefile="${root}/Makefile"
scratch="$(mktemp -d "${RUNNER_TEMP:-/tmp}/pf-gpu-hang.XXXXXX")"

cleanup() {
    find "${scratch}" -mindepth 1 -delete
    rmdir "${scratch}"
}
trap cleanup EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

# (a) The report emitter is a pure formatter: a host driver links report.c
# alone (no EGL/GLES, no -ldl) and every emitted object is checked against the
# device binary contract from tests/pf-test/gpu-hang-recovery/README.md.
for required in src/main.c src/report.c src/report.h src/orchestrate.c src/orchestrate.h include/VENDORED; do
    [ -f "${app}/${required}" ] || fail "missing ${app}/${required}"
done
for header in EGL/egl.h EGL/eglext.h EGL/eglplatform.h \
        GLES2/gl2ext.h GLES2/gl2platform.h GLES3/gl31.h \
        GLES3/gl3platform.h KHR/khrplatform.h; do
    [ -f "${app}/include/${header}" ] || fail "missing vendored header ${header}"
done

grep -F 'pocketforge-os/gpu-um-tsp' "${app}/include/VENDORED" >/dev/null \
    || fail 'VENDORED does not record the producer repo'
grep -F 'f1d01899c2b626af110ea2e62e562d64ca7392fa' "${app}/include/VENDORED" >/dev/null \
    || fail 'VENDORED does not record the producer commit'
grep -F '81cbfd5853734b46d43f45203bfc15d406e940566a179dfcaec1e729af601ff7' \
    "${app}/include/VENDORED" >/dev/null \
    || fail 'VENDORED does not record the header archive sha256'
find "${app}/include" -type f ! -name VENDORED -printf '%P\n' \
    | LC_ALL=C sort > "${scratch}/headers.actual"
grep -E '^include/' "${app}/include/VENDORED" | awk '{print $1}' \
    | sed 's|^include/||' | LC_ALL=C sort > "${scratch}/headers.listed"
diff -u "${scratch}/headers.listed" "${scratch}/headers.actual" \
    || fail 'VENDORED file list does not match apps/pf-gpu-hang/include'

if grep -Eq '#include[[:space:]]*<(EGL|GLES)' "${app}/src/report.c" "${app}/src/report.h"; then
    fail 'report emitter must not include EGL/GLES headers'
fi
if grep -Eq 'egl[A-Z]|gl[A-Z]' "${app}/src/report.c"; then
    fail 'report emitter must not reference EGL/GL entry points'
fi

cat > "${scratch}/report-driver.c" <<'DRIVER_EOF'
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "report.h"

static int emit(const struct pf_hang_report *report)
{
    char buffer[512];
    int needed = pf_hang_report_format(report, buffer, sizeof buffer);

    if (needed < 0 || (size_t)needed >= sizeof buffer) {
        fprintf(stderr, "report did not fit its buffer\n");
        return 1;
    }
    if (fwrite(buffer, 1, (size_t)needed, stdout) != (size_t)needed) {
        fprintf(stderr, "report write failed\n");
        return 1;
    }
    return 0;
}

static void fill_expected(struct pf_hang_report *report)
{
    report->expected[0] = 1;
    report->expected[1] = 2;
    report->expected[2] = 3;
    report->expected[3] = 4;
}

int main(void)
{
    struct pf_hang_report report;

    memset(&report, 0, sizeof report);
    fill_expected(&report);
    report.hang_returned = true;
    report.submit_to_return_s = 1.25;
    report.status = PF_HANG_STATUS_OK;
    report.followup_dispatched = true;
    report.followup_verified = true;
    memcpy(report.actual, report.expected, sizeof report.actual);
    if (emit(&report) != 0) {
        return 1;
    }

    report.status = PF_HANG_STATUS_CONTEXT_LOST;
    report.submit_to_return_s = 62.5;
    if (emit(&report) != 0) {
        return 1;
    }

    report.status = PF_HANG_STATUS_ERROR;
    report.submit_to_return_s = 0.75;
    report.followup_verified = false;
    report.actual[3] = 5;
    if (emit(&report) != 0) {
        return 1;
    }

    memset(&report, 0, sizeof report);
    fill_expected(&report);
    report.status = PF_HANG_STATUS_ERROR;
    report.submit_to_return_s = 0.0;
    report.followup_dispatched = false;
    report.followup_verified = false;
    if (emit(&report) != 0) {
        return 1;
    }

    return 0;
}
DRIVER_EOF

cc -std=c11 -Wall -Wextra -Werror -I"${app}/src" \
    -o "${scratch}/report-driver" \
    "${scratch}/report-driver.c" "${app}/src/report.c"
"${scratch}/report-driver" > "${scratch}/reports.jsonl"

python3 -I - "${scratch}/reports.jsonl" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    lines = [line for line in handle if line.strip()]
if len(lines) != 4:
    sys.exit(f"expected 4 contract reports, got {len(lines)}")

statuses = {"ok", "context_lost", "error"}
hang_keys = {"returned", "submit_to_return_s", "status"}
followup_keys = {"dispatched", "verified", "expected", "actual"}
reports = []

for index, line in enumerate(lines):
    try:
        report = json.loads(line)
    except json.JSONDecodeError as exc:
        sys.exit(f"report {index}: not a JSON object: {exc}")
    if not isinstance(report, dict) or set(report) != {"hang", "followup"}:
        sys.exit(f"report {index}: top-level keys must be exactly hang+followup")
    hang = report["hang"]
    followup = report["followup"]
    if not isinstance(hang, dict) or set(hang) != hang_keys:
        sys.exit(f"report {index}: hang keys are {sorted(hang)}")
    if not isinstance(followup, dict) or set(followup) != followup_keys:
        sys.exit(f"report {index}: followup keys are {sorted(followup)}")
    if type(hang["returned"]) is not bool:
        sys.exit(f"report {index}: hang.returned must be a JSON boolean")
    duration = hang["submit_to_return_s"]
    if isinstance(duration, bool) or not isinstance(duration, (int, float)):
        sys.exit(f"report {index}: hang.submit_to_return_s must be a JSON number")
    if hang["status"] not in statuses:
        sys.exit(f"report {index}: hang.status {hang['status']!r} is not in {sorted(statuses)}")
    if hang["returned"] and not duration > 0:
        sys.exit(f"report {index}: returned=true requires submit_to_return_s > 0")
    if type(followup["dispatched"]) is not bool or type(followup["verified"]) is not bool:
        sys.exit(f"report {index}: followup.dispatched/verified must be JSON booleans")
    for key in ("expected", "actual"):
        values = followup[key]
        if not isinstance(values, list) or len(values) != 4:
            sys.exit(f"report {index}: followup.{key} must be a 4-element array")
        if any(type(value) is not int for value in values):
            sys.exit(f"report {index}: followup.{key} must contain JSON integers")
    reports.append(report)

sequence = [(report["hang"]["status"], report["hang"]["returned"]) for report in reports]
wanted = [("ok", True), ("context_lost", True), ("error", True), ("error", False)]
if sequence != wanted:
    sys.exit(f"report sequence {sequence} != {wanted}")
if reports[0]["followup"]["verified"] is not True:
    sys.exit("report 0: the ok report must carry a verified follow-up")
if reports[1]["followup"]["verified"] is not True:
    sys.exit("report 1: the context_lost report must carry a verified follow-up")
if reports[2]["followup"]["verified"] is not False:
    sys.exit("report 2: the error report must carry an unverified follow-up")
if reports[3]["followup"]["dispatched"] is not False:
    sys.exit("report 3: a setup failure must not claim a dispatched follow-up")
PY

# (a2) The status mapping is a pure function so the wait loop can keep the
# first one-shot reset/GL/EGL observation instead of re-reading fresh state.
# Every contract row is exercised with the real Khronos constants.
cat > "${scratch}/classify-driver.c" <<'CLASSIFY_EOF'
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

#include <EGL/egl.h>
#include <GLES3/gl31.h>
#include <GLES2/gl2ext.h>

#include "report.h"

struct classify_row {
    const char *name;
    uint32_t wait_status;
    bool wait_done;
    uint32_t reset;
    uint32_t gl_error;
    int32_t egl_error;
};

int main(void)
{
    static const struct classify_row rows[] = {
        {"guilty-reset", GL_TIMEOUT_EXPIRED, true,
         GL_GUILTY_CONTEXT_RESET_KHR, GL_NO_ERROR, EGL_SUCCESS},
        {"innocent-reset", GL_TIMEOUT_EXPIRED, true,
         GL_INNOCENT_CONTEXT_RESET_KHR, GL_NO_ERROR, EGL_SUCCESS},
        {"lost-reset", GL_TIMEOUT_EXPIRED, true,
         GL_CONTEXT_LOST_KHR, GL_NO_ERROR, EGL_SUCCESS},
        {"unknown-reset", GL_TIMEOUT_EXPIRED, true,
         GL_UNKNOWN_CONTEXT_RESET_KHR, GL_NO_ERROR, EGL_SUCCESS},
        {"reset-beats-gl-error", GL_TIMEOUT_EXPIRED, true,
         GL_GUILTY_CONTEXT_RESET_KHR, GL_OUT_OF_MEMORY, EGL_SUCCESS},
        {"gl-context-lost", GL_TIMEOUT_EXPIRED, true,
         GL_NO_ERROR, GL_CONTEXT_LOST_KHR, EGL_SUCCESS},
        {"egl-context-lost", GL_TIMEOUT_EXPIRED, true,
         GL_NO_ERROR, GL_NO_ERROR, EGL_CONTEXT_LOST},
        {"gl-error-observed", GL_TIMEOUT_EXPIRED, true,
         GL_NO_ERROR, GL_OUT_OF_MEMORY, EGL_SUCCESS},
        {"egl-error-observed", GL_TIMEOUT_EXPIRED, true,
         GL_NO_ERROR, GL_NO_ERROR, EGL_BAD_ACCESS},
        {"wait-failed", GL_WAIT_FAILED, true,
         GL_NO_ERROR, GL_NO_ERROR, EGL_SUCCESS},
        {"clean-signaled", GL_CONDITION_SATISFIED, true,
         GL_NO_ERROR, GL_NO_ERROR, EGL_SUCCESS},
        {"cap-expired", GL_TIMEOUT_EXPIRED, false,
         GL_NO_ERROR, GL_NO_ERROR, EGL_SUCCESS},
    };
    size_t i;

    for (i = 0; i < sizeof rows / sizeof rows[0]; i++) {
        bool returned = false;
        enum pf_hang_status status = pf_hang_classify(
            rows[i].wait_status, rows[i].wait_done, rows[i].reset,
            rows[i].gl_error, rows[i].egl_error, &returned);

        printf("%s %s %d\n", rows[i].name, pf_hang_status_name(status),
               returned ? 1 : 0);
    }
    return 0;
}
CLASSIFY_EOF

cc -std=c11 -Wall -Wextra -Werror -I"${app}/include" -I"${app}/src" \
    -o "${scratch}/classify-driver" \
    "${scratch}/classify-driver.c" "${app}/src/report.c"
"${scratch}/classify-driver" > "${scratch}/classify.txt"

python3 -I - "${scratch}/classify.txt" <<'PY'
import sys

expected = {
    "guilty-reset": ("context_lost", True),
    "innocent-reset": ("context_lost", True),
    "lost-reset": ("context_lost", True),
    "unknown-reset": ("error", True),
    "reset-beats-gl-error": ("context_lost", True),
    "gl-context-lost": ("context_lost", True),
    "egl-context-lost": ("context_lost", True),
    "gl-error-observed": ("error", True),
    "egl-error-observed": ("error", True),
    "wait-failed": ("error", True),
    "clean-signaled": ("ok", True),
    "cap-expired": ("error", False),
}

with open(sys.argv[1], encoding="utf-8") as handle:
    rows = [line.split() for line in handle if line.strip()]
if len(rows) != len(expected):
    sys.exit(f"expected {len(expected)} classification rows, got {len(rows)}")

seen = set()
for parts in rows:
    if len(parts) != 3:
        sys.exit(f"malformed classification row: {parts}")
    name, status, returned = parts
    if name not in expected:
        sys.exit(f"unexpected classification row {name!r}")
    if name in seen:
        sys.exit(f"duplicate classification row {name!r}")
    seen.add(name)
    if returned not in ("0", "1"):
        sys.exit(f"{name}: returned must be 0 or 1, got {returned!r}")
    got_returned = returned == "1"
    want_status, want_returned = expected[name]
    if status != want_status or got_returned != want_returned:
        sys.exit(
            f"{name}: got ({status}, returned={got_returned}), "
            f"want ({want_status}, returned={want_returned})"
        )
if seen != set(expected):
    sys.exit(f"missing classification rows: {sorted(set(expected) - seen)}")
PY

# (a3) Hang/follow-up orchestration. The hang runs in a forked child and the
# follow-up runs in the parent in a fresh EGL/device session (device loss is
# sticky for the session that saw it). A GPU-free driver supplies fake ops:
# the fake "session" is a process-global flag standing in for EGL display +
# kernel contexts, so state leaking from the hang phase into the follow-up
# is visible, and a child that crashes, vanishes or hangs is simulated.
cat > "${scratch}/orchestrate-driver.c" <<'ORCH_EOF'
#define _POSIX_C_SOURCE 200809L
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#include "orchestrate.h"
#include "report.h"

enum child_mode { CHILD_RESULT, CHILD_SETUP_FAIL, CHILD_ABORT, CHILD_EXIT_SILENT, CHILD_SLEEP };

struct fake {
    enum child_mode mode;
    enum pf_hang_status status;
    bool returned;
    double seconds;
    /* parent-side observations */
    bool session_open;       /* fake EGL display initialised in THIS process */
    int followup_calls;
    bool followup_saw_open_session;
    pid_t parent_pid;
};

static bool fake_run_hang(void *ctx, struct pf_hang_child_result *out)
{
    struct fake *fake = ctx;

    fake->session_open = true; /* child-side EGL init; sticky device loss */
    switch (fake->mode) {
    case CHILD_SETUP_FAIL:
        return false;
    case CHILD_ABORT:
        abort();
    case CHILD_EXIT_SILENT:
        _exit(0);
    case CHILD_SLEEP:
        for (;;) {
            sleep(1000);
        }
    case CHILD_RESULT:
        break;
    }
    out->setup_ok = true;
    out->status = fake->status;
    out->returned = fake->returned;
    out->submit_to_return_s = fake->seconds;
    return true;
}

static bool fake_run_followup(void *ctx, struct pf_hang_report *report)
{
    struct fake *fake = ctx;

    fake->followup_calls++;
    if (fake->session_open) {
        fake->followup_saw_open_session = true;
    }
    fake->session_open = true; /* fresh init in the parent */
    report->followup_dispatched = true;
    memcpy(report->actual, report->expected, sizeof report->actual);
    report->followup_verified = true;
    return true;
}

static void run_case(const char *name, enum child_mode mode,
                     enum pf_hang_status status, bool returned,
                     double seconds, unsigned timeout_s)
{
    struct fake fake;
    struct pf_hang_ops ops;
    struct pf_hang_report report;
    char buffer[512];
    time_t started = time(NULL);
    int rc;

    memset(&fake, 0, sizeof fake);
    fake.mode = mode;
    fake.status = status;
    fake.returned = returned;
    fake.seconds = seconds;
    fake.parent_pid = getpid();
    ops.ctx = &fake;
    ops.run_hang = fake_run_hang;
    ops.run_followup = fake_run_followup;

    memset(&report, 0, sizeof report);
    report.status = PF_HANG_STATUS_ERROR;
    report.expected[0] = 1;
    report.expected[1] = 2;
    report.expected[2] = 3;
    report.expected[3] = 4;

    rc = pf_hang_orchestrate(&ops, &report, timeout_s);
    printf("CASE %s rc=%d followup_calls=%d reused_session=%d elapsed=%ld\n",
           name, rc, fake.followup_calls,
           fake.followup_saw_open_session ? 1 : 0,
           (long)(time(NULL) - started));
    if (pf_hang_report_format(&report, buffer, sizeof buffer) < 0) {
        exit(2);
    }
    fputs(buffer, stdout);
    fflush(stdout);
}

int main(void)
{
    run_case("lost", CHILD_RESULT, PF_HANG_STATUS_CONTEXT_LOST, true, 62.5, 30);
    run_case("ok", CHILD_RESULT, PF_HANG_STATUS_OK, true, 1.25, 30);
    run_case("setup-fail", CHILD_SETUP_FAIL, PF_HANG_STATUS_ERROR, false, 0.0, 30);
    run_case("crash", CHILD_ABORT, PF_HANG_STATUS_OK, true, 3.0, 30);
    run_case("silent-exit", CHILD_EXIT_SILENT, PF_HANG_STATUS_OK, true, 3.0, 30);
    run_case("timeout", CHILD_SLEEP, PF_HANG_STATUS_OK, true, 3.0, 1);
    return 0;
}
ORCH_EOF

cc -std=c11 -Wall -Wextra -Werror -I"${app}/src" \
    -o "${scratch}/orchestrate-driver" \
    "${scratch}/orchestrate-driver.c" "${app}/src/orchestrate.c" \
    "${app}/src/report.c"
# The driver may die in a case (that is what the python check reports).
timeout 60 "${scratch}/orchestrate-driver" > "${scratch}/orchestrate.out" 2>/dev/null || true

python3 -I - "${scratch}/orchestrate.out" <<'PY'
import json
import re
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    lines = [line for line in handle.read().splitlines() if line.strip()]
cases = {}
for head, body in zip(lines[0::2], lines[1::2]):
    match = re.fullmatch(
        r"CASE (\S+) rc=(\d+) followup_calls=(\d+) reused_session=(\d) elapsed=(\d+)",
        head)
    if not match:
        sys.exit(f"malformed case line: {head!r}")
    cases[match.group(1)] = (int(match.group(2)), int(match.group(3)),
                             int(match.group(4)), int(match.group(5)),
                             json.loads(body))

def need(name, rc, calls, status, returned):
    if name not in cases:
        sys.exit(f"{name}: no result (the driver died before reaching it)")
    got_rc, got_calls, reused, elapsed, doc = cases[name]
    if reused:
        sys.exit(f"{name}: follow-up saw the hang phase's EGL session; it must init fresh")
    if got_rc != rc:
        sys.exit(f"{name}: rc={got_rc}, want {rc}")
    if got_calls != calls:
        sys.exit(f"{name}: follow-up ran {got_calls} times, want {calls}")
    if doc["hang"]["status"] != status or doc["hang"]["returned"] is not returned:
        sys.exit(f"{name}: hang={doc['hang']}, want status={status} returned={returned}")
    if (calls == 1) != doc["followup"]["dispatched"]:
        sys.exit(f"{name}: followup.dispatched={doc['followup']['dispatched']}")
    return doc

doc = need("lost", 0, 1, "context_lost", True)
if doc["hang"]["submit_to_return_s"] != 62.5 or doc["followup"]["verified"] is not True:
    sys.exit(f"lost: child's hang result or parent follow-up lost: {doc}")
doc = need("ok", 0, 1, "ok", True)
if doc["hang"]["submit_to_return_s"] != 1.25:
    sys.exit(f"ok: submit_to_return_s={doc['hang']['submit_to_return_s']}")
need("setup-fail", 1, 0, "error", False)
for name in ("crash", "silent-exit", "timeout"):
    # A child without a result is an error, never the fake's "ok"; the
    # follow-up still runs in the parent to show the device state.
    need(name, 1, 1, "error", False)
if len(cases) != 6:
    sys.exit(f"expected 6 cases, got {len(cases)}")
if cases["timeout"][3] > 20:
    sys.exit(f"timeout: took {cases['timeout'][3]} s for a 1 s limit")
PY

# (b) Compile the full binary on the host against the vendored Khronos headers.
# Compile only: never execute it, because a host libEGL could run the hang on a
# software rasterizer.
cc -std=c11 -Wall -Wextra -Werror \
    -I"${app}/include" -I"${app}/src" \
    -o "${scratch}/pf-gpu-hang-host" \
    "${app}/src/main.c" "${app}/src/report.c" "${app}/src/orchestrate.c" \
    -lm -ldl
if readelf -d "${scratch}/pf-gpu-hang-host" \
        | grep -Eq 'NEEDED.*(libEGL|libGLES)'; then
    fail 'host binary must not link libEGL/libGLESv2 (dlopen only)'
fi

# (c) Run the host binary against fake EGL/GLES libraries only. The fakes
# mimic the device's GLVND dispatcher: core EGL entry points and
# eglGetProcAddress are exported, but eglGetPlatformDisplayEXT is reachable
# only through eglGetProcAddress. The fake platform-display entry returns
# EGL_NO_DISPLAY, so the run stops at a controlled point and touches no GPU.
# The fake libEGL constructor prints a marker, which proves the fake directory
# (the only entry in LD_LIBRARY_PATH) was the loaded library source.
fake="${scratch}/fake-libs"
mkdir -p "${fake}"

cat > "${scratch}/fake-egl.c" <<'FAKE_EGL_EOF'
#define _POSIX_C_SOURCE 200809L

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef unsigned int EGLBoolean;
typedef unsigned int EGLenum;
typedef int EGLint;
typedef void *EGLDisplay;
typedef void *EGLConfig;
typedef void *EGLContext;
typedef void *EGLSurface;
typedef void (*EGLProc)(void);

#define EGL_TRUE 1u
#define EGL_FALSE 0u
#define EGL_SUCCESS 0x3000
#define EGL_EXTENSIONS 0x3055
#define EGL_OPENGL_ES_API 0x30A0
#define EGL_NO_DISPLAY ((EGLDisplay)0)
#define EGL_NO_CONFIG_KHR ((EGLConfig)0)
#define EGL_NO_CONTEXT ((EGLContext)0)
#define EGL_NO_SURFACE ((EGLSurface)0)
#define EGL_PLATFORM_SURFACELESS_MESA 0x31DD

static const char default_client_extensions[] =
    "EGL_EXT_client_extensions EGL_EXT_platform_base "
    "EGL_MESA_platform_surfaceless";

__attribute__((constructor))
static void fake_egl_loaded(void)
{
    fprintf(stderr, "fake-egl: loaded\n");
}

static const char *client_extensions(void)
{
    const char *override = getenv("PF_FAKE_EGL_CLIENT_EXTENSIONS");

    return override != NULL ? override : default_client_extensions;
}

static EGLDisplay fake_get_platform_display(EGLenum platform,
                                            void *native_display,
                                            const EGLint *attrib_list)
{
    (void)platform;
    (void)native_display;
    (void)attrib_list;
    fprintf(stderr, "fake-egl: eglGetPlatformDisplayEXT called\n");
    return EGL_NO_DISPLAY;
}

EGLProc eglGetProcAddress(const char *name)
{
    if (name != NULL && strcmp(name, "eglGetPlatformDisplayEXT") == 0) {
        return (EGLProc)fake_get_platform_display;
    }
    return NULL;
}

EGLint eglGetError(void)
{
    return (EGLint)EGL_SUCCESS;
}

EGLBoolean eglInitialize(EGLDisplay display, EGLint *major, EGLint *minor)
{
    (void)display;
    if (major != NULL) {
        *major = 1;
    }
    if (minor != NULL) {
        *minor = 4;
    }
    return EGL_TRUE;
}

EGLBoolean eglTerminate(EGLDisplay display)
{
    (void)display;
    return EGL_TRUE;
}

const char *eglQueryString(EGLDisplay display, EGLint name)
{
    if (display == EGL_NO_DISPLAY && name == EGL_EXTENSIONS) {
        return client_extensions();
    }
    return NULL;
}

EGLBoolean eglBindAPI(EGLenum api)
{
    (void)api;
    return EGL_TRUE;
}

EGLBoolean eglChooseConfig(EGLDisplay display, const EGLint *attribs,
                           EGLConfig *configs, EGLint size, EGLint *count)
{
    (void)display;
    (void)attribs;
    (void)configs;
    (void)size;
    if (count != NULL) {
        *count = 0;
    }
    return EGL_FALSE;
}

EGLContext eglCreateContext(EGLDisplay display, EGLConfig config,
                            EGLContext share, const EGLint *attribs)
{
    (void)display;
    (void)config;
    (void)share;
    (void)attribs;
    return EGL_NO_CONTEXT;
}

EGLBoolean eglDestroyContext(EGLDisplay display, EGLContext context)
{
    (void)display;
    (void)context;
    return EGL_TRUE;
}

EGLBoolean eglMakeCurrent(EGLDisplay display, EGLSurface draw, EGLSurface read,
                          EGLContext context)
{
    (void)display;
    (void)draw;
    (void)read;
    (void)context;
    return EGL_TRUE;
}
FAKE_EGL_EOF

cat > "${scratch}/fake-gles.c" <<'FAKE_GLES_EOF'
#include <stdio.h>

__attribute__((constructor))
static void fake_gles_loaded(void)
{
    fprintf(stderr, "fake-gles: loaded\n");
}

int pf_fake_gles_stub(void)
{
    return 0;
}
FAKE_GLES_EOF

cc -std=c11 -Wall -Wextra -Werror -Wno-cast-function-type -fPIC -shared \
    -o "${fake}/libEGL.so.1" "${scratch}/fake-egl.c"
cc -std=c11 -Wall -Wextra -Werror -fPIC -shared \
    -o "${fake}/libGLESv2.so.2" "${scratch}/fake-gles.c"

run_fake_egl() {
    local name=$1
    local rc

    shift
    set +e
    env -u LD_PRELOAD -u LD_LIBRARY_PATH \
        LD_LIBRARY_PATH="${fake}" "$@" \
        timeout 10 "${scratch}/pf-gpu-hang-host" \
        >"${scratch}/${name}.out" 2>"${scratch}/${name}.err"
    rc=$?
    set -e
    [ "${rc}" -eq 1 ] \
        || fail "${name}: fake-library run exited ${rc}, want setup failure 1"
    grep -F 'fake-egl: loaded' "${scratch}/${name}.err" >/dev/null \
        || fail "${name}: fake libEGL was not the loaded library"
}

run_fake_egl fake-run
if grep -F 'lacks' "${scratch}/fake-run.err" >/dev/null; then
    fail "fake-run: loader rejected an EGL entry point the device also lacks:" \
        "$(grep -F 'lacks' "${scratch}/fake-run.err" | head -n 1)"
fi
grep -F 'eglGetPlatformDisplayEXT(surfaceless) failed' \
    "${scratch}/fake-run.err" >/dev/null \
    || fail 'fake-run: did not reach the surfaceless display call'
grep -F 'fake-egl: eglGetPlatformDisplayEXT called' \
    "${scratch}/fake-run.err" >/dev/null \
    || fail 'fake-run: fake eglGetPlatformDisplayEXT was not called'
python3 -I - "${scratch}/fake-run.out" error <<'PY'
import json
import sys

path, want_status = sys.argv[1], sys.argv[2]
with open(path, encoding="utf-8") as handle:
    lines = handle.read().splitlines()
if len(lines) != 1:
    sys.exit(f"expected one JSON line on stdout, got {len(lines)}")
document = json.loads(lines[0])
if document["hang"]["status"] != want_status:
    sys.exit(f"hang.status={document['hang']['status']!r}, want {want_status!r}")
if document["hang"]["returned"] is not False:
    sys.exit("hang.returned must be false before any GPU work")
if document["followup"]["dispatched"] is not False:
    sys.exit("followup.dispatched must be false before any GPU work")
PY

# A missing client extension is reported as one typed line naming it, and the
# surfaceless display entry point is never called.
run_fake_egl missing-extension \
    "PF_FAKE_EGL_CLIENT_EXTENSIONS=EGL_EXT_platform_base"
grep -F 'missing client EGL extension EGL_MESA_platform_surfaceless' \
    "${scratch}/missing-extension.err" >/dev/null \
    || fail 'missing-extension: no typed line naming EGL_MESA_platform_surfaceless'
if grep -F 'fake-egl: eglGetPlatformDisplayEXT called' \
        "${scratch}/missing-extension.err" >/dev/null; then
    fail 'missing-extension: called eglGetPlatformDisplayEXT without the extension'
fi
python3 -I - "${scratch}/missing-extension.out" error <<'PY'
import json
import sys

path, want_status = sys.argv[1], sys.argv[2]
with open(path, encoding="utf-8") as handle:
    lines = handle.read().splitlines()
if len(lines) != 1:
    sys.exit(f"expected one JSON line on stdout, got {len(lines)}")
document = json.loads(lines[0])
if document["hang"]["status"] != want_status:
    sys.exit(f"hang.status={document['hang']['status']!r}, want {want_status!r}")
PY

# (d) Static image-integration checks.
grep -F 'PF_GPU_HANG_BIN="${WORK}/pf-gpu-hang"' "${rootfs_builder}" >/dev/null \
    || fail 'build-rootfs.sh does not cross-compile into ${WORK}/pf-gpu-hang'
grep -F 'PF_GPU_HANG_SRC_DIR="${SRC_DIR}/apps/pf-gpu-hang"' "${rootfs_builder}" >/dev/null \
    || fail 'build-rootfs.sh does not build apps/pf-gpu-hang'
grep -F -- '-I"${PF_GPU_HANG_SRC_DIR}/include"' "${rootfs_builder}" >/dev/null \
    || fail 'build-rootfs.sh cross build lacks the vendored include dir'
grep -F -- '"${PF_GPU_HANG_SRC_DIR}/src/report.c"' "${rootfs_builder}" >/dev/null \
    || fail 'build-rootfs.sh cross build lacks src/report.c'
grep -F -- '"${PF_GPU_HANG_SRC_DIR}/src/orchestrate.c"' "${rootfs_builder}" >/dev/null \
    || fail 'build-rootfs.sh cross build lacks src/orchestrate.c'
grep -F -- '-lm -ldl' "${rootfs_builder}" >/dev/null \
    || fail 'build-rootfs.sh pf-gpu-hang cross build must link only libc/libm/libdl'
grep -F 'export PF_GPU_HANG_BIN' "${rootfs_builder}" >/dev/null \
    || fail 'build-rootfs.sh does not export PF_GPU_HANG_BIN'
grep -F 'PF_GPU_HANG_BIN=${PF_GPU_HANG_BIN}' "${rootfs_builder}" >/dev/null \
    || fail 'build-rootfs.sh does not pass PF_GPU_HANG_BIN to the customize hook'

install_line='install -m 0755 "${PF_GPU_HANG_BIN}" "${ROOTFS}/opt/pocketforge/bin/pf-gpu-hang"'
install_hits="$(grep -Fc -- "${install_line}" "${rootfs_builder}" || true)"
[ "${install_hits}" = 1 ] \
    || fail "expected exactly one pf-gpu-hang install line, found ${install_hits}"

# The install must sit inside an if whose condition is the CTS dev gate.
python3 -I - "${rootfs_builder}" "${install_line}" <<'PY'
import re
import sys

path, needle = sys.argv[1], sys.argv[2]
with open(path, encoding="utf-8") as handle:
    lines = handle.read().splitlines()
hits = [index for index, line in enumerate(lines) if needle in line]
if len(hits) != 1:
    sys.exit(f"expected one pf-gpu-hang install line, found {len(hits)}")
install = hits[0]
start = install
while start >= 0 and not re.match(r"^if\b", lines[start]):
    start -= 1
if start < 0:
    sys.exit("pf-gpu-hang install has no governing if")
condition = lines[start]
depth = 0
end = start
while end < len(lines):
    if re.match(r"^if\b", lines[end]):
        depth += 1
    elif re.match(r"^fi\b", lines[end]):
        depth -= 1
        if depth == 0:
            break
    end += 1
if end >= len(lines) or not start < install < end:
    sys.exit("pf-gpu-hang install is outside its governing if")
for token in ("VARIANT", "dev", "PF_DEVICE_ID", "a133-open-7x-gpu-cts"):
    if token not in condition:
        sys.exit(f"install gate condition lacks {token!r}: {condition}")
PY

grep -F -- "-name 'pf-gpu-hang'" "${artifact_checker}" >/dev/null \
    || fail 'verify-no-gpu-artifacts.sh does not list pf-gpu-hang'

# Behavioural check of the gpu_model=none list: the binary is rejected there
# even before its bytes exist, and a clean tree still passes.
mkdir -p "${scratch}/gpu-none/opt/pocketforge/bin"
: > "${scratch}/gpu-none/opt/pocketforge/bin/pf-gpu-hang"
if PF_GPU_MODEL=none PF_DISPLAY_PIPELINE=none sh "${artifact_checker}" \
        "${scratch}/gpu-none" fixture >"${scratch}/none.out" 2>"${scratch}/none.err"; then
    fail 'gpu_model=none accepted a pf-gpu-hang artifact'
fi
grep -F 'GPU artifact reached gpu_model=none fixture: opt/pocketforge/bin/pf-gpu-hang' \
    "${scratch}/none.err" >/dev/null \
    || fail 'gpu_model=none rejection did not name pf-gpu-hang'
rm -f "${scratch}/gpu-none/opt/pocketforge/bin/pf-gpu-hang"
PF_GPU_MODEL=none PF_DISPLAY_PIPELINE=none sh "${artifact_checker}" \
    "${scratch}/gpu-none" clean-fixture >/dev/null \
    || fail 'gpu_model=none clean fixture stopped passing'

# Registration mirrors tests/test-cts-bundle-image.sh at every site.
test "$(grep -Fxc '            tests/test-pf-gpu-hang.sh' "${workflow}")" -eq 1 \
    || fail 'tests/test-pf-gpu-hang.sh is not registered exactly once in hermetic-tests.yml'
grep -Fx 'test-pf-gpu-hang:' "${makefile}" >/dev/null \
    || fail 'Makefile has no test-pf-gpu-hang target'
grep -Eq '^\.PHONY:.*[[:space:]]test-pf-gpu-hang([[:space:]]|$)' "${makefile}" \
    || fail 'Makefile .PHONY does not list test-pf-gpu-hang'

echo 'PASS: pf-gpu-hang report honours the device contract and the CTS-image gate'