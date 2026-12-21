#import "SKHTTPEventLoop.h"
#include <pthread.h>

static _Thread_local bool onLoopThread;

// Embed the queue link in the owner of the copied block. The C mailbox
// never needs to allocate or discard a task after it has been submitted.
@interface SKHTTPEventTask : NSObject {
@public
    sk_epoll_task node;
    dispatch_block_t work;
}
@end
@implementation SKHTTPEventTask
@end

static void invokeTask(void *context) {
    @autoreleasepool {
        SKHTTPEventTask *task = (__bridge_transfer SKHTTPEventTask *)context;
        task->work();
    }
}

@implementation SKHTTPEventLoop {
    dispatch_group_t _lifetime;
}

static void *runLoop(void *context) {
    BOOL registered = GSRegisterCurrentThread();
    onLoopThread = true;
    @autoreleasepool {
        __attribute__((objc_precise_lifetime)) SKHTTPEventLoop *owner = (__bridge_transfer SKHTTPEventLoop *)context;
        sk_epoll_run(owner.handle);
        dispatch_group_leave(owner->_lifetime);
    }
    onLoopThread = false;
    if (registered) GSUnregisterCurrentThread();
    return NULL;
}

- (instancetype)initWithCapacity:(NSUInteger)capacity ready:(sk_ready_fn)ready {
    self = [super init];
    if (self) {
        _handle = sk_epoll_create(capacity, ready);
        if (!_handle) return nil;
        _lifetime = dispatch_group_create();
        dispatch_group_enter(_lifetime);
        pthread_t thread;
        void *context = (__bridge_retained void *)self;
        if (pthread_create(&thread, NULL, runLoop, context)) {
            (void)(__bridge_transfer SKHTTPEventLoop *)context;
            dispatch_group_leave(_lifetime);
            return nil;
        }
        pthread_detach(thread);
    }
    return self;
}

+ (BOOL)isLoopThread { return onLoopThread; }

- (void)enqueue:(dispatch_block_t)work fallback:(dispatch_queue_t)queue {
    SKHTTPEventTask *task = [SKHTTPEventTask new];
    task->work = [work copy];
    void *context = (__bridge_retained void *)task;
    task->node = (sk_epoll_task){.invoke = invokeTask, .context = context};
    if (!sk_epoll_post(_handle, &task->node)) {
        // Preserve late receiver cancellations and WebSocket send results.
        dispatch_group_notify(_lifetime, queue, ^{ invokeTask(context); });
    }
}

- (void)stop { sk_epoll_stop(_handle); }
- (void)waitUntilStopped { dispatch_group_wait(_lifetime, DISPATCH_TIME_FOREVER); }

- (void)dealloc {
    sk_epoll_destroy(_handle);
    if (_lifetime) dispatch_release(_lifetime);
}
@end
