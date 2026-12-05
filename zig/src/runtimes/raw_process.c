#include <errno.h>
#include <signal.h>
#include <stdlib.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

#ifdef __APPLE__
#include <libproc.h>
#endif

enum {
    HARNESS_RAW_ERROR_NONE = 0,
    HARNESS_RAW_ERROR_PERMISSION_DENIED = 1,
    HARNESS_RAW_ERROR_NO_PROCESS = 2,
    HARNESS_RAW_ERROR_OTHER = 3,
};

const int harness_raw_error_permission_denied = HARNESS_RAW_ERROR_PERMISSION_DENIED;

static int harness_raw_error_status(int error_number) {
    if (error_number == EPERM || error_number == EACCES) return HARNESS_RAW_ERROR_PERMISSION_DENIED;
    if (error_number == ESRCH) return HARNESS_RAW_ERROR_NO_PROCESS;
    return HARNESS_RAW_ERROR_OTHER;
}

int harness_raw_waitid(pid_t pid, int *exited, int *error_number) {
    siginfo_t info = {0};
    if (waitid(P_PID, pid, &info, WEXITED | WNOHANG | WNOWAIT) != 0) {
        *error_number = harness_raw_error_status(errno);
        return -1;
    }
    *exited = info.si_pid == pid;
    return 0;
}

int harness_raw_signal_group(pid_t pgid, int signal_number, int *error_number) {
    if (kill(-pgid, signal_number) != 0) {
        if (errno == ESRCH) return 1;
        *error_number = harness_raw_error_status(errno);
        return -1;
    }
    return 0;
}

int harness_raw_group_state(pid_t pgid, pid_t leader, int *error_number) {
#ifdef __APPLE__
    int capacity = 128;
    pid_t *pids = NULL;
    for (int attempt = 0; attempt < 8; ++attempt) {
        pid_t *next = realloc(pids, (size_t)capacity * sizeof(*pids));
        if (next == NULL) {
            free(pids);
            *error_number = HARNESS_RAW_ERROR_OTHER;
            return -1;
        }
        pids = next;
        int count = proc_listpgrppids(pgid, pids, capacity * (int)sizeof(*pids));
        if (count < 0) {
            *error_number = harness_raw_error_status(errno);
            free(pids);
            return -1;
        }
        if (count >= capacity) {
            capacity *= 2;
            continue;
        }
        int saw_leader = 0;
        int saw_other = 0;
        for (int i = 0; i < count; ++i) {
            if (pids[i] == 0) continue;
            if (pids[i] == leader) {
                if (saw_leader) {
                    *error_number = HARNESS_RAW_ERROR_OTHER;
                    free(pids);
                    return -1;
                }
                saw_leader = 1;
            } else saw_other = 1;
        }
        free(pids);
        if (leader != 0 && !saw_leader) {
            *error_number = HARNESS_RAW_ERROR_NO_PROCESS;
            return -1;
        }
        return saw_other ? 1 : 0;
    }
    free(pids);
    *error_number = HARNESS_RAW_ERROR_OTHER;
    return -1;
#elif defined(__linux__)
    if (leader != 0) return 2;
    if (kill(-pgid, 0) == 0) return 1;
    if (errno == ESRCH) return 0;
    *error_number = harness_raw_error_status(errno);
    return -1;
#else
    (void)pgid;
    (void)leader;
    *error_number = HARNESS_RAW_ERROR_OTHER;
    return -1;
#endif
}
