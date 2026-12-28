#import <Foundation/Foundation.h>
#import <ServerKit/SKRouteBuilder.h>
#import <MCPKit/MCPTool.h>

@class SKRoute;

@class MCPServer;
@class SKRequest;

NS_ASSUME_NONNULL_BEGIN

/// Build a tool from a described route. Registration and authorization are
/// explicit. The supplied handler receives path and body objects where
/// declared. It never dispatches HTTP or inherits the route's middleware.
FOUNDATION_EXPORT MCPTool *SKMCPToolForRoute(SKRoute *route, NSString *name, MCPToolHandler handler);

typedef NSDictionary<NSString *, id> * _Nullable (^SKMCPContextProvider)(SKRequest *request);

/// Exposes an MCPServer through ServerKit's stateless Streamable HTTP transport.
/// POST responses use application/json; server-initiated SSE is not advertised.
@interface SKMCPHTTPAdapter : NSObject <SKRouteBuilder>

@property (nonatomic, strong, readonly) MCPServer *server;
@property (nonatomic, copy, readonly) NSString *endpointPath;

/// Exact HTTP(S) origins accepted when an Origin header is present. The secure
/// default is empty, which rejects every supplied Origin. Non-browser clients
/// that omit Origin remain supported.
@property (nonatomic, copy) NSSet<NSString *> *allowedOrigins;

/// Supplies application-approved request metadata to tool handlers. It should
/// contain an authenticated principal or tenant identifier, not raw secrets.
@property (nonatomic, copy, nullable) SKMCPContextProvider contextProvider;

- (instancetype)initWithServer:(MCPServer *)server;
- (instancetype)initWithServer:(MCPServer *)server
                   endpointPath:(NSString *)endpointPath NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END

