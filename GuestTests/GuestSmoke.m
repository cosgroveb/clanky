#import <Foundation/Foundation.h>
#include <signal.h>

#import "GuestKernel.h"
#import "GuestRunner.h"
#import "GuestRootfs.h"
#import "GuestSnapshot.h"

@interface GuestRunner (Fixture)
- (void)launchBusyBoxFixture:(int64_t)commandID script:(NSString *)script timeout:(NSTimeInterval)timeout
                 beforeLaunch:(dispatch_block_t)beforeLaunch afterRootExit:(dispatch_block_t)afterRootExit
                   completion:(GuestResultHandler)completion;
@end

static volatile sig_atomic_t previousHandlerCalled;
static void PreviousHandler(int signalNumber, siginfo_t *info, void *context) {
    previousHandlerCalled = signalNumber == SIGBUS && info != NULL && context != NULL;
}

static void Check(BOOL condition, NSString *message) {
    if (!condition) {
        fprintf(stderr, "FAIL: %s\n", message.UTF8String);
        exit(1);
    }
}

static NSData *Bytes(NSString *value) {
    return [value dataUsingEncoding:NSUTF8StringEncoding];
}

static NSString *Base64(NSString *value) {
    return [Bytes(value) base64EncodedStringWithOptions:0];
}

static NSString *Text(NSDictionary *result, NSString *stream) {
    return [[NSString alloc] initWithData:GuestDecodeBytes(result[stream]) encoding:NSUTF8StringEncoding];
}

@interface Job : NSObject
@property (nonatomic) dispatch_semaphore_t finished;
@property (nonatomic) NSDictionary *result;
@end
@implementation Job
@end

static int64_t nextID = 0;

static GuestResultHandler Handler(Job *job, int64_t commandID) {
    job.finished = dispatch_semaphore_create(0);
    return ^(int64_t replyID, NSString *reply) {
        Check(replyID == commandID, @"command ID");
        Check(!job.result, @"single completion");
        job.result = [NSJSONSerialization JSONObjectWithData:Bytes(reply) options:0 error:nil];
        dispatch_semaphore_signal(job.finished);
    };
}

static NSDictionary *Result(Job *job) {
    Check(dispatch_semaphore_wait(job.finished, dispatch_time(DISPATCH_TIME_NOW, 12 * NSEC_PER_SEC)) == 0,
          @"command completed");
    Check(job.result != nil, @"valid result JSON");
    return job.result;
}

static Job *BusyBoxAt(GuestRunner *runner, NSString *script, NSTimeInterval timeout,
                      dispatch_block_t beforeLaunch, dispatch_block_t afterRootExit) {
    Job *job = [Job new];
    int64_t commandID = ++nextID;
    [runner launchBusyBoxFixture:commandID script:script timeout:timeout beforeLaunch:beforeLaunch
                   afterRootExit:afterRootExit completion:Handler(job, commandID)];
    return job;
}

static Job *BusyBox(GuestRunner *runner, NSString *script, NSTimeInterval timeout) {
    return BusyBoxAt(runner, script, timeout, nil, nil);
}

static void Wait(dispatch_semaphore_t semaphore, NSString *message) {
    Check(dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, 6 * NSEC_PER_SEC)) == 0, message);
}

