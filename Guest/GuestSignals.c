// Adapted for Clanky from OpenMinis 1a71df0 on 2026-12-14. See Guest/README.md.
// SPDX-License-Identifier: GPL-3.0-only

#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <sys/ucontext.h>

#include "ish/cpu-offsets.h"

extern __thread volatile sig_atomic_t in_jit;
extern __thread volatile uint64_t jit_saved_pc;
extern __thread volatile uint64_t jit_last_host_fault;
extern __thread volatile uint64_t jit_last_x7;
extern __thread volatile uint64_t jit_last_x10;
extern __thread volatile int jit_crash_count;
extern void jit_crash_trampoline(void);
extern bool jit_crash_sync(void *context) __attribute__((weak_import));

static struct sigaction previousSegv;
static struct sigaction previousBus;

static void GuestFault(int signalNumber, siginfo_t *info, void *context) {
    if (!pthread_main_np() && in_jit && info->si_code > 0) {
        ucontext_t *uc = context;
        uint64_t cpu = uc->uc_mcontext->__ss.__x[1];
        uint64_t sp = *(uint64_t *)(cpu + LOCAL_jit_exit_sp);
        uint64_t stackTop = (uint64_t)pthread_get_stackaddr_np(pthread_self());
        if (sp > uc->uc_mcontext->__ss.__sp && sp <= stackTop && !(sp & 15)) {
            if (jit_crash_sync)
                jit_crash_sync(context);
            uint64_t x7 = uc->uc_mcontext->__ss.__x[7];
            uint64_t x10 = uc->uc_mcontext->__ss.__x[10];
            jit_last_host_fault = (uintptr_t)info->si_addr;
            jit_last_x7 = x7;
            jit_last_x10 = x10;
            jit_crash_count++;
            *(uint64_t *)(cpu + CPU_segfault_addr) = (x7 - x10) & 0xffffffffffffULL;
            *(bool *)(cpu + CPU_segfault_was_write) = (uc->uc_mcontext->__es.__esr & 0x40) != 0;
            *(uint64_t *)(cpu + CPU_pc) = jit_saved_pc;
            uc->uc_mcontext->__ss.__sp = sp;
            uc->uc_mcontext->__ss.__pc = (uintptr_t)jit_crash_trampoline;
            return;
        }
    }

    const struct sigaction *previous = signalNumber == SIGBUS ? &previousBus : &previousSegv;
    if (previous->sa_handler == SIG_IGN && info->si_code <= 0)
        return;
    if (previous->sa_handler == SIG_DFL || previous->sa_handler == SIG_IGN) {
        signal(signalNumber, SIG_DFL);
        if (info->si_code <= 0)
            raise(signalNumber);
    } else if (previous->sa_flags & SA_SIGINFO) {
        previous->sa_sigaction(signalNumber, info, context);
    } else {
        previous->sa_handler(signalNumber);
    }
}

int GuestInstallSignalHandlers(void) {
    // SA_ONSTACK uses the calling thread's existing alternate stack.
    if (sigaction(SIGSEGV, NULL, &previousSegv) < 0 ||
        sigaction(SIGBUS, NULL, &previousBus) < 0)
        return -1;
    struct sigaction action = previousSegv;
    action.sa_sigaction = GuestFault;
    action.sa_flags = SA_SIGINFO | SA_ONSTACK | (previousSegv.sa_flags & SA_RESTART);
    if (sigaction(SIGSEGV, &action, NULL) < 0)
        return -1;
    action = previousBus;
    action.sa_sigaction = GuestFault;
    action.sa_flags = SA_SIGINFO | SA_ONSTACK | (previousBus.sa_flags & SA_RESTART);
    if (sigaction(SIGBUS, &action, NULL) < 0) {
        sigaction(SIGSEGV, &previousSegv, NULL);
        return -1;
    }
    return 0;
}
