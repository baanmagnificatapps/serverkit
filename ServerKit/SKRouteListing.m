#import "SKRoute+Internal.h"

NSArray<NSDictionary *> *SKDescribeRoutes(NSArray<SKRoute *> *http, NSArray<SKRoute *> *webSockets, NSArray *middleware) {
    NSMutableArray *rows = [NSMutableArray array];
    for (SKRoute *route in http) {
        NSMutableArray *names = [NSMutableArray array];
        for (id entry in [middleware arrayByAddingObjectsFromArray:route.middleware]) {
            [names addObject:NSStringFromClass([entry class])];
        }
        NSString *mode = route.bodyMode == SKRouteBodyModeStreaming ? @"streaming" : @"buffered";
        [rows addObject:@{@"method": route.method, @"path": route.pathPattern, @"handler": route.builderName ?: @"block",
                          @"body": mode, @"middleware": names}];
    }
    // WebSocket upgrades have their own authorization outside HTTP middleware.
    for (SKRoute *route in webSockets) {
        [rows addObject:@{@"method": @"WS", @"path": route.pathPattern, @"handler": route.builderName ?: @"block",
                          @"body": @"upgrade", @"middleware": @[]}];
    }
    return rows;
}

NSString *SKFormatRoutes(NSArray<SKRoute *> *http, NSArray<SKRoute *> *webSockets, NSArray *middleware) {
    NSMutableArray<NSArray<NSString *> *> *rows = [NSMutableArray arrayWithObject:
        @[@"METHOD", @"PATH", @"HANDLER", @"BODY", @"MIDDLEWARE"]];
    for (NSDictionary *route in SKDescribeRoutes(http, webSockets, middleware)) {
        NSArray *names = route[@"middleware"];
        [rows addObject:@[route[@"method"], route[@"path"], route[@"handler"], route[@"body"],
                          names.count ? [names componentsJoinedByString:@" -> "] : @"-"]];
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
