#ifndef PF_GPU_HANG_REPORT_H
#define PF_GPU_HANG_REPORT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define PF_GPU_HANG_FOLLOWUP_VALUES 4

/*
 * Raw status values captured by the device wait loop. They mirror the public
 * Khronos constants of the same names (KHR_robustness, EGL 1.5); they are
 * duplicated here so the pure report translation unit needs no EGL/GLES
 * headers and the host test can link it alone.
 */
#define PF_HANG_GL_NO_ERROR 0u
#define PF_HANG_GL_WAIT_FAILED 0x911Du
#define PF_HANG_GL_CONTEXT_LOST 0x0507u
#define PF_HANG_GL_GUILTY_CONTEXT_RESET 0x8253u
#define PF_HANG_GL_INNOCENT_CONTEXT_RESET 0x8254u
#define PF_HANG_GL_UNKNOWN_CONTEXT_RESET 0x8255u
#define PF_HANG_EGL_SUCCESS 0x3000
#define PF_HANG_EGL_CONTEXT_LOST 0x300E

/* hang.status values from the device binary contract. */
enum pf_hang_status {
    PF_HANG_STATUS_OK = 0,
    PF_HANG_STATUS_CONTEXT_LOST,
    PF_HANG_STATUS_ERROR
};

struct pf_hang_report {
    bool hang_returned;
    double submit_to_return_s;
    enum pf_hang_status status;
    bool followup_dispatched;
    bool followup_verified;
    uint32_t expected[PF_GPU_HANG_FOLLOWUP_VALUES];
    uint32_t actual[PF_GPU_HANG_FOLLOWUP_VALUES];
};

/*
 * Formats one contract JSON object (with a trailing newline) into out.
 * Pure function: no GL, EGL or I/O. Returns the number of bytes the full
 * object needs (snprintf semantics), or -1 on an invalid argument.
 */
int pf_hang_report_format(const struct pf_hang_report *report, char *out, size_t out_size);

/* Contract status string: "ok", "context_lost" or "error". */
const char *pf_hang_status_name(enum pf_hang_status status);

/*
 * Maps the wait outcome to the contract status and hang.returned. Pure
 * function: the caller passes the first non-clean value observed for each
 * channel (never a value re-read from a one-shot driver status). Sets
 * *returned when returned is non-NULL.
 */
enum pf_hang_status pf_hang_classify(uint32_t wait_status, bool wait_done,
                                     uint32_t reset, uint32_t gl_error,
                                     int32_t egl_error, bool *returned);

#endif /* PF_GPU_HANG_REPORT_H */