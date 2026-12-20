#pragma once
#import "SKHTTPRequest.h"
#include "ServerKitCore/http.h"
#include <string.h>

// Unknown verbs still use their original, validated spelling.
typedef NS_ENUM(uint8_t, SKHTTPVerb) {
    SKVerbOther, SKVerbGET, SKVerbHEAD, SKVerbPOST, SKVerbPUT,
    SKVerbDELETE, SKVerbPATCH, SKVerbOPTIONS
};

static inline NSString *SKVerbName(SKHTTPVerb verb) {
    static NSString *const names[] = {nil, @"GET", @"HEAD", @"POST", @"PUT", @"DELETE", @"PATCH", @"OPTIONS"};
    return names[verb];
}

static inline SKHTTPVerb SKVerbForName(NSString *name) {
    for (SKHTTPVerb v = SKVerbGET; v <= SKVerbOPTIONS; v++)
        if (name == SKVerbName(v) || [name isEqualToString:SKVerbName(v)]) return v;
    return SKVerbOther;
}

static inline const char *SKVerbBytes(SKHTTPVerb verb) {
    static const char *const names[] = {NULL, "GET", "HEAD", "POST", "PUT", "DELETE", "PATCH", "OPTIONS"};
    return names[verb];
}

static inline NSString *SKWireMethod(const char *method) {
    for (SKHTTPVerb v = SKVerbGET; v <= SKVerbOPTIONS; v++)
        if (!strcmp(method, SKVerbBytes(v))) return SKVerbName(v);
    return @(method);
}

// A private, request-owned copy. No pointer into parser memory crosses admission.
typedef struct {
    SKHTTPVerb verb;
    uint8_t length;
    char path[128];
} SKVerifiedPath;

@interface SKHTTPRequest (TransportInternal)
+ (instancetype)sk_bufferedMessage:(const sk_message *)message
                           headers:(NSDictionary *)headers
                              body:(NSData *)body
                     remoteAddress:(NSString *)address;
- (const SKVerifiedPath *)sk_verifiedPath;
@end

// Only the built-in application opts out of constructing an admission snapshot.
@protocol SKHTTPBufferedDelegate <NSObject>
- (BOOL)sk_buffersAllRequests;
@end
