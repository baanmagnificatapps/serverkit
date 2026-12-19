#import "SKRequest.h"

@class SKSession;

@interface SKRequest (SKSessionPrivate)
- (void)sk_attachSession:(SKSession *)session;
@end
