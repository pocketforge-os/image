#ifndef PF_GPU_HANG_REPORT_H
#define PF_GPU_HANG_REPORT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define PF_GPU_HANG_FOLLOWUP_VALUES 4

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

#endif /* PF_GPU_HANG_REPORT_H */