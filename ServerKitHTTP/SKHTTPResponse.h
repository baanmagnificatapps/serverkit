#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Supply one nonempty chunk (at most 1 MiB), nil for EOF, or an error to abort.
typedef void (^SKHTTPChunkCompletion)(NSData * _Nullable data, NSError * _Nullable error);
typedef void (^SKHTTPChunkProducer)(SKHTTPChunkCompletion send);

/// One producer per response. The transport requests more only after the
/// previous chunk drains. Close callbacks can race with asynchronous work.
@interface SKHTTPResponseStream : NSObject
@property (nonatomic, copy, readonly) SKHTTPChunkProducer nextChunk;
@property (nonatomic, copy, readonly, nullable) void (^onClose)(BOOL finished);
- (instancetype)initWithNextChunk:(SKHTTPChunkProducer)nextChunk
                           onClose:(nullable void (^)(BOOL finished))onClose NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
@end

/// An immutable response returned to the HTTP transport.
@interface SKHTTPResponse : NSObject

@property (nonatomic, assign, readonly) NSInteger statusCode;
@property (nonatomic, copy, readonly) NSDictionary<NSString *, NSString *> *headers;
/// Separate values for repeated Set-Cookie fields.
@property (nonatomic, copy, readonly) NSArray<NSString *> *setCookieHeaderValues;
@property (nonatomic, copy, readonly) NSData *body;
@property (nonatomic, strong, readonly, nullable) SKHTTPResponseStream *stream;

- (instancetype)initWithStatusCode:(NSInteger)statusCode
                            headers:(NSDictionary<NSString *, NSString *> *)headers
              setCookieHeaderValues:(NSArray<NSString *> *)setCookieHeaderValues
                             stream:(SKHTTPResponseStream *)stream;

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
