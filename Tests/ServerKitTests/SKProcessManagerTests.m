#import <XCTest/XCTest.h>
#import <ServerKit/ServerKit.h>

#include <fcntl.h>
#include <unistd.h>

@interface SKFakeManagedProcess : NSObject <SKManagedProcess>
@property (nonatomic, strong) SKProcessLaunchDescriptor *descriptor;
@property (nonatomic, assign) BOOL reportsReadyOnLaunch;
@property (atomic, assign) int controlDescriptor;
@property (nonatomic, assign) int processIdentifier;
@property (nonatomic, assign, getter=isRunning) BOOL running;
@property (nonatomic, assign) int terminationStatus;
@property (nonatomic, copy) SKManagedProcessTerminationHandler terminationHandler;
@property (nonatomic, assign) NSUInteger interruptCount;
@property (nonatomic, assign) NSUInteger terminateCount;
@property (nonatomic, assign) NSUInteger killCount;
@end

@implementation SKFakeManagedProcess

- (instancetype)init {
    self = [super init];
    if (self) {
        _controlDescriptor = -1;
    }
    return self;
}

- (BOOL)launchAndReturnError:(NSError **)error {
    // A real child receives the control socket as an inherited descriptor; the
    // manager closes its copy after launch, so keep a duplicate.
    if (self.descriptor.environment[@"SERVERKIT_WORKER_CONTROL_FD"] != nil) {
        self.controlDescriptor = dup(self.descriptor.inheritedDescriptors.lastObject.intValue);
    }
    self.running = YES;
    if (self.reportsReadyOnLaunch) [self reportReady];
    return YES;
}

- (void)reportReady {
    if (self.controlDescriptor >= 0) {
        (void)write(self.controlDescriptor, "READY\n", 6);
    }
}

- (void)closeControl {
    int descriptor = self.controlDescriptor;
    self.controlDescriptor = -1;
    if (descriptor >= 0) close(descriptor);
}

- (void)interrupt {
    self.interruptCount += 1;
    self.running = NO;
    [self closeControl];
}

- (void)terminate {
    self.terminateCount += 1;
    self.running = NO;
    [self closeControl];
}

- (void)kill {
    self.killCount += 1;
    self.running = NO;
    [self closeControl];
}

- (void)dealloc {
    [self closeControl];
}

- (void)finishWithStatus:(int)status {
    self.terminationStatus = status;
    self.running = NO;
    [self closeControl];
    if (self.terminationHandler != nil) {
        self.terminationHandler(self);
    }
}

@end

@interface SKFakeProcessLauncher : NSObject <SKProcessLauncher>
@property (nonatomic, strong) NSMutableArray<SKProcessLaunchDescriptor *> *descriptors;
@property (nonatomic, strong) NSMutableArray<SKFakeManagedProcess *> *processes;
@property (nonatomic, assign) BOOL failNextLaunch;
@property (atomic, assign) BOOL reportsReady;
@end

@implementation SKFakeProcessLauncher

- (instancetype)init {
    self = [super init];
    if (self) {
        _descriptors = [NSMutableArray array];
        _processes = [NSMutableArray array];
    }
    return self;
}

- (id<SKManagedProcess>)processWithDescriptor:(SKProcessLaunchDescriptor *)descriptor
                                        error:(NSError **)error {
    if (self.failNextLaunch) {
        self.failNextLaunch = NO;
        if (error != NULL) {
            *error = [NSError errorWithDomain:@"SKFakeProcessLauncher" code:1 userInfo:nil];
        }
        return nil;
    }

    SKFakeManagedProcess *process = [[SKFakeManagedProcess alloc] init];
    process.descriptor = descriptor;
    process.reportsReadyOnLaunch = self.reportsReady;
    @synchronized (self) {
        process.processIdentifier = (int)(1000 + self.processes.count);
        [self.descriptors addObject:descriptor];
        [self.processes addObject:process];
    }
    return process;
}

@end

