#import "SKDurableJob.h"

@implementation SKDurableJob

- (instancetype)initWithJobID:(NSString *)jobID
                         name:(NSString *)name
                    arguments:(NSDictionary<NSString *,id> *)arguments
                     attempts:(NSUInteger)attempts
                  maxAttempts:(NSUInteger)maxAttempts {
    return [self initWithJobID:jobID
                    claimToken:@""
                          name:name
                     arguments:arguments
                      attempts:attempts
                   maxAttempts:maxAttempts];
}

- (instancetype)initWithJobID:(NSString *)jobID
                   claimToken:(NSString *)claimToken
                         name:(NSString *)name
                    arguments:(NSDictionary<NSString *,id> *)arguments
                     attempts:(NSUInteger)attempts
                  maxAttempts:(NSUInteger)maxAttempts {
    self = [super init];
    if (self) {
        _jobID = [jobID copy];
        _claimToken = [claimToken copy] ?: @"";
        _name = [name copy];
        _arguments = [arguments copy] ?: @{};
        _attempts = attempts;
        _maxAttempts = MAX((NSUInteger)1, maxAttempts);
    }
    return self;
}

@end
