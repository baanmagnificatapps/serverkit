// Private HTTP/1 wire-policy helpers shared by the parser core and transport.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Host header authority: reg-name, IPv4, or bracketed IPv6, with an optional
/// decimal port. Rejects lists, userinfo, paths, and empty labels.
FOUNDATION_EXTERN BOOL SKHTTPHostIsValid(NSString * _Nullable host);
/// RFC 9110 token characters only.
FOUNDATION_EXTERN BOOL SKHTTPTokenIsValid(NSString * _Nullable token);
/// Visible ASCII, space, and horizontal tab.
FOUNDATION_EXTERN BOOL SKHTTPHeaderValueBytesAreValid(const uint8_t *bytes, size_t length);
/// Case-insensitive membership in a comma-separated token list.
FOUNDATION_EXTERN BOOL SKHTTPHeaderTokenListContains(NSString * _Nullable value, NSString *token);
/// Trimmed, non-empty members of a comma-separated list.
FOUNDATION_EXTERN NSArray<NSString *> *SKHTTPHeaderListMembers(NSString * _Nullable value);
struct sk_parser;
/// Takes ownership of validated header fields independently of the parser.
FOUNDATION_EXTERN NSDictionary<NSString *, NSString *> *SKTakeHTTPHeaders(struct sk_parser *parser);
/// Case-insensitive header lookup.
FOUNDATION_EXTERN NSString * _Nullable SKHTTPHeaderValue(NSDictionary<NSString *, NSString *> *headers,
                                                         NSString *name);
/// Canonical spelling for well-known header names, otherwise the input.
FOUNDATION_EXTERN NSString *SKHTTPCanonicalHeaderName(NSString *name);
/// Monotonic seconds, unaffected by wall-clock changes.
FOUNDATION_EXTERN NSTimeInterval SKHTTPMonotonicTime(void);

NS_ASSUME_NONNULL_END
