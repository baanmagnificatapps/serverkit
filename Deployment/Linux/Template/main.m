#import <ServerKit/ServerKit.h>
#if SK_SQLITE && !SK_POSTGRES
#import <SQLiteKit/SQLiteKit.h>
#endif

int main(void) {
    @autoreleasepool {
        SKApplication *app = [SKApplication new];
#if SK_SQLITE && !SK_POSTGRES
        app.database = [SQLiteConnection connectionFromEnvironment];
#endif

        [app get:@"/" asyncHandler:^(SKRequest *request, SKRouteCompletion finish) {
            finish([SKResponse text:@"Hello, World!"]);
        }];

        [app get:@"/hello/:name" asyncHandler:^(SKRequest *request, SKRouteCompletion finish) {
            NSString *name = request.params[@"name"];
            finish([SKResponse json:@{@"hello": name}]);
        }];

        [app post:@"/echo" asyncHandler:^(SKRequest *request, SKRouteCompletion finish) {
            NSDictionary *body = request.json;
            finish(body ? [SKResponse json:body] : [SKResponse badRequest:@"Expected a JSON object"]);
        }];

        return [app run];
    }
}
