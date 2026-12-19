#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSUInteger, SKHTTPRequestBodyMode) {
    /// The body is complete and is available through `body`.
    SKHTTPRequestBodyModeBuffered = 0,
    /// Only headers have been received. Body bytes are delivered to a receiver.
    SKHTTPRequestBodyModeStreaming = 1
};

/// An immutable HTTP/1 request produced by the transport layer.
@interface SKHTTPRequest : NSObject

@property (nonatomic, copy, readonly) NSString *method;
@property (nonatomic, copy, readonly) NSString *target;
@property (nonatomic, copy, readonly) NSDictionary<NSString *, NSString *> *headers;
/// Raises NSInternalInconsistencyException for a headers-only streaming request.
@property (nonatomic, copy, readonly) NSData *body;
@property (nonatomic, assign, readonly) SKHTTPRequestBodyMode bodyMode;
/// Parsed Content-Length for streaming requests, or zero when absent.
@property (nonatomic, assign, readonly) unsigned long long declaredBodyLength;
@property (nonatomic, assign, readonly) NSUInteger HTTPMajorVersion;
@property (nonatomic, assign, readonly) NSUInteger HTTPMinorVersion;
@property (nonatomic, copy, readonly) NSString *remoteAddress;

/// Shared strict policy for incoming encoded paths (no query or fragment).
/// Rejects dot segments, repeated slashes, backslashes, encoded separators,
/// invalid UTF-8/escapes, controls, and nested percent escapes. A single
/// trailing slash, ordinary dotted names, and escaped spaces/Unicode are valid.
/// Validation never rewrites or decodes the path returned to a caller.
+ (BOOL)isValidPath:(NSString *)path;

/// Validates an origin-form target, or "*" for OPTIONS. Query text is checked
/// for wire syntax and encoded controls, separately from the strict path policy.
/// Transports must call this before dispatch; SKApplication checks it again.
+ (BOOL)isValidRequestTarget:(NSString *)target method:(NSString *)method;

- (instancetype)initWithMethod:(NSString *)method
                         target:(NSString *)target
                        headers:(NSDictionary<NSString *, NSString *> *)headers
                           body:(NSData *)body
               HTTPMajorVersion:(NSUInteger)HTTPMajorVersion
               HTTPMinorVersion:(NSUInteger)HTTPMinorVersion
                  remoteAddress:(NSString *)remoteAddress NS_DESIGNATED_INITIALIZER;

/// Creates the headers-only representation used during streaming admission.
- (instancetype)initStreamingWithMethod:(NSString *)method
                                  target:(NSString *)target
                                 headers:(NSDictionary<NSString *, NSString *> *)headers
                      declaredBodyLength:(unsigned long long)declaredBodyLength
                        HTTPMajorVersion:(NSUInteger)HTTPMajorVersion
                        HTTPMinorVersion:(NSUInteger)HTTPMinorVersion
                           remoteAddress:(NSString *)remoteAddress NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