@interface SKProcessManagerTests : XCTestCase
@end

@implementation SKProcessManagerTests

- (SKProcessManagerConfiguration *)configurationWithWorkerCount:(NSUInteger)workerCount {
    SKProcessManagerConfiguration *configuration =
        [SKProcessManagerConfiguration configurationWithExecutablePath:@"/bin/echo"
                                                             arguments:@[@"serve"]];
    configuration.workerCount = workerCount;
    configuration.logProcessLifecycle = NO;
    configuration.gracefulShutdownTimeout = 0.0;
    configuration.initialRestartDelay = 0.0;
    configuration.maximumRestartDelay = 0.0;
    configuration.restartJitter = 0.0;
    return configuration;
}

- (void)testStartsConfiguredWorkersWithStableIdentifiersAndEnvironment {
    SKFakeProcessLauncher *launcher = [[SKFakeProcessLauncher alloc] init];
    SKProcessManagerConfiguration *configuration = [self configurationWithWorkerCount:2];
    configuration.environment = @{@"SERVERKIT_ENV": @"test"};
    SKProcessManager *manager = [[SKProcessManager alloc] initWithConfiguration:configuration
                                                                       launcher:launcher];

    NSError *error = nil;
    XCTAssertTrue([manager startWithError:&error], @"%@", error);

    XCTAssertTrue(manager.isRunning);
    XCTAssertEqual(manager.runningWorkerCount, 2u);
    XCTAssertEqual(launcher.descriptors.count, 2u);
    XCTAssertEqualObjects(launcher.descriptors[0].identifier, @"web.1");
    XCTAssertEqualObjects(launcher.descriptors[1].identifier, @"web.2");
    XCTAssertEqualObjects(launcher.descriptors[0].arguments, (@[@"serve"]));
    XCTAssertEqualObjects(launcher.descriptors[0].environment[@"SERVERKIT_ENV"], @"test");
    XCTAssertEqualObjects(launcher.descriptors[0].environment[@"SERVERKIT_WORKER_ID"], @"web.1");
}

- (void)testStopsWorkersWithInterruptFirst {
    SKFakeProcessLauncher *launcher = [[SKFakeProcessLauncher alloc] init];
    SKProcessManager *manager = [[SKProcessManager alloc] initWithConfiguration:[self configurationWithWorkerCount:2]
                                                                       launcher:launcher];
    XCTAssertTrue([manager startWithError:NULL]);

    [manager stop];

    XCTAssertFalse(manager.isRunning);
    XCTAssertEqual(manager.runningWorkerCount, 0u);
    XCTAssertEqual(launcher.processes[0].interruptCount, 1u);
    XCTAssertEqual(launcher.processes[1].interruptCount, 1u);
}

- (void)testRestartsFailedWorkerWhenPolicyAllows {
    SKFakeProcessLauncher *launcher = [[SKFakeProcessLauncher alloc] init];
    SKProcessManagerConfiguration *configuration = [self configurationWithWorkerCount:1];
    configuration.restartPolicy = SKProcessRestartPolicyOnFailure;
    SKProcessManager *manager = [[SKProcessManager alloc] initWithConfiguration:configuration
                                                                       launcher:launcher];
    XCTAssertTrue([manager startWithError:NULL]);

    [launcher.processes[0] finishWithStatus:2];

    XCTAssertTrue(manager.isRunning);
    XCTAssertEqual(manager.runningWorkerCount, 1u);
    XCTAssertEqual(launcher.processes.count, 2u);
    XCTAssertEqualObjects(launcher.descriptors[1].identifier, @"web.1");
}

