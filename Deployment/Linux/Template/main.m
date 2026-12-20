#import <ServerKit/ServerKit.h>

int main(void)
{
    @autoreleasepool {
        SKApplication *app = [SKApplication new];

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
