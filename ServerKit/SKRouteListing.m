#import "SKRoute+Internal.h"

static NSString *SKMiddlewareNames(NSArray *middleware) {
    NSMutableArray *names = [NSMutableArray array];
    for (id entry in middleware) [names addObject:NSStringFromClass([entry class])];
    return names.count ? [names componentsJoinedByString:@" -> "] : @"-";
}

NSString *SKFormatRoutes(NSArray<SKRoute *> *http, NSArray<SKRoute *> *webSockets, NSArray *middleware) {
    NSMutableArray<NSArray<NSString *> *> *rows = [NSMutableArray arrayWithObject:
        @[@"METHOD", @"PATH", @"HANDLER", @"BODY", @"MIDDLEWARE"]];
    for (SKRoute *route in http) {
        NSString *mode = route.bodyMode == SKRouteBodyModeStreaming ? @"streaming" : @"buffered";
        NSArray *chain = [middleware arrayByAddingObjectsFromArray:route.middleware];
        [rows addObject:@[route.method, route.pathPattern, route.builderName ?: @"block",
                          mode, SKMiddlewareNames(chain)]];
    }
    // Upgrades have their own authorization callback, outside HTTP middleware.
    for (SKRoute *route in webSockets) {
        [rows addObject:@[@"WS", route.pathPattern, route.builderName ?: @"block", @"upgrade", @"-"]];
    }

    NSUInteger widths[4] = {0};
    for (NSArray<NSString *> *row in rows) {
        for (NSUInteger i = 0; i < 4; i++) widths[i] = MAX(widths[i], row[i].length);
    }
    NSMutableString *table = [NSMutableString string];
    for (NSArray<NSString *> *row in rows) {
        for (NSUInteger i = 0; i < 4; i++) {
            [table appendString:[row[i] stringByPaddingToLength:widths[i] + 2 withString:@" " startingAtIndex:0]];
        }
        [table appendFormat:@"%@\n", row.lastObject];
    }
    return table;
}
