#ifndef PF_GPU_HANG_ORCHESTRATE_H
#define PF_GPU_HANG_ORCHESTRATE_H

#include <stdbool.h>

#include "report.h"

/*
 * Result of the hang phase as classified by whoever ran it. It crosses the
 * parent/child boundary as one fixed-size record over a pipe.
 */
struct pf_hang_child_result {
    bool setup_ok;             /* false: the hang could not be submitted */
    enum pf_hang_status status;
    bool returned;
    double submit_to_return_s;
};

struct pf_hang_ops {
    void *ctx;
    /*
     * Hang phase. Runs in a forked child; the parent has not touched
     * EGL/the GPU before the fork. Returns false on setup failure.
     */
    bool (*run_hang)(void *ctx, struct pf_hang_child_result *out);
    /*
     * Follow-up phase. Runs in the parent after the child has reported, so
     * it must perform its own fresh EGL display/context initialisation.
     * Returns false when the follow-up could not be read back.
     */
    bool (*run_followup)(void *ctx, struct pf_hang_report *report);
};

/*
 * Runs the hang in a child, collects its classified result over a pipe,
 * then runs the follow-up in this process. A child that is killed, exits
 * without a complete result, or exceeds timeout_s seconds is reported as
 * PF_HANG_STATUS_ERROR with hang.returned=false, never as ok.
 * Returns 0 when the hang and follow-up both ran to a result, else 1.
 * Fills report->hang_returned, status, submit_to_return_s and the
 * follow-up fields; the caller pre-fills report->expected.
 */
int pf_hang_orchestrate(const struct pf_hang_ops *ops,
                        struct pf_hang_report *report,
                        unsigned int timeout_s);

#endif /* PF_GPU_HANG_ORCHESTRATE_H */
