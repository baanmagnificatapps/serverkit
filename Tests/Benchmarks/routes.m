#import <ServerKit/ServerKit.h>
#include <time.h>
#include <stdio.h>

int main(void) {
    @autoreleasepool {
        for (unsigned count = 10; count <= 10000; count *= 10) {
            SKRouter *router = [SKRouter new];
            for (unsigned i = 0; i < count; ++i) {
                NSString *path = [NSString stringWithFormat:@"/items/%05u/:id", i];
                [router addRoute:[[SKRoute alloc] initWithMethod:@"GET" pathPattern:path
                    asyncHandler:^(SKRequest *r, SKRouteCompletion done) {}]];
            }
            [router freeze];
            NSMutableDictionary *params = [NSMutableDictionary dictionary];
            NSArray *paths = @[@"/items/00000/1", [NSString stringWithFormat:@"/items/%05u/1", count-1], @"/items/absent/1"];
            for (NSString *path in paths) {
                unsigned iterations = MAX(250, 500000 / count);
                struct timespec a,b;
                clock_gettime(CLOCK_MONOTONIC, &a);
                for (unsigned i=0; i<iterations; i++) @autoreleasepool {
                    SKRoute *hit = [router routeForMethod:@"GET" path:path parameters:params];
                    if ((hit != nil) != (path != paths.lastObject)) return 1;
                }
                clock_gettime(CLOCK_MONOTONIC, &b);
                printf("%5u %-18s %10.0f ns/op\n",count,path.UTF8String,
                       ((b.tv_sec-a.tv_sec)*1e9+b.tv_nsec-a.tv_nsec)/iterations);
            }
        }
    }
}
