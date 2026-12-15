#import "GuestRunner.h"
#import "GuestKernel.h"
#import "GuestSnapshot.h"

#include <fcntl.h>
#include <poll.h>
#include <stdatomic.h>
#include <unistd.h>

static NSString *const GuestErrorDomain = @"Clanky.guest";
static NSString *const BashPath = @"/bin/bash";
static const NSTimeInterval DrainGrace = 0.25;
static const NSTimeInterval CleanupTimeout = 5;
static const NSUInteger ExecByteLimit = 128 * 1024;
static _Atomic uint64_t nextContext;

@interface GuestJob : NSObject {
@public
    atomic_bool cancelled;
}
#ifdef CLANKY_GUEST_TESTING
@property (copy, nonatomic) dispatch_block_t beforeLaunch;
@property (copy, nonatomic) dispatch_block_t afterRootExit;
#endif
@end
@implementation GuestJob
@end

typedef struct {
    int readFD;
    int writeFD;
    BOOL incomplete;
    BOOL truncated;
} GuestPipe;

static NSData *UTF8(NSString *value) {
    return [value dataUsingEncoding:NSUTF8StringEncoding];
}

static NSDictionary *Outcome(NSString *type, NSString *message) {
    return message ? @{@"type": type, @"message": message} : @{@"type": type};
}

static NSMutableDictionary *Result(NSDictionary *outcome) {
    return [@{@"stdout": @"", @"stderr": @"", @"outcome": outcome} mutableCopy];
}

static NSString *JSON(NSDictionary *object) {
    return [[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:object options:0 error:nil]
                                encoding:NSUTF8StringEncoding];
}

static NSArray *GuestDefaults(void) {
    static NSArray *environment;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        environment = @[
            @{@"name": @"HOME", @"value": @"/root"},
            @{@"name": @"PATH", @"value": @"/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"},
            @{@"name": @"LANG", @"value": @"C.UTF-8"},
            @{@"name": @"TERM", @"value": @"dumb"},
        ];
    });
    return environment;
}

static void AppendString(NSMutableData *buffer, NSData *string) {
    [buffer appendData:string];
    [buffer appendBytes:"" length:1];
}

static NSData *PackEnvironment(id input) {
    BOOL useDefaults = !input || input == NSNull.null;
    if (!useDefaults && ![input isKindOfClass:NSArray.class])
        return nil;
    NSArray *variables = useDefaults ? GuestDefaults() : input;
    NSMutableData *packed = [NSMutableData data];
    NSMutableSet *names = [NSMutableSet set];
    for (id entry in variables) {
        if (![entry isKindOfClass:NSDictionary.class])
            return nil;
        NSData *name = useDefaults ? UTF8(entry[@"name"]) : GuestDecodeBytes(entry[@"name"]);
        NSData *value = useDefaults ? UTF8(entry[@"value"]) : GuestDecodeBytes(entry[@"value"]);
        if (!GuestValidName(name) || !GuestNoNUL(value) || [names containsObject:name] ||
            name.length > ExecByteLimit || value.length > ExecByteLimit ||
            packed.length + name.length + value.length + 3 > ExecByteLimit)
            return nil;
        [names addObject:name];
        [packed appendData:name];
        [packed appendBytes:"=" length:1];
        AppendString(packed, value);
    }
    [packed appendBytes:"" length:1];
    return packed;
}

static void Close(int *descriptor) {
    if (*descriptor >= 0) {
        close(*descriptor);
        *descriptor = -1;
    }
}

static BOOL OpenPipe(GuestPipe *stream) {
    int ends[2];
    if (pipe(ends) < 0)
        return NO;
    stream->readFD = ends[0];
    stream->writeFD = ends[1];
    return fcntl(ends[0], F_SETFL, O_NONBLOCK) >= 0 &&
           fcntl(ends[0], F_SETFD, FD_CLOEXEC) >= 0 &&
           fcntl(ends[1], F_SETFD, FD_CLOEXEC) >= 0 &&
           fcntl(ends[1], F_SETNOSIGPIPE, 1) >= 0;
}

