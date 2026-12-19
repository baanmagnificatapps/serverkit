#import <XCTest/XCTest.h>

@interface SKHarnessPass : XCTestCase
@property (nonatomic) BOOL ready;
@end
@implementation SKHarnessPass
- (void)setUp { self.ready = YES; }
- (void)testAssertions {
    XCTAssertTrue(self.ready);
    int i = 0;
    XCTAssertEqual(++i, 1);
    XCTAssertEqual(i, 1);
    XCTAssertEqualObjects(nil, nil);
    XCTAssertThrowsSpecificNamed([NSException raise:@"Expected" format:@"test"], NSException, @"Expected");
    XCTestExpectation *item = [self expectationWithDescription:@"callback"];
    dispatch_async(dispatch_get_main_queue(), ^{ [item fulfill]; });
    [self waitForExpectations:@[item] timeout:2];
}
- (void)tearDown { XCTAssertTrue(self.ready); }
@end

@interface SKHarnessFailure : XCTestCase
@end
@implementation SKHarnessFailure
- (void)testAssertion { XCTAssertEqual(1, 2); }
- (void)testException { [NSException raise:@"Unexpected" format:@"test"]; }
- (void)testTimeout {
    [self waitForExpectations:@[[self expectationWithDescription:@"timeout"]] timeout:0.01];
}
@end

@interface SKHarnessSkip : XCTestCase
@end
@implementation SKHarnessSkip
- (void)testSkipped { XCTSkip(@"fixture"); }
@end