static NSDictionary *Bash(GuestRunner *runner, NSString *script, id cwd, id environment) {
    Job *job = [Job new];
    int64_t commandID = ++nextID;
    NSDictionary *request = @{@"command": Base64(script), @"directory": cwd ?: @"",
                              @"environment": environment ?: NSNull.null};
    NSData *json = [NSJSONSerialization dataWithJSONObject:request options:0 error:nil];
    [runner launchCommand:commandID requestJSON:[[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding]
               completion:Handler(job, commandID)];
    return Result(job);
}

static void CheckOutcome(NSDictionary *result, NSString *type, NSNumber *status) {
    NSDictionary *outcome = result[@"outcome"];
    Check([outcome[@"type"] isEqual:type], [NSString stringWithFormat:@"outcome %@, got %@", type, outcome]);
    if (status)
        Check([outcome[@"exit_code"] isEqual:status], [NSString stringWithFormat:@"exit %@, got %@", status, outcome]);
}

#define SNAPSHOT(s) [NSData dataWithBytes:(s) length:sizeof(s)-1]

static void CheckSnapshotCodec(void) {
    NSDictionary *snapshot = GuestDecodeSnapshot(SNAPSHOT("C\0/tmp/dir \n\0E\0RAW\0\xff\n\0E\0EMPTY\0\0D\0"));
    Check([GuestDecodeBytes(snapshot[@"directory"]) isEqual:Bytes(@"/tmp/dir \n")], @"directory whitespace preserved");
    NSArray *env = snapshot[@"environment"];
    Check([GuestDecodeBytes(env[0][@"value"]) isEqual:SNAPSHOT("\xff\n")], @"non-UTF-8 value preserved");
    Check([GuestDecodeBytes(env[1][@"value"]) length] == 0, @"empty value preserved");
    Check([GuestDecodeSnapshot(SNAPSHOT("C\0/\0D\0"))[@"environment"] isEqual:@[]], @"empty environment");
    Check(!GuestDecodeSnapshot(SNAPSHOT("C\0/\0E\0VAR\0done\0")), @"complete record without terminator rejected");
    Check(!GuestDecodeSnapshot(SNAPSHOT("C\0/\0D\0extra")), @"trailing data rejected");
    Check(!GuestDecodeSnapshot(SNAPSHOT("C\0/\0E\0VAR\0a\0E\0VAR\0b\0D\0")), @"duplicate name rejected");
    Check(!GuestDecodeSnapshot([NSData dataWithBytes:"" length:0]), @"missing snapshot rejected");
    Check(!GuestDecodeSnapshot([NSMutableData dataWithLength:GuestSnapshotLimit + 1]), @"oversized snapshot rejected");
}

static void CheckNative(GuestRunner *runner) {
    NSDictionary *result = Result(BusyBox(runner, @"printf tail; printf err >&2; exit 7", 3));
    CheckOutcome(result, @"exit", @7);
    Check([Text(result, @"stdout") isEqual:@"tail"] && [Text(result, @"stderr") isEqual:@"err"], @"separate streams");

    result = Result(BusyBox(runner, @"printf '%s' \"${CLANKY_HOST_ONLY-unset}\"; pwd", 3));
    Check([Text(result, @"stdout") isEqual:@"unset/\n"], @"guest-only environment and default directory");

    for (int step = 1; step <= 3; step++) {
        if (step < 3)
            ish_guest_fail_allocation(step);
        else
            GuestKernelFailThreadStart();
        CheckOutcome(Result(BusyBox(runner, @":", 3)), @"error", nil);
        Check(GuestKernelTestTaskCount() == 0, @"failed launch leaves no guest task");
        CheckOutcome(Result(BusyBox(runner, @":", 3)), @"exit", @0);
    }
    NSString *requests = @"head -c 300000 /dev/zero; head -c 300000 /dev/zero >&2; exit 9";
    result = Result(BusyBox(runner, requests, 5));
    CheckOutcome(result, @"exit", @9);
    NSData *marker = Bytes(@"\n[guest output truncated]\n");
    for (NSString *stream in @[@"stdout", @"stderr"]) {
        NSData *output = GuestDecodeBytes(result[stream]);
        Check(output.length == GuestOutputLimit + marker.length &&
              [[output subdataWithRange:NSMakeRange(GuestOutputLimit, marker.length)] isEqual:marker], stream);
    }
    CheckOutcome(Result(BusyBox(runner, @"sleep 5", 0.05)), @"timeout", nil);
    result = Result(BusyBox(runner, @"(sleep 5) & printf parent", 3));
    CheckOutcome(result, @"exit", @0);
    Check([Text(result, @"stdout") containsString:@"did not drain"], @"inherited output descriptor deadline");

    dispatch_semaphore_t paused = dispatch_semaphore_create(0);
    dispatch_semaphore_t resume = dispatch_semaphore_create(0);
    Job *early = BusyBoxAt(runner, @"echo should-not-start", 0, ^{
        dispatch_semaphore_signal(paused);
        Wait(resume, @"resume pending launch");
    }, nil);
    Wait(paused, @"command paused before native launch");
    [runner cancelCommand:nextID];
    dispatch_semaphore_signal(resume);
    result = Result(early);
    CheckOutcome(result, @"cancelled", nil);
    Check([Text(result, @"stdout") isEqual:@""], @"cancelled task never starts");

    Job *orphaned = BusyBoxAt(runner, @"sleep 5 & echo $! >/tmp/orphan.pid; exit 0", 0, nil, ^{
        dispatch_semaphore_signal(paused);
        Wait(resume, @"resume after root exit");
    });
    int64_t orphanID = nextID;
    Wait(paused, @"parent exits before cancellation");
    CheckOutcome(Result(BusyBox(runner, @"test -d /proc/$(cat /tmp/orphan.pid)", 3)), @"exit", @0);
    [runner cancelCommand:orphanID];
    dispatch_semaphore_signal(resume);
    CheckOutcome(Result(orphaned), @"cancelled", nil);
    CheckOutcome(Result(BusyBox(runner, @"test ! -d /proc/$(cat /tmp/orphan.pid)", 3)), @"exit", @0);

    Job *unrelated = BusyBox(runner, @"sleep 1; echo unrelated", 5);
    Job *active = BusyBox(runner, @"(while :; do echo tick >> /tmp/heartbeat; sleep 0.02; done) & "
                                   "echo $! >/tmp/heartbeat.pid; wait", 0);
    int64_t activeID = nextID;
    for (int i = 0; i < 60; i++) {
        result = Result(BusyBox(runner, @"test -s /tmp/heartbeat", 3));
        if ([result[@"outcome"][@"exit_code"] isEqual:@0])
            break;
        usleep(10000);
    }
    CheckOutcome(result, @"exit", @0);
    [runner cancelCommand:activeID];
    CheckOutcome(Result(active), @"cancelled", nil);
    result = Result(BusyBox(runner, @"pid=$(cat /tmp/heartbeat.pid); "
                                    "test ! -d /proc/$pid || exit 40; "
                                    "before=$(wc -c </tmp/heartbeat); sleep 0.15; "
                                    "test \"$before\" = \"$(wc -c </tmp/heartbeat)\"", 3));
    CheckOutcome(result, @"exit", @0);
    Check([Text(Result(unrelated), @"stdout") isEqual:@"unrelated\n"], @"unrelated guest process survives");

    int64_t doneID = nextID;
    [runner cancelCommand:doneID];
    CheckOutcome(Result(BusyBox(runner, @":", 3)), @"exit", @0);
}

static NSString *Prepare(GuestRunner *runner, BOOL install, NSError **error) {
    dispatch_semaphore_t setup = dispatch_semaphore_create(0);
    __block NSString *initial;
    __block NSError *setupError;
    [runner prepareAllowingInstallation:install completion:^(NSString *state, NSError *error) {
        initial = state;
        setupError = error;
        dispatch_semaphore_signal(setup);
    }];
    Check(dispatch_semaphore_wait(setup, dispatch_time(DISPATCH_TIME_NOW, 12 * NSEC_PER_SEC)) == 0,
          @"Bash setup completed");
    *error = setupError;
    return initial;
}

static void CheckBash(GuestRunner *runner, BOOL haveBash, NSString *offlineRepo) {
    NSError *setupError = nil;
    NSString *initial = Prepare(runner, NO, &setupError);
    if (!haveBash) {
        Check(initial == nil && setupError != nil, @"fresh rootfs reports missing Bash");
        if (!offlineRepo) {
            puts("SKIP: Bash fixture absent. Verified missing-Bash setup without network.");
            return;
        }
        CheckOutcome(Result(BusyBox(runner, @"echo /tmp/unavailable-repo > /etc/apk/repositories", 3)), @"exit", @0);
        initial = Prepare(runner, YES, &setupError);
        Check(initial == nil && setupError != nil, @"unavailable local mirror reports setup failure");
        NSString *canonical = offlineRepo.stringByResolvingSymlinksInPath;
        Check(GuestKernelTestBindRepository(canonical.fileSystemRepresentation) == 0, @"mount offline APK fixture");
        CheckOutcome(Result(BusyBox(runner, @"echo /tmp/test-apk > /etc/apk/repositories", 3)), @"exit", @0);
        initial = Prepare(runner, YES, &setupError);
    }
    Check(initial != nil && setupError == nil, @"Bash setup returns state");
    NSDictionary *result = Bash(runner,
        @"mkdir -p $'/tmp/fresh dir\n'; cd $'/tmp/fresh dir\n'; export RAW=$'\\xff\\n' EMPTY=''; "
         "export PYTHONMALLOC=custom SHELLOPTS; set -eu; unset NO_COLOR; private=only_this_shell; printf first", nil, nil);
    CheckOutcome(result, @"exit", @0);
    NSDictionary *state = result[@"state"];
    Check([GuestDecodeBytes(state[@"directory"]) isEqual:Bytes(@"/tmp/fresh dir\n")], @"Bash cwd snapshot");
    result = Bash(runner, @"[[ $- == *e* && $- == *u* ]] || exit 34; "
                          "[[ ! -v private && -v EMPTY && ! -v NO_COLOR && $PYTHONMALLOC == custom ]] || exit 35; "
                          "printf '%s\\0%s' \"$PWD\" \"$RAW\"; printf other >&2; exit 7",
                  state[@"directory"], state[@"environment"]);
    CheckOutcome(result, @"exit", @7);
    Check([GuestDecodeBytes(result[@"stdout"]) isEqual:SNAPSHOT("/tmp/fresh dir\n\0\xff\n")], @"Bash bytes round trip");
    Check([Text(result, @"stderr") isEqual:@"other"], @"Bash stderr separation");
    Check(result[@"state"] != nil, @"explicit exit captures state");
    Check(Bash(runner, @"exec 3>&-; exit 8", nil, nil)[@"state"] == nil, @"closed snapshot descriptor");
    Check(Bash(runner, @"printf 'C\\0/\\0' >&3; exec 3>&-; exit 8", nil, nil)[@"state"] == nil,
          @"partial snapshot after first record");
    Check(Bash(runner, @"export LARGE; printf -v LARGE '%140000s' x", nil, nil)[@"state"] == nil,
          @"oversized Bash snapshot");
    Check(Bash(runner, @"(exec >/dev/null 2>&1; sleep 3) & :", nil, nil)[@"state"] == nil,
          @"descendant holding snapshot descriptor");

    result = Bash(runner, @"printf 'printf startup' > /tmp/bash-start", nil, nil);
    CheckOutcome(result, @"exit", @0);
    id env = @[@{@"name": Base64(@"BASH_ENV"), @"value": Base64(@"/tmp/bash-start")}];
    result = Bash(runner, @"printf body", Base64(@"/"), env);
    Check([Text(result, @"stdout") isEqual:@"startupbody"], @"valid cwd before Bash startup");
    result = Bash(runner, @"printf body", Base64(@"/tmp/no-such-directory"), env);
    CheckOutcome(result, @"error", nil);
    Check([Text(result, @"stdout") isEqual:@""], @"invalid cwd prevents Bash startup");
    result = Bash(runner, @"[[ ! -v HOME && ! -v LANG && ! -v CLANKY_HOST_ONLY ]] || exit 44", nil, @[]);
    CheckOutcome(result, @"exit", @0);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        Check(argc == 2 || argc == 3, @"pass the writable Alpine fakefs root and optional archive");
        setenv("CLANKY_HOST_ONLY", "fixture", 1);
        CheckSnapshotCodec();
        NSString *path = @(argv[1]);
        if (argc == 3) {
            NSURL *archive = [NSURL fileURLWithPath:@(argv[2])];
            NSURL *destination = [NSURL fileURLWithPath:path isDirectory:YES];
            NSError *error = nil;
            BOOL installed = GuestInstallRootfs(archive, destination, &error);
            Check(installed, [NSString stringWithFormat:@"extract fresh Alpine fakefs (%@)", error]);
            Check(GuestInstallRootfs(archive, destination, &error), @"existing rootfs retained");
        }
        GuestRunner *runner = [GuestRunner new];
        struct sigaction previousHandler = {.sa_sigaction = PreviousHandler, .sa_flags = SA_SIGINFO};
        sigemptyset(&previousHandler.sa_mask);
        Check(sigaction(SIGBUS, &previousHandler, NULL) == 0, @"install previous host handler");
        int boot = [runner bootWithRootPath:path];
        Check(boot == 0, [NSString stringWithFormat:@"iSH boot (%d)", boot]);
        raise(SIGBUS);
        Check(previousHandlerCalled, @"host signal forwards to previous handler with context");
        CheckNative(runner);
        Check(GuestKernelTestTaskCount() == 0, @"guest tasks reaped");
        BOOL haveBash = [NSFileManager.defaultManager fileExistsAtPath:[path stringByAppendingPathComponent:@"data/bin/bash"]];
        Check(!getenv("GUEST_REQUIRE_BASH") || haveBash, @"the supplied Bash fixture contains /bin/bash");
        CheckBash(runner, haveBash, NSProcessInfo.processInfo.environment[@"GUEST_TEST_APK_REPO"]);
        puts("PASS: guest native smoke");
    }
}