static void Drain(GuestPipe *stream, NSMutableData *buffer, NSUInteger limit) {
    uint8_t bytes[8192];
    for (int reads = 0; reads < 8; reads++) {
        ssize_t count = read(stream->readFD, bytes, sizeof(bytes));
        if (count > 0) {
            NSUInteger retained = MIN((NSUInteger)count, limit - buffer.length);
            [buffer appendBytes:bytes length:retained];
            stream->truncated |= retained != (NSUInteger)count;
        } else if (count == 0) {
            Close(&stream->readFD);
            break;
        } else if (errno == EAGAIN || errno == EWOULDBLOCK) {
            break;
        } else if (errno != EINTR) {
            stream->incomplete = YES;
            Close(&stream->readFD);
            break;
        }
    }
}

static NSTimeInterval MonotonicSeconds(void) {
    return (NSTimeInterval)clock_gettime_nsec_np(CLOCK_MONOTONIC) / NSEC_PER_SEC;
}

static BOOL ReadersOpen(GuestPipe pipes[3]) {
    return pipes[0].readFD >= 0 || pipes[1].readFD >= 0 || pipes[2].readFD >= 0;
}

static void CloseReaders(GuestPipe pipes[3]) {
    for (int i = 0; i < 3; i++) {
        pipes[i].incomplete |= pipes[i].readFD >= 0;
        Close(&pipes[i].readFD);
    }
}

static void ReapInBackground(GuestProcess process) {
    // The foreground has unregistered its exit record. This sweep owns only the tag.
    GuestProcess orphan = {.context = process.context};
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        GuestProcess pending = orphan;
        bool exited;
        int status;
        NSTimeInterval deadline = MonotonicSeconds() + 30;
        while (MonotonicSeconds() < deadline && GuestKernelSweep(&pending, true, &exited, &status))
            usleep(200 * 1000);
    });
}

