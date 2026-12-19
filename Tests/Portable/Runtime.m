#import <Foundation/Foundation.h>
#include <dispatch/dispatch.h>
#include <sys/socket.h>
#include <unistd.h>
#include <stdio.h>
#define REQUIRE(expr) do { if (!(expr)) { fprintf(stderr,"Runtime probe failed: %s\n",#expr); return 1; } } while (0)

int main(void) {
    @autoreleasepool {
        __weak NSObject *weak = nil;
        @autoreleasepool {
            NSObject *value = [NSObject new];
            weak = value;
            dispatch_block_t capture = [^{ [value description]; } copy];
            capture();
            REQUIRE(weak != nil);
        }
        REQUIRE(!weak);
        BOOL caught = NO;
        @try { [NSException raise:@"Probe" format:@"test"]; }
        @catch (NSException *e) { caught = [e.name isEqual:@"Probe"]; }
        REQUIRE(caught);
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:
            [@"{\"flag\":true,\"count\":1}" dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
        REQUIRE([json[@"flag"] class] != [json[@"count"] class]);
        REQUIRE([NSURL URLWithString:@"https://example.org/a%20b"].host.length > 0);
        __block BOOL mainRan = NO;
        dispatch_async(dispatch_get_main_queue(), ^{ mainRan = YES; });
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:2];
        while (!mainRan && deadline.timeIntervalSinceNow > 0)
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        REQUIRE(mainRan);
        dispatch_queue_t queue = dispatch_queue_create("serverkit.probe", DISPATCH_QUEUE_SERIAL);
        // Exercise the same pooled dispatch wrapper used by the Linux transport.
        // A completed block must release its captures even while the queue lives.
        __weak NSObject *pending = nil;
        __block BOOL ran = NO;
        @autoreleasepool {
            NSObject *payload = [NSObject new];
            pending = payload;
            dispatch_async(queue, ^{ ran = [payload isKindOfClass:NSObject.class]; });
            dispatch_sync(queue, ^{});
        }
        REQUIRE(ran);
        REQUIRE(!pending);
        for (unsigned i = 0; i < 1000; ++i) {
            int fd[2];
            REQUIRE(socketpair(AF_UNIX, SOCK_STREAM, 0, fd) == 0);
            dispatch_semaphore_t done = dispatch_semaphore_create(0);
            dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, fd[0], 0, queue);
            int reader = fd[0];
            __block int calls = 0;
            dispatch_source_set_event_handler(source, ^{
                char byte;
                if (read(reader, &byte, 1) == 1 && byte == 'x') calls++;
                dispatch_source_cancel(source);
            });
            dispatch_source_set_cancel_handler(source, ^{ dispatch_semaphore_signal(done); });
            dispatch_resume(source);
            REQUIRE(write(fd[1], "x", 1) == 1);
            REQUIRE(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
            REQUIRE(calls == 1);
            close(fd[0]);
            close(fd[1]);
#if !OS_OBJECT_USE_OBJC
            dispatch_release(source);
            dispatch_release(done);
#endif
        }
#if !OS_OBJECT_USE_OBJC
        dispatch_release(queue);
#endif
    }
    return 0;
}
