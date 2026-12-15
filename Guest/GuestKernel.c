// Adapted for Clanky from OpenMinis 1a71df0 on 2026-12-14. See Guest/README.md.
// SPDX-License-Identifier: GPL-3.0-only

#include "GuestKernel.h"

#include <arpa/inet.h>
#include <limits.h>
#include <pthread.h>
#include <resolv.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "ish/kernel/calls.h"
#include "ish/kernel/init.h"
#include "ish/kernel/signal.h"
#include "ish/kernel/task.h"
#define ISH_INTERNAL 1
#include "ish/fs/dev.h"
#include "ish/fs/devices.h"
#include "ish/fs/path.h"
#include "ish/fs/fake.h"
#include "ish/fs/fd.h"
#include "ish/fs/real.h"

void ish_guest_discard_unstarted(struct task *task);
void ish_guest_reap_zombie(struct task *parent, struct task *task);
int GuestInstallSignalHandlers(void);

static pthread_mutex_t bootLock = PTHREAD_MUTEX_INITIALIZER;
static _Atomic(struct task *) initTask;
// Access the list and exit records with pids_lock held.
static GuestProcess *active;

#ifdef CLANKY_GUEST_TESTING
static atomic_bool failThreadStart;
void GuestKernelFailThreadStart(void) {
    atomic_store(&failThreadStart, true);
}
unsigned GuestKernelTestTaskCount(void) {
    unsigned count = 0;
    lock(&pids_lock);
    for (int pid = 2; pid <= MAX_PID; pid++) {
        struct pid *entry = pid_get(pid);
        count += entry && (entry->task || entry->embedded_reserved);
    }
    unlock(&pids_lock);
    return count;
}
int GuestKernelTestBindRepository(const char *hostPath) {
    struct task *previous = current;
    current = atomic_load(&initTask);
    int result = generic_mkdirat(AT_PWD, "/tmp/test-apk", 0755);
    if (result >= 0)
        result = fakefs_bind_mount("/tmp/test-apk", hostPath, true);
    current = previous;
    return result;
}
#endif

static void GuestProcessExited(struct task *task, __attribute__((unused)) int status) {
    struct tgroup *group = task->group;
    struct task *leader = group->leader;
    for (GuestProcess *process = active; process; process = process->next) {
        if (group->fs_context == process->context && leader->pid == process->pid) {
            process->status = group->doing_group_exit ? group->group_exit_code : leader->exit_code;
            process->exited = true;
            return;
        }
    }
}

static void ConfigureDNS(void) {
    struct __res_state resolver = {};
    if (res_ninit(&resolver) != 0)
        return;
    union res_sockaddr_union servers[8];
    int count = res_getservers(&resolver, servers, 8);
    char config[8 * (INET6_ADDRSTRLEN + 14)] = {};
    size_t length = 0;
    for (int i = 0; i < count; i++) {
        char address[INET6_ADDRSTRLEN];
        int family = servers[i].sin.sin_family;
        const void *bytes = family == AF_INET ? (void *)&servers[i].sin.sin_addr :
                            family == AF_INET6 ? (void *)&servers[i].sin6.sin6_addr : NULL;
        if (bytes && inet_ntop(family, bytes, address, sizeof(address)))
            length += snprintf(config + length, sizeof(config) - length, "nameserver %s\n", address);
    }
    res_nclose(&resolver);
    if (length) {
        struct fd *fd = generic_open("/etc/resolv.conf", O_WRONLY_ | O_CREAT_ | O_TRUNC_, 0644);
        if (!IS_ERR(fd)) {
            fd->ops->write(fd, config, length);
            fd_close(fd);
        }
    }
}

void GuestKernelRefreshDNS(void) {
    struct task *init = atomic_load(&initTask);
    if (init) {
        struct task *previous = current;
        current = init;
        ConfigureDNS();
        current = previous;
    }
}