static NSDictionary *Run(GuestJob *job, NSString *executable, NSArray<NSData *> *arguments,
                         NSData *directory, NSData *environment, NSTimeInterval maximumTime) {
#ifdef CLANKY_GUEST_TESTING
    if (job.beforeLaunch)
        job.beforeLaunch();
#endif
    if (atomic_load(&job->cancelled))
        return Result(Outcome(@"cancelled", nil));

    NSMutableData *argv = [NSMutableData data];
    AppendString(argv, UTF8(executable));
    for (NSData *arg in arguments) {
        if (arg.length > ExecByteLimit || argv.length + arg.length + 2 > ExecByteLimit)
            return Result(Outcome(@"error", @"Guest command exceeds the launch limit."));
        AppendString(argv, arg);
    }
    [argv appendBytes:"" length:1];

    GuestPipe pipes[3] = {};
    for (int i = 0; i < 3; i++)
        pipes[i].readFD = pipes[i].writeFD = -1;
    int writers[3] = {-1, -1, -1};
    int launch = 0;
    for (int i = 0; i < 3; i++) {
        if (!OpenPipe(&pipes[i])) {
            launch = -errno;
            break;
        }
    }
    GuestProcess process = {.context = atomic_fetch_add(&nextContext, 1) + 1};
    if (launch == 0 && !atomic_load(&job->cancelled)) {
        for (int i = 0; i < 3; i++) {
            writers[i] = pipes[i].writeFD;
            pipes[i].writeFD = -1;
        }
        launch = GuestKernelLaunch(&process, directory.bytes, executable.UTF8String,
                                   arguments.count + 1, argv.bytes, environment.bytes, writers);
    }
    for (int i = 0; i < 3; i++) {
        Close(&pipes[i].writeFD);
        Close(&writers[i]);
    }
    if (launch < 0 || !process.pid) {
        CloseReaders(pipes);
        if (atomic_load(&job->cancelled))
            return Result(Outcome(@"cancelled", nil));
        return Result(Outcome(@"error", [NSString stringWithFormat:@"Guest launch failed (%d).", launch]));
    }

    NSMutableData *buffers[3] = {[NSMutableData data], [NSMutableData data], [NSMutableData data]};
    NSUInteger limits[3] = {GuestOutputLimit, GuestOutputLimit, GuestSnapshotLimit};
    NSTimeInterval began = MonotonicSeconds(), closing = 0;
    BOOL timedOut = NO, wasCancelled = NO, cleanupFailed = NO;
    bool exited = false;
    int status = 0;
    for (;;) {
        NSTimeInterval now = MonotonicSeconds();
        wasCancelled |= !exited && atomic_load(&job->cancelled);
        timedOut |= maximumTime > 0 && now - began >= maximumTime && !exited;
        BOOL killTasks = wasCancelled || timedOut || (closing && now - closing >= DrainGrace);
        bool wasExited = exited;
        int live = GuestKernelSweep(&process, killTasks, &exited, &status);
#ifdef CLANKY_GUEST_TESTING
        if (exited && !wasExited && job.afterRootExit)
            job.afterRootExit();
#else
        (void)wasExited;
#endif
        if (!closing && (exited || killTasks))
            closing = now;
        if (!live && !ReadersOpen(pipes))
            break;
        if (closing && now - closing >= DrainGrace)
            CloseReaders(pipes);
        if (!live && !ReadersOpen(pipes))
            break;
        if (closing && now - closing >= CleanupTimeout) {
            cleanupFailed = live != 0;
            break;
        }

        struct pollfd pollFDs[3];
        for (int i = 0; i < 3; i++)
            pollFDs[i] = (struct pollfd){.fd = pipes[i].readFD, .events = POLLIN};
        int ready = poll(pollFDs, 3, 20);
        if (ready > 0) {
            for (int i = 0; i < 3; i++) {
                if (pollFDs[i].revents)
                    Drain(&pipes[i], buffers[i], limits[i]);
            }
        } else if (ready < 0 && errno != EINTR) {
            CloseReaders(pipes);
        }
    }

    CloseReaders(pipes);
    GuestKernelForget(&process);
    if (cleanupFailed)
        ReapInBackground(process);

    BOOL cancelled = atomic_load(&job->cancelled);
    NSDictionary *outcome;
    if (cleanupFailed)
        outcome = Outcome(cancelled ? @"cancelled" : timedOut ? @"timeout" : @"error",
                          @"Guest process cleanup did not finish before the deadline.");
    else if (cancelled)
        outcome = Outcome(@"cancelled", nil);
    else if (timedOut)
        outcome = Outcome(@"timeout", @"Guest command timed out.");
    else if (!exited)
        outcome = Outcome(@"error", @"Guest exit status is unavailable.");
    else
        outcome = @{@"type": @"exit", @"exit_code": @((status & 127) ? 128 + (status & 127) : status >> 8)};

    for (int i = 0; i < 2; i++) {
        if (pipes[i].truncated)
            [buffers[i] appendData:UTF8(@"\n[guest output truncated]\n")];
        if (pipes[i].incomplete)
            [buffers[i] appendData:UTF8(@"\n[guest output did not drain]\n")];
    }
    NSMutableDictionary *result = Result(outcome);
    result[@"stdout"] = [buffers[0] base64EncodedStringWithOptions:0];
    result[@"stderr"] = [buffers[1] base64EncodedStringWithOptions:0];
    if ([outcome[@"type"] isEqual:@"exit"] && !pipes[2].truncated && !pipes[2].incomplete)
        result[@"state"] = GuestDecodeSnapshot(buffers[2]);
    return result;
}

static NSDictionary *RunBash(GuestJob *job, NSData *command, NSData *directory, NSData *environment,
                             NSTimeInterval timeout) {
    if (command.length > ExecByteLimit)
        return Result(Outcome(@"error", @"Guest command exceeds the launch limit."));
    return Run(job, BashPath, @[UTF8(@"--noprofile"), UTF8(@"--norc"), UTF8(@"-c"), GuestBashProgram(command)],
               directory, environment, timeout);
}

