#include "agneta_sandbox.h"
#include <errno.h>

// libsandbox's, in libSystem: non-zero for a sandboxed process when asked about no operation (SANDBOX_FILTER_NONE).
extern int sandbox_check(pid_t pid, const char *operation, int type, ...);
#define AGNETA_SANDBOX_FILTER_NONE 0

int agneta_process_sandboxed(pid_t pid) {
    errno = 0;
    int answer = sandbox_check(pid, 0, AGNETA_SANDBOX_FILTER_NONE);
    if (answer < 0 || (answer == 0 && errno == ESRCH)) return -1;
    return answer != 0 ? 1 : 0;
}