int GuestKernelBoot(const char *dataPath) {
    static int bootResult;
    static char installedPath[PATH_MAX];
    char canonical[PATH_MAX];
    if (!realpath(dataPath, canonical))
        return errno_map();
    dataPath = canonical;
    pthread_mutex_lock(&bootLock);
    if (installedPath[0]) {
        int result = strcmp(installedPath, dataPath) == 0 ? bootResult : _EBUSY;
        pthread_mutex_unlock(&bootLock);
        return result;
    }
    if (strlcpy(installedPath, dataPath, sizeof(installedPath)) >= sizeof(installedPath)) {
        installedPath[0] = '\0';
        pthread_mutex_unlock(&bootLock);
        return _ENAMETOOLONG;
    }
    struct task *previous = current;
    int result = mount_root(&fakefs, dataPath);
    if (result < 0) {
        installedPath[0] = '\0';
        goto done;
    }
    fakefs_set_rootfs_data_path(dataPath);
    result = become_first_process();
    if (result < 0)
        goto done;
    result = GuestInstallSignalHandlers();
    if (result < 0)
        goto done;

    generic_mkdirat(AT_PWD, "/dev", 0755);
    generic_mkdirat(AT_PWD, "/dev/pts", 0755);
    generic_mknodat(AT_PWD, "/dev/null", S_IFCHR | 0666, dev_make(MEM_MAJOR, DEV_NULL_MINOR));
    generic_mknodat(AT_PWD, "/dev/zero", S_IFCHR | 0666, dev_make(MEM_MAJOR, DEV_ZERO_MINOR));
    generic_mknodat(AT_PWD, "/dev/full", S_IFCHR | 0666, dev_make(MEM_MAJOR, DEV_FULL_MINOR));
    generic_mknodat(AT_PWD, "/dev/random", S_IFCHR | 0666, dev_make(MEM_MAJOR, DEV_RANDOM_MINOR));
    generic_mknodat(AT_PWD, "/dev/urandom", S_IFCHR | 0666, dev_make(MEM_MAJOR, DEV_URANDOM_MINOR));
    result = do_mount(&procfs, "proc", "/proc", "", 0);
    if (result < 0)
        goto done;
    result = do_mount(&devptsfs, "devpts", "/dev/pts", "", 0);
    if (result < 0)
        goto done;

    ConfigureDNS();
    exit_hook = GuestProcessExited;
    atomic_store(&initTask, current);
done:
    current = previous;
    bootResult = result;
    pthread_mutex_unlock(&bootLock);
    return result;
}

static int InstallWriter(int *writer) {
    struct stat info;
    if (fstat(*writer, &info) < 0)
        return _EIO;
    struct fd *fd = adhoc_fd_create(&realfs_fdops);
    if (!fd)
        return _ENOMEM;
    fd->real_fd = *writer;
    fd->flags = O_WRONLY_;
    fd->stat.mode = info.st_mode;
    fd->stat.inode = info.st_ino;
    *writer = -1;
    return f_install(fd, 0);
}

int GuestKernelLaunch(GuestProcess *process, const char *directory, const char *executable,
                      size_t argc, const char *argv, const char *environment, int writers[3]) {
    if (!atomic_load(&initTask))
        return _ENODEV;

    // Validate the working directory in the guest before Bash startup.
    struct task *previous = current;
    current = atomic_load(&initTask);
    struct fd *cwd = generic_open(directory ?: "/", O_RDONLY_ | O_DIRECTORY_ | O_NONBLOCK_, 0);
    current = previous;
    if (IS_ERR(cwd))
        return PTR_ERR(cwd);

    int result = become_new_init_child();
    if (result < 0) {
        fd_close(cwd);
        return result;
    }
    struct task *task = current;
    lock(&pids_lock);
    task->group->fs_context = process->context;
    task->embedded_context = process->context;
    unlock(&pids_lock);
    fs_chdir(task->fs, cwd);

    struct fd *input = generic_open("/dev/null", O_RDONLY_, 0);
    result = IS_ERR(input) ? PTR_ERR(input) : f_install(input, 0);
    for (int i = 0; i < 3 && result >= 0; i++)
        result = InstallWriter(&writers[i]);
    if (result >= 0)
        result = do_execve(executable, argc, argv, environment);
    if (result >= 0) {
        process->pid = task->pid;
        lock(&pids_lock);
        process->next = active;
        active = process;
        unlock(&pids_lock);
#ifdef CLANKY_GUEST_TESTING
        result = atomic_exchange(&failThreadStart, false) ? _EAGAIN : task_start(task);
#else
        result = task_start(task);
#endif
        if (result < 0)
            GuestKernelForget(process);
    }
    current = previous;
    if (result < 0)
        ish_guest_discard_unstarted(task);
    return result;
}

int GuestKernelSweep(GuestProcess *process, bool killTasks, bool *exited, int *status) {
    lock(&pids_lock);
    *exited = process->exited;
    *status = process->status;
    int live = 0;
    struct task *parent = atomic_load(&initTask);
    for (int pid = 2; pid <= MAX_PID; pid++) {
        struct task *task = pid_get_task_zombie(pid);
        if (!task || task->embedded_context != process->context)
            continue;
        if (task->zombie && task->parent == parent) {
            // Hold pids_lock across the scoped selection and reap.
            ish_guest_reap_zombie(parent, task);
        } else {
            live++;
            if (killTasks && !task->zombie && task->embedded_thread_started)
                send_signal(task, SIGKILL_, (struct siginfo_) {.code = SI_KERNEL_});
        }
    }
    unlock(&pids_lock);
    return live;
}

void GuestKernelForget(GuestProcess *process) {
    lock(&pids_lock);
    GuestProcess **entry = &active;
    while (*entry && *entry != process)
        entry = &(*entry)->next;
    if (*entry)
        *entry = process->next;
    unlock(&pids_lock);
}
