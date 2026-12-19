#import "SKErrorHandler.h"
#import "SKResponse.h"

@implementation SKErrorHandler

+ (instancetype)defaultHandler {
    SKErrorHandler *handler = [[SKErrorHandler alloc] init];
    handler.block = ^SKResponse *(SKRequest *request, SKErrorKind kind, NSException *exception) {
        switch (kind) {
            case SKErrorKindBadRequest:
                return [SKResponse text:@"Bad Request" status:400];
            case SKErrorKindNotFound:
                return [SKResponse text:@"Not Found" status:404];
            case SKErrorKindPayloadTooLarge:
                return [SKResponse text:@"Payload Too Large" status:413];
            case SKErrorKindInternal:
                return [SKResponse text:@"Internal Server Error" status:500];
            case SKErrorKindServiceUnavailable:
                return [SKResponse text:@"Service Unavailable" status:503];
        }
        return [SKResponse text:@"Internal Server Error" status:500];
    };
    return handler;
}

- (SKResponse *)responseForRequest:(SKRequest *)request
                              kind:(SKErrorKind)kind
                         exception:(NSException *)exception {
    SKResponse *response = nil;
    if (self.block) {
        response = self.block(request, kind, exception);
    }
    if (response == nil) {
        response = [SKResponse text:@"Internal Server Error" status:500];
    }
    return response;
}

@end
