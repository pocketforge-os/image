#include "report.h"

#include <stdio.h>

const char *pf_hang_status_name(enum pf_hang_status status)
{
    switch (status) {
    case PF_HANG_STATUS_OK:
        return "ok";
    case PF_HANG_STATUS_CONTEXT_LOST:
        return "context_lost";
    case PF_HANG_STATUS_ERROR:
        return "error";
    }
    return "error";
}

/*
 * Maps the wait outcome to the contract status. The caller supplies the first
 * non-clean value observed for each channel; this function never queries the
 * driver, so a one-shot reset or error report cannot be lost by a second read.
 * The PF_HANG_* values mirror the public Khronos enums (see report.h).
 */
enum pf_hang_status pf_hang_classify(uint32_t wait_status, bool wait_done,
                                     uint32_t reset, uint32_t gl_error,
                                     int32_t egl_error, bool *returned)
{
    enum pf_hang_status status;
    bool ran = true;

    if (reset == PF_HANG_GL_GUILTY_CONTEXT_RESET ||
        reset == PF_HANG_GL_INNOCENT_CONTEXT_RESET ||
        reset == PF_HANG_GL_CONTEXT_LOST) {
        status = PF_HANG_STATUS_CONTEXT_LOST;
    } else if (reset == PF_HANG_GL_UNKNOWN_CONTEXT_RESET) {
        status = PF_HANG_STATUS_ERROR;
    } else if (gl_error == PF_HANG_GL_CONTEXT_LOST ||
               egl_error == PF_HANG_EGL_CONTEXT_LOST) {
        status = PF_HANG_STATUS_CONTEXT_LOST;
    } else if (reset != PF_HANG_GL_NO_ERROR ||
               gl_error != PF_HANG_GL_NO_ERROR ||
               egl_error != PF_HANG_EGL_SUCCESS ||
               wait_status == PF_HANG_GL_WAIT_FAILED) {
        status = PF_HANG_STATUS_ERROR;
    } else if (wait_done) {
        status = PF_HANG_STATUS_OK;
    } else {
        status = PF_HANG_STATUS_ERROR;
        ran = false;
    }

    if (returned != NULL) {
        *returned = ran;
    }
    return status;
}

static const char *json_bool(bool value)
{
    return value ? "true" : "false";
}

int pf_hang_report_format(const struct pf_hang_report *report, char *out, size_t out_size)
{
    if (report == NULL || out == NULL || out_size == 0) {
        return -1;
    }

    return snprintf(
        out, out_size,
        "{\"hang\":{\"returned\":%s,\"submit_to_return_s\":%.6f,"
        "\"status\":\"%s\"},"
        "\"followup\":{\"dispatched\":%s,\"verified\":%s,"
        "\"expected\":[%u,%u,%u,%u],\"actual\":[%u,%u,%u,%u]}}\n",
        json_bool(report->hang_returned),
        report->submit_to_return_s,
        pf_hang_status_name(report->status),
        json_bool(report->followup_dispatched),
        json_bool(report->followup_verified),
        (unsigned)report->expected[0], (unsigned)report->expected[1],
        (unsigned)report->expected[2], (unsigned)report->expected[3],
        (unsigned)report->actual[0], (unsigned)report->actual[1],
        (unsigned)report->actual[2], (unsigned)report->actual[3]);
}