- (void)testDoesNotRestartSuccessfulWorkerWithOnFailurePolicy {
    SKFakeProcessLauncher *launcher = [[SKFakeProcessLauncher alloc] init];
    SKProcessManagerConfiguration *configuration = [self configurationWithWorkerCount:1];
    configuration.restartPolicy = SKProcessRestartPolicyOnFailure;
    SKProcessManager *manager = [[SKProcessManager alloc] initWithConfiguration:configuration
                                                                       launcher:launcher];
    XCTAssertTrue([manager startWithError:NULL]);

    [launcher.processes[0] finishWithStatus:0];

    XCTAssertTrue(manager.isRunning);
    XCTAssertEqual(manager.runningWorkerCount, 0u);
    XCTAssertEqual(launcher.processes.count, 1u);
}

- (void)testOpensCircuitAfterRestartBudgetIsExhausted {
    SKFakeProcessLauncher *launcher = [[SKFakeProcessLauncher alloc] init];
    SKProcessManagerConfiguration *configuration = [self configurationWithWorkerCount:1];
    configuration.maximumRestartsInWindow = 2;
    configuration.minimumHealthyRuntime = 60.0;
    SKProcessManager *manager = [[SKProcessManager alloc] initWithConfiguration:configuration
                                                                       launcher:launcher];
    XCTAssertTrue([manager startWithError:NULL]);

    [launcher.processes[0] finishWithStatus:2];
    [launcher.processes[1] finishWithStatus:2];
    [launcher.processes[2] finishWithStatus:2];

    XCTAssertEqual(launcher.processes.count, 3u);
    XCTAssertEqual(manager.runningWorkerCount, 0u);
}

- (void)testStopCancelsDelayedRestart {
    SKFakeProcessLauncher *launcher = [[SKFakeProcessLauncher alloc] init];
    SKProcessManagerConfiguration *configuration = [self configurationWithWorkerCount:1];
    configuration.initialRestartDelay = 0.05;
    configuration.maximumRestartDelay = 0.05;
    SKProcessManager *manager = [[SKProcessManager alloc] initWithConfiguration:configuration
                                                                       launcher:launcher];
    XCTAssertTrue([manager startWithError:NULL]);

    [launcher.processes[0] finishWithStatus:2];
    [manager stop];
    [NSThread sleepForTimeInterval:0.1];

    XCTAssertEqual(launcher.processes.count, 1u);
    XCTAssertFalse(manager.isRunning);
}

- (void)testRejectsUnsafeExecutableConfiguration {
    SKFakeProcessLauncher *launcher = [[SKFakeProcessLauncher alloc] init];
    SKProcessManagerConfiguration *configuration =
        [SKProcessManagerConfiguration configurationWithExecutablePath:@"ApplicationExecutable"
                                                             arguments:@[]];
    configuration.workerCount = 1;
    SKProcessManager *manager = [[SKProcessManager alloc] initWithConfiguration:configuration
                                                                       launcher:launcher];

    NSError *error = nil;
    XCTAssertFalse([manager startWithError:&error]);
    XCTAssertEqualObjects(error.domain, SKProcessManagerErrorDomain);
    XCTAssertEqual(error.code, SKProcessManagerErrorInvalidConfiguration);
}


- (void)testWorkersReceiveIndexAndCountAndRestartKeepsIndex {
    SKFakeProcessLauncher *launcher = [[SKFakeProcessLauncher alloc] init];
    SKProcessManagerConfiguration *configuration = [self configurationWithWorkerCount:3];
    configuration.restartPolicy = SKProcessRestartPolicyAlways;
    SKProcessManager *manager = [[SKProcessManager alloc] initWithConfiguration:configuration
                                                                       launcher:launcher];
    XCTAssertTrue([manager startWithError:NULL]);
    for (NSUInteger index = 0; index < 3; index++) {
        NSDictionary *environment = launcher.descriptors[index].environment;
        XCTAssertEqualObjects(environment[@"SERVERKIT_WORKER_INDEX"], ([NSString stringWithFormat:@"%lu", (unsigned long)index]));
        XCTAssertEqualObjects(environment[@"SERVERKIT_WORKER_COUNT"], @"3");
    }

    [launcher.processes[0] finishWithStatus:1];

    XCTAssertEqual(launcher.processes.count, 4u);
    XCTAssertEqualObjects(launcher.descriptors[3].identifier, @"web.1");
    XCTAssertEqualObjects(launcher.descriptors[3].environment[@"SERVERKIT_WORKER_INDEX"], @"0");
    [manager stop];
}

