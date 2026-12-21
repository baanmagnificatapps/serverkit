#import <XCTest/XCTest.h>
#import <objc/runtime.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>

static atomic_int failures;
void SKTestFail(const char *file, int line, const char *condition) {
    atomic_fetch_add(&failures, 1);
    fprintf(stderr, "%s:%d: assertion failed: %s\n", file, line, condition);
}

@implementation XCTestExpectation
- (void)fulfill {
    @synchronized (self) {
        if (self.fulfilled) XCTFail(duplicate fulfillment);
        self.fulfilled = YES;
    }
}
@end

@implementation XCTestCase
- (void)setUp {}
- (void)tearDown {}
- (XCTestExpectation *)expectationWithDescription:(NSString *)label {
    XCTestExpectation *item = [XCTestExpectation new];
    item.label = label;
    return item;
}
- (void)waitForExpectations:(NSArray<XCTestExpectation *> *)items timeout:(NSTimeInterval)timeout {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:timeout];
    for (XCTestExpectation *item in items) {
        for (;;) {
            // Pair with fulfill so writes made by the callback are visible
            // before the test reads its captured results.
            @synchronized (item) {
                if (item.fulfilled) break;
                if (end.timeIntervalSinceNow <= 0) {
                    SKTestFail(__FILE__, __LINE__, item.label.UTF8String);
                    break;
                }
            }
            @autoreleasepool {
                [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.005]];
            }
        }
    }
}
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) return 2;
        Class suite = NSClassFromString(@(argv[1]));
        if (!suite || ![suite isSubclassOfClass:XCTestCase.class]) return 2;
        unsigned count = 0;
        Method *methods = class_copyMethodList(suite, &count);
        NSMutableArray *names = [NSMutableArray array];
        for (unsigned i = 0; i < count; i++) {
            NSString *name = NSStringFromSelector(method_getName(methods[i]));
            if ([name hasPrefix:@"test"] && method_getNumberOfArguments(methods[i]) == 2)
                [names addObject:name];
        }
        free(methods);
        if (!names.count) return 2;
        int skips = 0;
        for (NSString *name in [names sortedArrayUsingSelector:@selector(compare:)]) {
            @autoreleasepool {
                fprintf(stderr, "RUN %s/%s\n", argv[1], name.UTF8String);
                if (argc > 2 && !strcmp(argv[2], "--list")) continue;
                XCTestCase *test = [suite new];
                @try {
                    @try {
                        [test setUp];
                        SEL sel = NSSelectorFromString(name);
                        ((void (*)(id, SEL))[test methodForSelector:sel])(test, sel);
                    } @finally {
                        [test tearDown];
                    }
                } @catch (NSException *ex) {
                    if ([ex.name isEqual:@"SKTestSkip"] && !getenv("SK_REQUIRE_POSTGRES")) {
                        skips++;
                        NSLog(@"SKIP %@", ex.reason);
                    } else {
                        NSLog(@"FAIL %@", ex);
                        atomic_fetch_add(&failures, 1);
                    }
                }
            }
        }
        fprintf(stderr, "%lu cases, %d skipped, %d failures\n", (unsigned long)names.count, skips, atomic_load(&failures));
        return atomic_load(&failures) ? 1 : 0;
    }
}
