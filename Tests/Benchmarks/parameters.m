// Time the first lazy read on requests already matched to a route.
#import <ServerKit/ServerKit.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

@interface SKRequest (Benchmark)
- (void)sk_prepareParametersForRoute:(SKRoute *)route query:(NSString *)query;
@end

static uint64_t now(void) {
    struct timespec t;
    clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t);
    return t.tv_sec * 1000000000ull + t.tv_nsec;
}

// Also time the public router from a path string through named lookup.
// This is a different operation from reading SKRequest.pathParameters.
static void measureRouter(SKRouter *router, NSString *pattern, NSString *path) {
    enum { iterations = 32768 };
    for (int round = 0; round <= 7; round++) {
        uint64_t start = now();
        for (int i = 0; i < iterations; i++) @autoreleasepool {
            NSMutableDictionary *parameters = [NSMutableDictionary dictionary];
            if (![router routeForMethod:@"GET" path:path parameters:parameters] ||
                ![parameters[@"name"] isEqualToString:@"bench"]) abort();
        }
        uint64_t elapsed = now() - start;
        if (round) printf("match,%s,%d,%.2f\n", pattern.UTF8String, round, (double)elapsed / iterations);
    }
}

static void measure(NSString *pattern, NSString *path, NSDictionary *expected) {
    SKRouter *router = [SKRouter new];
    [router addRoute:[[SKRoute alloc] initWithMethod:@"GET" pathPattern:pattern
        asyncHandler:^(SKRequest *r, SKRouteCompletion done) {}]];
    [router freeze];
    SKRoute *route = [router routeForMethod:@"GET" path:path parameters:nil];
    if (!route) abort();
    measureRouter(router, pattern, path);
    if (getenv("SK_BENCH_ROUTER_ONLY")) return;
    enum { batch = 128, batches = 256 };
    for (int round = 0; round <= 7; round++) {
        uint64_t elapsed = 0;
        for (int b = 0; b < batches; b++) @autoreleasepool {
            SKRequest *requests[batch];
            NSDictionary *results[batch];
            for (int i = 0; i < batch; i++) {
                requests[i] = [[SKRequest alloc] initWithMethod:@"GET" path:path pathParameters:@{}];
                [requests[i] sk_prepareParametersForRoute:route query:@""];
            }
            uint64_t start = now();
            for (int i = 0; i < batch; i++) results[i] = requests[i].pathParameters;
            elapsed += now() - start;
            for (int i = 0; i < batch; i++)
                if (![results[i] isEqualToDictionary:expected]) abort();
        }
        if (round) printf("read,%s,%d,%.2f\n", pattern.UTF8String, round, (double)elapsed / (batch * batches));
    }
}

int main(void) {
    @autoreleasepool {
        measure(@"/hello/:name", @"/hello/bench", @{@"name": @"bench"});
        measure(@"/users/:id/items/:name", @"/users/42/items/bench", @{@"id": @"42", @"name": @"bench"});
    }
}
