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