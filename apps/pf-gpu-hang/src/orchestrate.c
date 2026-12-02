#include "orchestrate.h"

/* RED STUB: the pre-fix behaviour, hang and follow-up in one process. */
int pf_hang_orchestrate(const struct pf_hang_ops *ops,
                        struct pf_hang_report *report,
                        unsigned int timeout_s)
{
    struct pf_hang_child_result result = {false, PF_HANG_STATUS_ERROR, false, 0.0};

    (void)timeout_s;
    if (!ops->run_hang(ops->ctx, &result) || !result.setup_ok) {
        report->status = PF_HANG_STATUS_ERROR;
        return 1;
    }
    report->status = result.status;
    report->hang_returned = result.returned;
    report->submit_to_return_s = result.submit_to_return_s;
    return ops->run_followup(ops->ctx, report) ? 0 : 1;
}
