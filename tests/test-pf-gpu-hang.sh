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
for required in src/main.c src/report.c src/report.h include/VENDORED; do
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

# (b) Compile the full binary on the host against the vendored Khronos headers.
# Compile only: never execute it, because a host libEGL could run the hang on a
# software rasterizer.
cc -std=c11 -Wall -Wextra -Werror \
    -I"${app}/include" -I"${app}/src" \
    -o "${scratch}/pf-gpu-hang-host" \
    "${app}/src/main.c" "${app}/src/report.c" \
    -lm -ldl
if readelf -d "${scratch}/pf-gpu-hang-host" \
        | grep -Eq 'NEEDED.*(libEGL|libGLES)'; then
    fail 'host binary must not link libEGL/libGLESv2 (dlopen only)'
fi

# (c) Static image-integration checks.
grep -F 'PF_GPU_HANG_BIN="${WORK}/pf-gpu-hang"' "${rootfs_builder}" >/dev/null \
    || fail 'build-rootfs.sh does not cross-compile into ${WORK}/pf-gpu-hang'
grep -F 'PF_GPU_HANG_SRC_DIR="${SRC_DIR}/apps/pf-gpu-hang"' "${rootfs_builder}" >/dev/null \
    || fail 'build-rootfs.sh does not build apps/pf-gpu-hang'
grep -F -- '-I"${PF_GPU_HANG_SRC_DIR}/include"' "${rootfs_builder}" >/dev/null \
    || fail 'build-rootfs.sh cross build lacks the vendored include dir'
grep -F -- '"${PF_GPU_HANG_SRC_DIR}/src/report.c"' "${rootfs_builder}" >/dev/null \
    || fail 'build-rootfs.sh cross build lacks src/report.c'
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