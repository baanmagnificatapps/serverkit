#import "../Platform/SKJSON.h"
#import "SKTestResponse.h"

#import <ServerKitHTTP/SKHTTPResponse.h>

@interface SKTestResponse ()
@property (nonatomic, assign, readwrite) NSInteger statusCode;
@property (nonatomic, copy, readwrite) NSDictionary<NSString *, NSString *> *headers;
@property (nonatomic, copy, readwrite) NSArray<NSString *> *setCookieHeaderValues;
@property (nonatomic, copy, readwrite) NSData *body;
@property (nonatomic, copy, readwrite) NSString *bodyString;
@property (nonatomic, strong, readwrite, nullable) id JSONBody;
@property (nonatomic, strong, readwrite, nullable) NSError *JSONBodyError;
@end

@implementation SKTestResponse

- (instancetype)initWithHTTPResponse:(SKHTTPResponse *)response {
    self = [super init];
    if (self) {
        _statusCode = response.statusCode;
        _headers = [response.headers copy];
        _setCookieHeaderValues = [response.setCookieHeaderValues copy];
        _stream = response.stream;
        _body = [response.body copy];
        _bodyString = [[NSString alloc] initWithData:_body encoding:NSUTF8StringEncoding] ?: @"";
        if (_body.length > 0) {
            NSError *error = nil;
            id object = SKJSONObjectWithData(_body, &error);
            _JSONBody = object;
            _JSONBodyError = error;
        }
    }
    return self;
}

- (NSString *)headerValueForName:(NSString *)name {
    for (NSString *key in self.headers) {
        if ([key caseInsensitiveCompare:name] == NSOrderedSame) return self.headers[key];
    }
    return nil;
}

@end
