#import <XCTest/XCTest.h>
#import <ServerKit/ServerKit.h>
#import <ServerKitTesting/ServerKitTesting.h>
extern void RegisterRoutes(SKApplication *app);
@interface AppTests : XCTestCase
@end
@implementation AppTests
- (void)testRoutes {
    SKApplication *app = [SKApplication application];
    RegisterRoutes(app);
    XCTAssertEqual([app GET:@"/"].statusCode, 200);
    XCTAssertEqualObjects([app GET:@"/hello/Sam"].JSONBody, (@{@"hello": @"Sam"}));
    XCTAssertEqualObjects([app POST:@"/echo" JSON:@{@"value": @7}].JSONBody, (@{@"value": @7}));
}
@end
