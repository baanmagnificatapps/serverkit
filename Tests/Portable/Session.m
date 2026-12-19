#import <ServerKit/ServerKit.h>
#include <stdio.h>
#include <string.h>

int main(int argc, char **argv) {
    @autoreleasepool {
        NSMutableData *secret = [NSMutableData dataWithLength:32];
        memset(secret.mutableBytes, 0x5a, secret.length);
        SKCookieSessionMiddleware *sessions = [[SKCookieSessionMiddleware alloc] initWithSecret:secret];
        NSDictionary *headers = argc == 2 ? @{@"Cookie": @(argv[1])} : @{};
        SKRequest *request = [[SKRequest alloc] initWithMethod:@"GET" path:@"/" pathParameters:@{}
                                              queryParameters:@{} headers:headers body:[NSData data]];
        __block SKResponse *response = nil;
        __block BOOL valid = NO;
        [sessions interceptRequest:request nextAsync:^(SKRequest *req, SKRouteCompletion finish) {
            if (argc == 1) req.session[@"fixture"] = @"test-ภาษาไทย";
            valid = [req.session[@"fixture"] isEqual:@"test-ภาษาไทย"];
            finish([SKResponse text:@"ok"]);
        } completion:^(SKResponse *result) { response = result; }];
        if (!valid || !response) return 1;
        if (argc == 1) {
            NSString *cookie = [response.setCookieHeaderValues.firstObject componentsSeparatedByString:@";"].firstObject;
            if (!cookie.length) return 1;
            puts(cookie.UTF8String);
        }
        return 0;
    }
}
