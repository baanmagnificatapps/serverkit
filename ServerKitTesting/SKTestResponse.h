#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// An immutable response returned by ServerKit's in-process test transport.
@interface SKTestResponse : NSObject

@property (nonatomic, assign, readonly) NSInteger statusCode;
@property (nonatomic, copy, readonly) NSDictionary<NSString *, NSString *> *headers;
@property (nonatomic, copy, readonly) NSArray<NSString *> *setCookieHeaderValues;
@property (nonatomic, copy, readonly) NSData *body;
@property (nonatomic, copy, readonly) NSString *bodyString;
@property (nonatomic, strong, readonly, nullable) id JSONBody;
@property (nonatomic, strong, readonly, nullable) NSError *JSONBodyError;

/// Returns a response header using a case-insensitive field-name comparison.
- (nullable NSString *)headerValueForName:(NSString *)name;

- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
