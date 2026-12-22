#import "../Platform/SKPlatform.h"
#import "SKExecutor.h"
#import "SKBlockOperationPrivate.h"

#include <stdatomic.h>

@implementation SKDispatchExecutor {
    dispatch_queue_t _queue;
    NSInteger _maxConcurrentRequests;
    _Atomic NSInteger _inFlight;
}

#ifndef __APPLE__
- (void)dealloc { SKDispatchRelease(_queue); }
#endif

- (instancetype)init {
    return [self initWithMaxConcurrentRequests:8];
}

- (instancetype)initWithMaxConcurrentRequests:(NSInteger)count {
    self = [super init];
    if (self) {
        _maxConcurrentRequests = MAX((NSInteger)1, count);
        atomic_init(&_inFlight, 0);
        dispatch_queue_attr_t attributes = SKQueueAttributes(DISPATCH_QUEUE_CONCURRENT);
        _queue = dispatch_queue_create("com.serverkit.request-executor", attributes);
    }
    return self;
}

- (NSInteger)maxConcurrentRequests {
    return _maxConcurrentRequests;
}

- (NSInteger)inFlightCount {
    return atomic_load_explicit(&_inFlight, memory_order_relaxed);
}

- (void)submit:(void (^)(void))work {
    if (work == nil) return;
    dispatch_async(_queue, work);
}

- (BOOL)trySubmit:(void (^)(void))work {
    if (work == nil) return NO;
    NSInteger previous = atomic_fetch_add_explicit(&_inFlight, 1, memory_order_acq_rel);
    if (previous >= _maxConcurrentRequests) {
        atomic_fetch_sub_explicit(&_inFlight, 1, memory_order_acq_rel);
        return NO;
    }
    dispatch_async(_queue, ^{
        @try {
            work();
        } @finally {
            atomic_fetch_sub_explicit(&self->_inFlight, 1, memory_order_acq_rel);
        }
    });
    return YES;
}

@end

@interface SKOperationQueueExecutor ()
@property (nonatomic, strong) NSLock *capacityLock;
@property (nonatomic, assign) NSUInteger boundedOperationCount;
@end

#if defined(__linux__)
// GNUstep Base 1.31.1 looks up isFinished via KVC when an operation
// completes. Its process-wide lookup cache grows with repeated jobs.
// Read the same property directly and keep the normal KVO notifications.
@implementation SKBlockOperation
- (id)valueForKey:(NSString *)key {
    if ([key isEqualToString:@"isFinished"]) return @(self.isFinished);
    return [super valueForKey:key];
}
@end
#endif

@implementation SKOperationQueueExecutor

- (instancetype)init {
    return [self initWithMaxConcurrentRequests:8];
}

- (instancetype)initWithMaxConcurrentRequests:(NSInteger)count {
    self = [super init];
    if (self) {
        _queue = [[NSOperationQueue alloc] init];
        _queue.name = @"com.serverkit.request-executor";
        _queue.maxConcurrentOperationCount = MAX(1, count);
        _capacityLock = [[NSLock alloc] init];
    }
    return self;
}

- (void)setMaxConcurrentRequests:(NSInteger)maxConcurrentRequests {
    self.queue.maxConcurrentOperationCount = MAX(1, maxConcurrentRequests);
}

- (NSInteger)maxConcurrentRequests {
    return self.queue.maxConcurrentOperationCount;
}

- (void)submit:(void (^)(void))work {
    SKAddBlockOperation(self.queue, work);
}

- (BOOL)trySubmit:(void (^)(void))work {
    [self.capacityLock lock];
    NSUInteger capacity = (NSUInteger)MAX(1, self.queue.maxConcurrentOperationCount);
    if (self.boundedOperationCount >= capacity) {
        [self.capacityLock unlock];
        return NO;
    }
    self.boundedOperationCount += 1;
    [self.capacityLock unlock];

    SKAddBlockOperation(self.queue, ^{
        @try {
            work();
        } @finally {
            [self.capacityLock lock];
            self.boundedOperationCount -= 1;
            [self.capacityLock unlock];
        }
    });
    return YES;
}

@end

@implementation SKInlineExecutor

- (void)submit:(void (^)(void))work {
    work();
}

- (BOOL)trySubmit:(void (^)(void))work {
    work();
    return YES;
}

@end