- (void)testPassesInheritedDescriptorsControlChannelAndOutputPrefix {
    int pipeDescriptors[2];
    XCTAssertEqual(pipe(pipeDescriptors), 0);
    SKFakeProcessLauncher *launcher = [[SKFakeProcessLauncher alloc] init];
    SKProcessManagerConfiguration *configuration = [self configurationWithWorkerCount:1];
    configuration.inheritedDescriptors = @[@(pipeDescriptors[0])];
    configuration.providesWorkerControlChannel = YES;
    configuration.prefixesWorkerOutput = YES;
    SKProcessManager *manager = [[SKProcessManager alloc] initWithConfiguration:configuration
                                                                       launcher:launcher];
    NSError *error = nil;
    XCTAssertTrue([manager startWithError:&error], @"%@", error);

    SKProcessLaunchDescriptor *descriptor = launcher.descriptors[0];
    XCTAssertEqual(descriptor.inheritedDescriptors.count, 2u);
    XCTAssertEqualObjects(descriptor.inheritedDescriptors[0], @(pipeDescriptors[0]));
    XCTAssertEqualObjects(descriptor.environment[@"SERVERKIT_WORKER_CONTROL_FD"], @"4");
    XCTAssertEqualObjects(descriptor.outputPrefix, @"[web.1] ");
    XCTAssertGreaterThanOrEqual(launcher.processes[0].controlDescriptor, 0);

    [manager stop];
    // The manager never closes descriptors it was asked to share.
    XCTAssertNotEqual(fcntl(pipeDescriptors[0], F_GETFD), -1);
    close(pipeDescriptors[0]);
    close(pipeDescriptors[1]);
}

- (void)testReadinessIsReportedOverTheControlChannel {
    SKFakeProcessLauncher *launcher = [[SKFakeProcessLauncher alloc] init];
    SKProcessManagerConfiguration *configuration = [self configurationWithWorkerCount:2];
    configuration.providesWorkerControlChannel = YES;
    SKProcessManager *manager = [[SKProcessManager alloc] initWithConfiguration:configuration
                                                                       launcher:launcher];
    XCTAssertTrue([manager startWithError:NULL]);
    XCTAssertEqual(manager.readyWorkerCount, 0u);

    [launcher.processes[0] reportReady];
    XCTAssertTrue([manager waitForReadyWorkerCount:1 timeout:2.0]);
    XCTAssertFalse([manager waitForReadyWorkerCount:2 timeout:0.2]);

    [launcher.processes[1] reportReady];
    XCTAssertTrue([manager waitForReadyWorkerCount:2 timeout:2.0]);
    XCTAssertEqual(manager.readyWorkerCount, 2u);

    [launcher.processes[1] finishWithStatus:0];
    XCTAssertEqual(manager.readyWorkerCount, 1u);
    [manager stop];
}

