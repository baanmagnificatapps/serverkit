#import <Foundation/Foundation.h>

@class SKRoute;

NS_ASSUME_NONNULL_BEGIN

/// Matches incoming requests against a set of routes. Routes are frozen once
/// the server starts; before that point the router is only mutated by the
/// application thread.
@interface SKRouter : NSObject

@property (nonatomic, assign, readonly, getter=isFrozen) BOOL frozen;
@property (nonatomic, assign, readonly) BOOL hasStreamingRoutes;

/// Snapshot in matching order. Adding an equivalent method and path pattern
/// raises NSInvalidArgumentException, even if the parameter names differ.
@property (nonatomic, copy, readonly) NSArray<SKRoute *> *registeredRoutes;

- (void)addRoute:(SKRoute *)route;

/// Snapshot the current route table so it can be read safely from many
/// threads. The app calls this once, immediately before the server starts.
- (void)freeze;

/// Prefers fewer parameters, then the leftmost literal at the first differing
/// position. Returns the route matching `method` and `path`, or nil when nothing
/// matches. Pass nil for `parameters` to match without extracting values.
/// Invalid paths are rejected by the shared SKHTTPRequest strict path policy.
/// Accepted parameters retain their encoded spelling and remain untrusted data.
- (SKRoute * _Nullable)routeForMethod:(NSString *)method
                                 path:(NSString *)path
                           parameters:(NSMutableDictionary<NSString *, NSString *> * _Nullable)parameters;

@end

NS_ASSUME_NONNULL_END
