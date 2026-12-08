// Whether a process runs under a sandbox (Seatbelt), for AgnetaKit's ProcessFacts. libSystem's sandbox_check is
// variadic and not in the SDK's headers; calling it from Swift through a non-variadic signature isn't sound on every
// architecture, so it's called from C, with its real prototype.
#ifndef AGNETA_SANDBOX_H
#define AGNETA_SANDBOX_H
#include <sys/types.h>

/// 1: sandboxed; 0: not; -1: the kernel couldn't say (no such process, or not allowed to ask).
int agneta_process_sandboxed(pid_t pid);

#endif