- (void)testRollingRestartReplacesEveryWorkerAfterItIsReady {
    SKFakeProcessLauncher *launcher = [[SKFakeProcessLauncher alloc] init];
    launcher.reportsReady = YES;
    SKProcessManagerConfiguration *configuration = [self configurationWithWorkerCount:2];
    configuration.providesWorkerControlChannel = YES;
    configuration.restartPolicy = SKProcessRestartPolicyAlways;
    SKProcessManager *manager = [[SKProcessManager alloc] initWithConfiguration:configuration
                                                                       launcher:launcher];
    XCTAssertTrue([manager startWithError:NULL]);
    XCTAssertTrue([manager waitForReadyWorkerCount:2 timeout:2.0]);

    NSError *error = nil;
    XCTAssertTrue([manager performRollingRestartWithError:&error], @"%@", error);

    XCTAssertEqual(launcher.processes.count, 4u);
    XCTAssertEqualObjects(launcher.descriptors[2].identifier, @"web.1");
    XCTAssertEqualObjects(launcher.descriptors[2].environment[@"SERVERKIT_WORKER_INDEX"], @"0");
    XCTAssertEqualObjects(launcher.descriptors[3].identifier, @"web.2");
    XCTAssertEqual(launcher.processes[0].interruptCount, 1u);
    XCTAssertEqual(launcher.processes[1].interruptCount, 1u);
    XCTAssertTrue(launcher.processes[2].isRunning);
    XCTAssertTrue(launcher.processes[3].isRunning);
    XCTAssertEqual(manager.runningWorkerCount, 2u);
    XCTAssertTrue([manager waitForReadyWorkerCount:2 timeout:2.0]);

    // A retired worker exiting later is not restarted.
    [launcher.processes[0] finishWithStatus:0];
    XCTAssertEqual(launcher.processes.count, 4u);
    [manager stop];
}

- (void)testRollingRestartKeepsOldWorkerWhenReplacementNeverBecomesReady {
    SKFakeProcessLauncher *launcher = [[SKFakeProcessLauncher alloc] init];
    launcher.reportsReady = YES;
    SKProcessManagerConfiguration *configuration = [self configurationWithWorkerCount:1];
    configuration.providesWorkerControlChannel = YES;
    configuration.readinessTimeout = 0.3;
    SKProcessManager *manager = [[SKProcessManager alloc] initWithConfiguration:configuration
                                                                       launcher:launcher];
    XCTAssertTrue([manager startWithError:NULL]);
    XCTAssertTrue([manager waitForReadyWorkerCount:1 timeout:2.0]);

    launcher.reportsReady = NO;
    NSError *error = nil;
    XCTAssertFalse([manager performRollingRestartWithError:&error]);
    XCTAssertEqualObjects(error.domain, SKProcessManagerErrorDomain);
    XCTAssertEqual(error.code, SKProcessManagerErrorRestartFailed);
    XCTAssertEqual(launcher.processes.count, 2u);
    XCTAssertEqual(launcher.processes[0].interruptCount, 0u);
    XCTAssertTrue(launcher.processes[0].isRunning);
    XCTAssertEqual(launcher.processes[1].interruptCount, 1u);
    XCTAssertEqual(manager.runningWorkerCount, 1u);

    // A later attempt can succeed.
    launcher.reportsReady = YES;
    XCTAssertTrue([manager performRollingRestartWithError:NULL]);
    XCTAssertEqual(launcher.processes[0].interruptCount, 1u);
    [manager stop];
}

- (void)testRollingRestartRequiresControlChannels {
    SKFakeProcessLauncher *launcher = [[SKFakeProcessLauncher alloc] init];
    SKProcessManager *manager = [[SKProcessManager alloc] initWithConfiguration:[self configurationWithWorkerCount:1]
                                                                       launcher:launcher];
    XCTAssertTrue([manager startWithError:NULL]);
    NSError *error = nil;
    XCTAssertFalse([manager performRollingRestartWithError:&error]);
    XCTAssertEqual(error.code, SKProcessManagerErrorRestartFailed);
    XCTAssertEqual(launcher.processes.count, 1u);
    [manager stop];
}

- (void)testRestartCircuitHandlerIsCalled {
    SKFakeProcessLauncher *launcher = [[SKFakeProcessLauncher alloc] init];
    SKProcessManagerConfiguration *configuration = [self configurationWithWorkerCount:1];
    configuration.restartPolicy = SKProcessRestartPolicyAlways;
    configuration.maximumRestartsInWindow = 1;
    configuration.minimumHealthyRuntime = 60.0;
    SKProcessManager *manager = [[SKProcessManager alloc] initWithConfiguration:configuration
                                                                       launcher:launcher];
    XCTestExpectation *opened = [self expectationWithDescription:@"circuit opened"];
    manager.restartCircuitOpenedHandler = ^(NSString *identifier) {
        XCTAssertEqualObjects(identifier, @"web.1");
        [opened fulfill];
    };
    XCTAssertTrue([manager startWithError:NULL]);

    [launcher.processes[0] finishWithStatus:1];
    [launcher.processes[1] finishWithStatus:1];

    [self waitForExpectations:@[opened] timeout:2.0];
    XCTAssertEqual(launcher.processes.count, 2u);
    [manager stop];
}

