#import <XCTest/XCTest.h>
#import <ServerKit/ServerKit.h>
#import <ServerKitTesting/ServerKitTesting.h>

@interface SKGreetingController : NSObject <SKController>
@property (nonatomic, copy) NSString *greeting;
@end

@implementation SKGreetingController

- (void)registerRoutes:(SKApplication *)app {
    [app get:@"/hello/:name" target:self action:@selector(show:completion:)];
    [app post:@"/echo" target:self action:@selector(echo:completion:)];
}

- (void)show:(SKRequest *)request completion:(SKRouteCompletion)finish {
    finish([SKResponse json:@{self.greeting: request.params[@"name"], @"page": request.query[@"page"]}]);
}

- (void)echo:(SKRequest *)request completion:(SKRouteCompletion)finish {
    finish([SKResponse created:request.json]);
}

- (void)invalid:(SKRequest *)request completion:(NSString *)value {}
@end

@interface SKDeveloperExperienceTests : XCTestCase
@end

@implementation SKDeveloperExperienceTests

- (void)testController {
    SKApplication *app = [SKApplication new];
    @autoreleasepool {
        SKGreetingController *controller = [SKGreetingController new];
        controller.greeting = @"Hi";
        [app registerController:controller];
    }
    XCTAssertTrue([app.routeListing containsString:@"SKGreetingController"]);
    SKTestResponse *result = [app GET:@"/hello/Sam?page=3"];
    XCTAssertEqualObjects(result.JSONBody, (@{@"Hi": @"Sam", @"page": @"3"}));
    SKTestResponse *echo = [app POST:@"/echo" JSON:@{@"ok": @YES}];
    XCTAssertEqual(echo.statusCode, 201);
    XCTAssertEqualObjects(echo.JSONBody, (@{@"ok": @YES}));
    [app stop];
}

- (void)testInvalidSelectorsFailAtRegistration {
    SKApplication *app = [SKApplication new];
    SKGreetingController *controller = [SKGreetingController new];
    XCTAssertThrows([app get:@"/" target:controller action:@selector(description)]);
    XCTAssertThrows([app get:@"/" target:controller action:@selector(invalid:completion:)]);
}

- (void)testRunRejectsInvalidConfiguration {
    SKApplication *app = [SKApplication new];
    XCTAssertEqual(app.port, 3000);
    app.environment = [SKEnvironment environmentWithName:@"development" variables:@{@"SERVERKIT_PORT": @"30x"}];
    XCTAssertEqual([app run], 64);
    app.environment = [SKEnvironment environmentWithName:@"production" variables:@{}];
    XCTAssertEqual([app run], 64);
}

- (void)testResponses {
    XCTAssertEqual([SKResponse noContent].statusCode, 204);
    XCTAssertEqual([SKResponse noContent].body.length, 0);
    XCTAssertEqualObjects([SKResponse redirectTo:@"/login"].headers[@"Location"], @"/login");
    XCTAssertEqual([SKResponse badRequest:@"Missing name"].statusCode, 400);
    XCTAssertEqual([SKResponse unauthorized].statusCode, 401);
    XCTAssertEqual([SKResponse forbidden].statusCode, 403);
    XCTAssertEqual([SKResponse notFound].statusCode, 404);
    XCTAssertEqual([SKResponse conflict:@"Taken"].statusCode, 409);
    XCTAssertEqual([SKResponse unprocessableEntity:@{}].statusCode, 422);
    XCTAssertEqual([SKResponse internalServerError].statusCode, 500);
}

@end
