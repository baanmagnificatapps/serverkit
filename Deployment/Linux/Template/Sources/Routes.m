#import <ServerKit/ServerKit.h>
void RegisterRoutes(SKApplication *app) {
    [app get:@"/" asyncHandler:^(SKRequest *request, SKRouteCompletion finish) {
        finish([SKResponse text:@"ServerKit" status:200]);
    }];
    [app get:@"/hello/:name" asyncHandler:^(SKRequest *request, SKRouteCompletion finish) {
        finish([SKResponse json:@{@"hello": request.pathParameters[@"name"]}]);
    }];
    [app post:@"/echo" asyncHandler:^(SKRequest *request, SKRouteCompletion finish) {
        NSDictionary *body = request.JSONBodyObject;
        finish(body ? [SKResponse json:body] : [SKResponse text:@"Expected a JSON object" status:400]);
    }];
}
