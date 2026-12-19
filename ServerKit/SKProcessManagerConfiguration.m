#import "SKProcessManagerConfiguration.h"

@implementation SKProcessManagerConfiguration

+ (instancetype)configurationWithExecutablePath:(NSString *)executablePath
                                      arguments:(NSArray<NSString *> *)arguments {
    return [[self alloc] initWithExecutablePath:executablePath arguments:arguments];
}

- (instancetype)init {
    return [self initWithExecutablePath:@"" arguments:@[]];
}

- (instancetype)initWithExecutablePath:(NSString *)executablePath
                             arguments:(NSArray<NSString *> *)arguments {
    self = [super init];
    if (self) {
        _executablePath = [executablePath copy] ?: @"";
        _arguments = [arguments copy] ?: @[];
        _environment = @{};
        _workerCount = 2;
        _restartPolicy = SKProcessRestartPolicyOnFailure;
        _initialRestartDelay = 0.25;
        _maximumRestartDelay = 30.0;
        _restartWindow = 60.0;
        _maximumRestartsInWindow = 5;
        _minimumHealthyRuntime = 30.0;
        _restartJitter = 0.2;
        _gracefulShutdownTimeout = 5.0;
        _logProcessLifecycle = YES;
        _inheritedDescriptors = @[];
        _providesWorkerControlChannel = NO;
        _prefixesWorkerOutput = NO;
        _readinessTimeout = 30.0;
    }
    return self;
}

- (id)copyWithZone:(NSZone *)zone {
    SKProcessManagerConfiguration *copy = [[[self class] allocWithZone:zone] initWithExecutablePath:self.executablePath
                                                                                          arguments:self.arguments];
    copy.environment = self.environment;
    copy.workerCount = self.workerCount;
    copy.restartPolicy = self.restartPolicy;
    copy.initialRestartDelay = self.initialRestartDelay;
    copy.maximumRestartDelay = self.maximumRestartDelay;
    copy.restartWindow = self.restartWindow;
    copy.maximumRestartsInWindow = self.maximumRestartsInWindow;
    copy.minimumHealthyRuntime = self.minimumHealthyRuntime;
    copy.restartJitter = self.restartJitter;
    copy.gracefulShutdownTimeout = self.gracefulShutdownTimeout;
    copy.logProcessLifecycle = self.logProcessLifecycle;
    copy.inheritedDescriptors = self.inheritedDescriptors;
    copy.providesWorkerControlChannel = self.providesWorkerControlChannel;
    copy.prefixesWorkerOutput = self.prefixesWorkerOutput;
    copy.readinessTimeout = self.readinessTimeout;
    return copy;
}

@end
