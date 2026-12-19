#import "SKJobRegistry.h"

@interface SKJobRegistry ()
@property (nonatomic, strong) NSLock *lock;
@property (nonatomic, strong) NSMutableDictionary<NSString *, SKDurableJobHandler> *handlers;
@end

@implementation SKJobRegistry

- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = [[NSLock alloc] init];
        _handlers = [NSMutableDictionary dictionary];
    }
    return self;
}

- (void)registerJobNamed:(NSString *)name handler:(SKDurableJobHandler)handler {
    if (name.length == 0 || handler == nil) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Durable jobs require a non-empty name and handler."];
    }

    [self.lock lock];
    if (self.handlers[name] != nil) {
        [self.lock unlock];
        [NSException raise:NSInvalidArgumentException
                    format:@"Durable job '%@' is already registered.", name];
    }
    self.handlers[name] = [handler copy];
    [self.lock unlock];
}

- (SKDurableJobHandler)handlerForJobNamed:(NSString *)name {
    [self.lock lock];
    SKDurableJobHandler handler = [self.handlers[name] copy];
    [self.lock unlock];
    return handler;
}

@end
