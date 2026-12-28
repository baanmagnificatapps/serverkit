#import "SKRoute+Internal.h"

NSArray<NSDictionary *> *SKDescribeRoutes(NSArray<SKRoute *> *http, NSArray<SKRoute *> *webSockets, NSArray *middleware) {
    NSMutableArray *rows = [NSMutableArray array];
    for (SKRoute *route in http) {
        NSMutableArray *names = [NSMutableArray array];
        for (id entry in [middleware arrayByAddingObjectsFromArray:route.middleware]) {
            [names addObject:NSStringFromClass([entry class])];
        }
        NSString *mode = route.bodyMode == SKRouteBodyModeStreaming ? @"streaming" : @"buffered";
        NSMutableDictionary *row = [@{@"method": route.method, @"path": route.pathPattern,
            @"handler": route.builderName ?: @"block", @"body": mode, @"middleware": names} mutableCopy];
        if (route.contract) row[@"contract"] = route.contract;
        [rows addObject:row];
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

NSDictionary *SKOpenAPIDocument(NSArray<SKRoute *> *routes, NSString *title, NSString *version) {
    NSMutableDictionary *paths = [NSMutableDictionary dictionary];
    NSMutableDictionary *templates = [NSMutableDictionary dictionary];
    NSArray *methods = @[@"get", @"post", @"put", @"patch", @"delete", @"head", @"options", @"trace"];
    for (SKRoute *route in routes) {
        NSString *verb = route.method.lowercaseString;
        if ([route.pathPattern isEqual:@"*"]) continue;
        if (![methods containsObject:verb])
            [NSException raise:NSInvalidArgumentException format:@"Unsupported OpenAPI method %@", verb];
        NSMutableArray *segments = [NSMutableArray array], *shape = [NSMutableArray array];
        NSMutableArray *parameters = [NSMutableArray array];
        NSMutableSet *names = [NSMutableSet set];
        for (NSString *part in route.patternSegments) {
            if ([part rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"{}?#"]].location != NSNotFound)
                [NSException raise:NSInvalidArgumentException format:@"Invalid OpenAPI path %@", route.pathPattern];
            if ([part hasPrefix:@":"]) {
                NSString *name = [part substringFromIndex:1];
                if (!name.length || [names containsObject:name])
                    [NSException raise:NSInvalidArgumentException format:@"Ambiguous parameter in %@", route.pathPattern];
                [names addObject:name];
                [segments addObject:[NSString stringWithFormat:@"{%@}", name]];
                [shape addObject:@"{}"];
                [parameters addObject:@{@"in": @"path", @"name": name, @"required": @YES,
                                        @"schema": @{@"type": @"string", @"minLength": @1}}];
            } else {
                [segments addObject:part];
                [shape addObject:part];
            }
        }
        NSString *path = [@"/" stringByAppendingString:[segments componentsJoinedByString:@"/"]];
        NSString *key = [shape componentsJoinedByString:@"/"];
        if (templates[key] && ![templates[key] isEqual:path])
            [NSException raise:NSInvalidArgumentException format:@"Use consistent parameter names for %@ and %@", templates[key], path];
        templates[key] = path;
        NSMutableDictionary *operation = [route.contract mutableCopy] ?: [NSMutableDictionary dictionary];
        if (parameters.count) operation[@"parameters"] = parameters;
        if (route.bodyMode == SKRouteBodyModeStreaming) {
            operation[@"requestBody"] = @{@"required": @YES, @"content": @{
                @"application/octet-stream": @{@"schema": @{@"type": @"string", @"format": @"binary"}}}};
        }
        if (!operation[@"responses"]) operation[@"responses"] = @{@"default": @{@"description": @"Application response"}};
        if (!paths[path]) paths[path] = [NSMutableDictionary dictionary];
        paths[path][verb] = operation;
    }
    return @{@"openapi": @"3.1.0", @"info": @{@"title": title, @"version": version}, @"paths": paths};
}
