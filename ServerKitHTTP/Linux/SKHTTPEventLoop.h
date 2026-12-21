#import <Foundation/Foundation.h>
#import "SKEpoll.h"

// One serial owner per shard. Late completions retain the mailbox, never
// the connection. The fallback queue runs only after all sockets are closed.
@interface SKHTTPEventLoop : NSObject
@property (nonatomic, readonly) sk_epoll *handle;
- (instancetype)initWithCapacity:(NSUInteger)capacity ready:(sk_ready_fn)ready;
- (void)enqueue:(dispatch_block_t)work fallback:(dispatch_queue_t)queue;
- (void)stop;
- (void)waitUntilStopped;
+ (BOOL)isLoopThread;
@end
