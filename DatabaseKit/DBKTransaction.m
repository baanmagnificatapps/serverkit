#import "DBKTransaction.h"

static const NSUInteger DBKTransactionMaximumAttemptsLimit = 10;

@implementation DBKTransactionOptions

+ (instancetype)defaultOptions {
    return [[self alloc] init];
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _isolationLevel = DBKIsolationLevelReadCommitted;
        _maximumAttempts = 1;
        _localSettings = @{};
    }
    return self;
}

- (void)setMaximumAttempts:(NSUInteger)maximumAttempts {
    _maximumAttempts = MAX((NSUInteger)1, MIN(maximumAttempts, DBKTransactionMaximumAttemptsLimit));
}

- (void)setLocalSettings:(NSDictionary<NSString *, NSString *> *)localSettings {
    _localSettings = [localSettings copy] ?: @{};
}

- (id)copyWithZone:(NSZone *)zone {
    DBKTransactionOptions *copy = [[[self class] allocWithZone:zone] init];
    copy.isolationLevel = self.isolationLevel;
    copy.readOnly = self.isReadOnly;
    copy.maximumAttempts = self.maximumAttempts;
    copy.localSettings = self.localSettings;
    return copy;
}

@end