- (void)testRejectsClosedInheritedDescriptorAndBadReadinessTimeout {
    SKFakeProcessLauncher *launcher = [[SKFakeProcessLauncher alloc] init];
    int pipeDescriptors[2];
    XCTAssertEqual(pipe(pipeDescriptors), 0);
    close(pipeDescriptors[0]);
    close(pipeDescriptors[1]);
    SKProcessManagerConfiguration *configuration = [self configurationWithWorkerCount:1];
    configuration.inheritedDescriptors = @[@(pipeDescriptors[0])];
    SKProcessManager *manager = [[SKProcessManager alloc] initWithConfiguration:configuration
                                                                       launcher:launcher];
    NSError *error = nil;
    XCTAssertFalse([manager startWithError:&error]);
    XCTAssertEqual(error.code, SKProcessManagerErrorInvalidConfiguration);

    configuration = [self configurationWithWorkerCount:1];
    configuration.readinessTimeout = 0.0;
    manager = [[SKProcessManager alloc] initWithConfiguration:configuration launcher:launcher];
    XCTAssertFalse([manager startWithError:&error]);
    XCTAssertEqual(error.code, SKProcessManagerErrorInvalidConfiguration);
    XCTAssertEqual(launcher.processes.count, 0u);
}

- (void)testSpawnLauncherPassesInheritedDescriptorAsDescriptorThree {
    // A real child: /bin/sh writes to descriptor 3, which is the write end of
    // a pipe the parent shares, and confirms its worker environment.
    int pipeDescriptors[2];
    XCTAssertEqual(pipe(pipeDescriptors), 0);
    fcntl(pipeDescriptors[0], F_SETFD, FD_CLOEXEC);
    fcntl(pipeDescriptors[1], F_SETFD, FD_CLOEXEC);
    // This descriptor is intentionally inheritable. No worker should see it.
    int sentinel = fcntl(pipeDescriptors[0], F_DUPFD, 64);
    XCTAssertGreaterThanOrEqual(sentinel, 64);
    if (sentinel < 0) { close(pipeDescriptors[0]); close(pipeDescriptors[1]); return; }
    NSString *script = [NSString stringWithFormat:
        @"if [ -e /dev/fd/%d ]; then echo leaked >&3; else echo \"$SERVERKIT_WORKER_INDEX/$SERVERKIT_WORKER_COUNT\" >&3; fi",
        sentinel];
    SKProcessManagerConfiguration *configuration =
        [SKProcessManagerConfiguration configurationWithExecutablePath:@"/bin/sh" arguments:@[@"-c", script]];
    configuration.workerCount = 1;
    configuration.logProcessLifecycle = NO;
    configuration.restartPolicy = SKProcessRestartPolicyNever;
    configuration.inheritedDescriptors = @[@(pipeDescriptors[1])];
    SKProcessManager *manager = [[SKProcessManager alloc] initWithConfiguration:configuration];
    NSError *error = nil;
    XCTAssertTrue([manager startWithError:&error], @"%@", error);
    close(sentinel);
    close(pipeDescriptors[1]);

    char buffer[32] = {0};
    ssize_t count = read(pipeDescriptors[0], buffer, sizeof(buffer) - 1);
    close(pipeDescriptors[0]);
    XCTAssertGreaterThan(count, 0);
    XCTAssertEqualObjects(@(buffer), @"0/1\n");
    [manager stop];
}

@end
