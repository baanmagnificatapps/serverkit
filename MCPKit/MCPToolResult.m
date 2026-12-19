#import "MCPToolResult.h"
#import "../Platform/SKJSON.h"

static void MCPRequireJSONObject(id object, NSString *label) {
    if (object == nil || !SKJSONObjectIsValid(object)) {
        [NSException raise:NSInvalidArgumentException
                    format:@"%@ must be a valid JSON object.", label];
    }
}

@implementation MCPToolResult

+ (instancetype)text:(NSString *)text {
    return [[self alloc] initWithContent:@[@{ @"type": @"text", @"text": text ?: @"" }]
                        structuredContent:nil
                                 metadata:nil
                                  isError:NO];
}

+ (instancetype)errorText:(NSString *)text {
    return [[self alloc] initWithContent:@[@{ @"type": @"text", @"text": text ?: @"" }]
                        structuredContent:nil
                                 metadata:nil
                                  isError:YES];
}

+ (instancetype)structuredContent:(NSDictionary<NSString *, id> *)structuredContent {
    MCPRequireJSONObject(structuredContent, @"Structured content");
    NSData *data = SKJSONDataWithObject(structuredContent, 0, NULL);
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"{}";
    return [[self alloc] initWithContent:@[@{ @"type": @"text", @"text": text }]
                        structuredContent:structuredContent
                                 metadata:nil
                                  isError:NO];
}

- (instancetype)initWithContent:(NSArray<NSDictionary<NSString *, id> *> *)content
               structuredContent:(NSDictionary<NSString *, id> *)structuredContent
                         isError:(BOOL)isError {
    return [self initWithContent:content
               structuredContent:structuredContent
                        metadata:nil
                         isError:isError];
}

- (instancetype)initWithContent:(NSArray<NSDictionary<NSString *, id> *> *)content
               structuredContent:(NSDictionary<NSString *, id> *)structuredContent
                        metadata:(NSDictionary<NSString *, id> *)metadata
                         isError:(BOOL)isError {
    MCPRequireJSONObject(content ?: @[], @"Tool result content");
    if (structuredContent != nil) {
        MCPRequireJSONObject(structuredContent, @"Structured content");
    }
    if (metadata != nil) MCPRequireJSONObject(metadata, @"Tool result metadata");

    self = [super init];
    if (self) {
        _content = [content copy] ?: @[];
        _structuredContent = [structuredContent copy];
        _metadata = [metadata copy];
        _error = isError;
    }
    return self;
}

@end
