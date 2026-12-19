#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// An immutable response returned to the HTTP transport.
@interface SKHTTPResponse : NSObject

@property (nonatomic, assign, readonly) NSInteger statusCode;
@property (nonatomic, copy, readonly) NSDictionary<NSString *, NSString *> *headers;
/// Separate values for repeated Set-Cookie fields.
@property (nonatomic, copy, readonly) NSArray<NSString *> *setCookieHeaderValues;
@property (nonatomic, copy, readonly) NSData *body;

- (instancetype)initWithStatusCode:(NSInteger)statusCode
                            headers:(NSDictionary<NSString *, NSString *> *)headers
                               body:(NSData *)body;

- (instancetype)initWithStatusCode:(NSInteger)statusCode
                            headers:(NSDictionary<NSString *, NSString *> *)headers
              setCookieHeaderValues:(NSArray<NSString *> *)setCookieHeaderValues
                               body:(NSData *)body NS_DESIGNATED_INITIALIZER;

+ (instancetype)text:(NSString *)text statusCode:(NSInteger)statusCode;

- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