@implementation GuestRunner {
    NSMutableDictionary<NSNumber *, GuestJob *> *_jobs;
    dispatch_queue_t _setupQueue;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _jobs = [NSMutableDictionary dictionary];
        _setupQueue = dispatch_queue_create("Clanky.guest.setup", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (int)bootWithRootPath:(NSString *)rootPath {
    NSString *path = [[rootPath stringByAppendingPathComponent:@"data"] stringByResolvingSymlinksInPath];
    return GuestKernelBoot(path.fileSystemRepresentation);
}

- (void)prepareAllowingInstallation:(BOOL)allowInstallation completion:(GuestSetupHandler)completion {
    dispatch_async(_setupQueue, ^{
        GuestJob *job = [GuestJob new];
        NSData *environment = PackEnvironment(nil);
        NSDictionary *result = RunBash(job, UTF8(@":"), nil, environment, 10);
        // ENOENT on exec is the Alpine rootfs without Bash.
        if (allowInstallation && [result[@"outcome"][@"message"] isEqual:@"Guest launch failed (-2)."]) {
            GuestKernelRefreshDNS();
            NSDictionary *install = Run(job, @"/sbin/apk", @[UTF8(@"add"), UTF8(@"bash")],
                                        nil, environment, 90);
            if ([install[@"outcome"][@"exit_code"] isEqual:@0])
                result = RunBash(job, UTF8(@":"), nil, environment, 10);
            else
                result = Result(Outcome(@"error", @"Alpine could not install Bash. Check the guest mirror and retry."));
        }
        NSDictionary *state = result[@"state"];
        if (state && [result[@"outcome"][@"exit_code"] isEqual:@0]) {
            completion(JSON(state), nil);
        } else {
            NSString *message = result[@"outcome"][@"message"] ?: @"Bash could not return its initial state.";
            completion(nil, [NSError errorWithDomain:GuestErrorDomain code:1
                                             userInfo:@{NSLocalizedDescriptionKey: message}]);
        }
    });
}

- (void)scheduleCommand:(int64_t)commandID execution:(NSDictionary *(^)(GuestJob *))execution
             completion:(GuestResultHandler)completion {
    GuestJob *job = [GuestJob new];
    NSNumber *key = @(commandID);
    BOOL duplicate;
    @synchronized (_jobs) {
        duplicate = _jobs[key] != nil;
        if (!duplicate)
            _jobs[key] = job;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (duplicate) {
            completion(commandID, JSON(Result(Outcome(@"error", @"Guest command ID is already active."))));
            return;
        }

        NSDictionary *result = execution(job);
        @synchronized (_jobs) {
            if (atomic_load(&job->cancelled)) {
                NSMutableDictionary *cancelledResult = [result mutableCopy];
                cancelledResult[@"state"] = nil;
                NSString *message = result[@"outcome"][@"message"];
                cancelledResult[@"outcome"] = Outcome(@"cancelled", message);
                result = cancelledResult;
            }
            [_jobs removeObjectForKey:key];
        }
        completion(commandID, JSON(result));
    });
}

- (void)launchCommand:(int64_t)commandID requestJSON:(NSString *)requestJSON
           completion:(GuestResultHandler)completion {
    [self scheduleCommand:commandID execution:^NSDictionary *(GuestJob *job) {
        id object = [NSJSONSerialization JSONObjectWithData:UTF8(requestJSON) options:0 error:nil];
        NSDictionary *request = [object isKindOfClass:NSDictionary.class] ? object : nil;
        NSData *command = GuestDecodeBytes(request[@"command"]);
        id cwdField = request[@"directory"];
        NSData *directory = (!cwdField || cwdField == NSNull.null) ? NSData.data : GuestDecodeBytes(cwdField);
        NSData *environment = PackEnvironment(request[@"environment"]);
        if (atomic_load(&job->cancelled)) {
            return Result(Outcome(@"cancelled", nil));
        } else if (!GuestNoNUL(command) || !GuestNoNUL(directory) ||
                   (directory.length && *(const char *)directory.bytes != '/') ||
                   directory.length >= 4096 || !environment) {
            return Result(Outcome(@"error", @"Invalid or oversized guest launch request."));
        }
        NSMutableData *cwd = nil;
        if (directory.length) {
            cwd = [NSMutableData data];
            AppendString(cwd, directory);
        }
        return RunBash(job, command, cwd, environment, 0);
    } completion:completion];
}

#ifdef CLANKY_GUEST_TESTING
- (void)launchBusyBoxFixture:(int64_t)commandID script:(NSString *)script timeout:(NSTimeInterval)timeout
                 beforeLaunch:(dispatch_block_t)beforeLaunch afterRootExit:(dispatch_block_t)afterRootExit
                   completion:(GuestResultHandler)completion {
    [self scheduleCommand:commandID execution:^NSDictionary *(GuestJob *job) {
        job.beforeLaunch = beforeLaunch;
        job.afterRootExit = afterRootExit;
        return Run(job, @"/bin/busybox", @[UTF8(@"sh"), UTF8(@"-c"), UTF8(script)], nil,
                   PackEnvironment(nil), timeout);
    } completion:completion];
}
#endif

- (void)cancelCommand:(int64_t)commandID {
    @synchronized (_jobs) {
        GuestJob *job = _jobs[@(commandID)];
        if (job)
            atomic_store(&job->cancelled, true);
    }
}

@end
