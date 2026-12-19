#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@protocol SKManagedProcess;

typedef void (^SKManagedProcessTerminationHandler)(id<SKManagedProcess> process);

/// Immutable launch request used by process launchers.
@interface SKProcessLaunchDescriptor : NSObject

@property (nonatomic, copy, readonly) NSString *identifier;
@property (nonatomic, copy, readonly) NSString *executablePath;
@property (nonatomic, copy, readonly) NSArray<NSString *> *arguments;
@property (nonatomic, copy, readonly) NSDictionary<NSString *, NSString *> *environment;
/// Parent descriptors the child receives, in order, as descriptors 3, 4, ...
@property (nonatomic, copy, readonly) NSArray<NSNumber *> *inheritedDescriptors;
/// When set, the child's stdout and stderr lines are written to the parent's
/// stdout and stderr with this prefix.
@property (nonatomic, copy, readonly, nullable) NSString *outputPrefix;

- (instancetype)initWithIdentifier:(NSString *)identifier
                    executablePath:(NSString *)executablePath
                         arguments:(NSArray<NSString *> *)arguments
                       environment:(NSDictionary<NSString *, NSString *> *)environment;
- (instancetype)initWithIdentifier:(NSString *)identifier
                    executablePath:(NSString *)executablePath
                         arguments:(NSArray<NSString *> *)arguments
                       environment:(NSDictionary<NSString *, NSString *> *)environment
              inheritedDescriptors:(NSArray<NSNumber *> *)inheritedDescriptors
                      outputPrefix:(nullable NSString *)outputPrefix;

@end

@protocol SKManagedProcess <NSObject>

@property (nonatomic, assign, readonly) int processIdentifier;
@property (nonatomic, assign, readonly, getter=isRunning) BOOL running;
@property (nonatomic, assign, readonly) int terminationStatus;
@property (nonatomic, copy, nullable) SKManagedProcessTerminationHandler terminationHandler;

- (BOOL)launchAndReturnError:(NSError **)error;
- (void)interrupt;
- (void)terminate;
- (void)kill;

@end

@protocol SKProcessLauncher <NSObject>

- (nullable id<SKManagedProcess>)processWithDescriptor:(SKProcessLaunchDescriptor *)descriptor
                                                error:(NSError **)error;

@end

/// Default launcher, built on posix_spawn. Children start with only stdin
/// (/dev/null), stdout, stderr and the descriptor's inherited descriptors open,
/// default dispositions for SIGINT, SIGTERM, SIGHUP and SIGPIPE, an empty signal
/// mask, and the parent's process group (so a process-group signal from a
/// service manager reaches every worker).
@interface SKSpawnProcessLauncher : NSObject <SKProcessLauncher>
@end

// Source compatibility for applications using the former secondary launcher.
@compatibility_alias SKFoundationProcessLauncher SKSpawnProcessLauncher;

NS_ASSUME_NONNULL_END
