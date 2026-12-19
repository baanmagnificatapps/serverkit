#import <Foundation/Foundation.h>

@class SKRequest;
@class SKResponse;

NS_ASSUME_NONNULL_BEGIN

/// The kinds of errors ServerKit routes through the error handler.
typedef NS_ENUM(NSInteger, SKErrorKind) {
    SKErrorKindBadRequest = 400,
    SKErrorKindNotFound = 404,
    SKErrorKindPayloadTooLarge = 413,
    SKErrorKindInternal = 500,
    SKErrorKindServiceUnavailable = 503,
};

/// A block that turns a routing/handler error into a response.
typedef SKResponse * _Nonnull (^SKErrorHandlerBlock)(SKRequest *request,
                                                     SKErrorKind kind,
                                                     NSException * _Nullable exception);

/// Encapsulates the 404/500 handling strategy. The default produces plain-text
/// responses; applications can replace `block` with their own.
@interface SKErrorHandler : NSObject

@property (nonatomic, copy, nullable) SKErrorHandlerBlock block;

+ (instancetype)defaultHandler;

- (SKResponse *)responseForRequest:(SKRequest *)request
                              kind:(SKErrorKind)kind
                         exception:(NSException * _Nullable)exception;

@end

NS_ASSUME_NONNULL_END
