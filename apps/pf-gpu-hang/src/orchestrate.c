#define _POSIX_C_SOURCE 200809L

#include "orchestrate.h"

#include <errno.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define WIRE_MAGIC 0x50464748u /* "PFGH" */

/* Fixed-size record written once by the child; no padding-dependent fields. */
struct wire_result {
    uint32_t magic;
    uint32_t setup_ok;
    uint32_t status;
    uint32_t returned;
    double submit_to_return_s;
};

static double now_seconds(void)
{
    struct timespec now;

    clock_gettime(CLOCK_MONOTONIC, &now);
    return (double)now.tv_sec + (double)now.tv_nsec / 1e9;
}

static void child_main(const struct pf_hang_ops *ops, int write_fd)
{
    struct pf_hang_child_result result;
    struct wire_result wire;
    const char *cursor = (const char *)&wire;
    size_t left = sizeof wire;

    memset(&result, 0, sizeof result);
    result.status = PF_HANG_STATUS_ERROR;
    if (!ops->run_hang(ops->ctx, &result)) {
        result.setup_ok = false;
    }
    memset(&wire, 0, sizeof wire);
    wire.magic = WIRE_MAGIC;
    wire.setup_ok = result.setup_ok ? 1u : 0u;
    wire.status = (uint32_t)result.status;
    wire.returned = result.returned ? 1u : 0u;
    wire.submit_to_return_s = result.submit_to_return_s;
    while (left > 0) {
        ssize_t written = write(write_fd, cursor, left);

        if (written < 0 && errno == EINTR) {
            continue;
        }
        if (written <= 0) {
            _exit(2);
        }
        cursor += written;
        left -= (size_t)written;
    }
    close(write_fd);
    _exit(0);
}

/*
 * Reads the child's record until complete, EOF or the deadline.
 * Returns true only for a complete, well-formed record.
 */
static bool read_result(int read_fd, double deadline, struct wire_result *wire,
                        bool *timed_out)
{
    char *cursor = (char *)wire;
    size_t have = 0;

    while (have < sizeof *wire) {
        struct pollfd pfd = {read_fd, POLLIN, 0};
        double remaining = deadline - now_seconds();
        int ready;
        ssize_t got;

        if (remaining <= 0.0) {
            *timed_out = true;
            return false;
        }
        ready = poll(&pfd, 1, (int)(remaining * 1000.0) + 1);
        if (ready < 0 && errno == EINTR) {
            continue;
        }
        if (ready < 0) {
            return false;
        }
        if (ready == 0) {
            continue;
        }
        got = read(read_fd, cursor + have, sizeof *wire - have);
        if (got < 0 && errno == EINTR) {
            continue;
        }
        if (got <= 0) {
            return false; /* EOF before a full record: child died/exited */
        }
        have += (size_t)got;
    }
    return wire->magic == WIRE_MAGIC &&
           wire->status <= (uint32_t)PF_HANG_STATUS_ERROR;
}

int pf_hang_orchestrate(const struct pf_hang_ops *ops,
                        struct pf_hang_report *report,
                        unsigned int timeout_s)
{
    struct wire_result wire;
    bool timed_out = false;
    bool have_result;
    int pipe_fds[2];
    int wait_status = 0;
    pid_t child;
    double deadline;
    int rc;

    report->status = PF_HANG_STATUS_ERROR;
    report->hang_returned = false;
    report->submit_to_return_s = 0.0;

    if (pipe(pipe_fds) != 0) {
        fprintf(stderr, "pf-gpu-hang: pipe failed: %s\n", strerror(errno));
        return 1;
    }
    fflush(stdout);
    fflush(stderr);
    child = fork();
    if (child < 0) {
        fprintf(stderr, "pf-gpu-hang: fork failed: %s\n", strerror(errno));
        close(pipe_fds[0]);
        close(pipe_fds[1]);
        return 1;
    }
    if (child == 0) {
        close(pipe_fds[0]);
        child_main(ops, pipe_fds[1]); /* never returns */
    }
    close(pipe_fds[1]);

    deadline = now_seconds() + (double)timeout_s;
    memset(&wire, 0, sizeof wire);
    have_result = read_result(pipe_fds[0], deadline, &wire, &timed_out);
    close(pipe_fds[0]);

    if (timed_out) {
        fprintf(stderr, "pf-gpu-hang: hang child exceeded %u s, killing it\n",
                timeout_s);
        kill(child, SIGKILL);
    }
    while (waitpid(child, &wait_status, 0) < 0 && errno == EINTR) {
    }
    if (!have_result) {
        if (WIFSIGNALED(wait_status) && !timed_out) {
            fprintf(stderr, "pf-gpu-hang: hang child died on signal %d\n",
                    WTERMSIG(wait_status));
        } else if (!timed_out) {
            fprintf(stderr, "pf-gpu-hang: hang child exited %d without a result\n",
                    WIFEXITED(wait_status) ? WEXITSTATUS(wait_status) : -1);
        }
        /* Error status, never ok; still run the follow-up in this process to
         * record the device state, but the sequence did not complete. */
        rc = 1;
    } else if (!wire.setup_ok) {
        return 1; /* setup failure: no hang ran, no follow-up */
    } else {
        report->status = (enum pf_hang_status)wire.status;
        report->hang_returned = wire.returned != 0;
        report->submit_to_return_s = wire.submit_to_return_s;
        rc = 0;
    }

    if (!ops->run_followup(ops->ctx, report)) {
        return 1;
    }
    return rc;
}
