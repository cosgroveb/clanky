#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct GuestProcess {
    uint64_t context;
    int pid;
    int status;
    bool exited;
    struct GuestProcess *next;
} GuestProcess;

int GuestKernelBoot(const char *dataPath);
void GuestKernelRefreshDNS(void);
int GuestKernelLaunch(GuestProcess *process, const char *workingDirectory, const char *executable,
                      size_t argc, const char *argv, const char *environment, int writers[3]);
// Returns the count of remaining tagged tasks after reaping orphan zombies.
int GuestKernelSweep(GuestProcess *process, bool kill, bool *exited, int *status);
void GuestKernelForget(GuestProcess *process);

#ifdef CLANKY_GUEST_TESTING
void ish_guest_fail_allocation(int step);
void GuestKernelFailThreadStart(void);
unsigned GuestKernelTestTaskCount(void);
int GuestKernelTestBindRepository(const char *hostPath);
#endif
