#import "MCPResource.h"
#import "../Platform/SKJSON.h"

NSString * const MCPAppResourceMIMEType = @"text/html;profile=mcp-app";

static void MCPResourceRequireJSONDictionary(NSDictionary<NSString *, id> *dictionary,
                                             NSString *label) {
    if (dictionary != nil && !SKJSONObjectIsValid(dictionary)) {
        [NSException raise:NSInvalidArgumentException
                    format:@"%@ must be a valid JSON object.", label];
    }
}

static BOOL MCPResourceValidURI(NSString *URI) {
    if (URI.length == 0 || URI.length > 2048) return NO;
    NSMutableCharacterSet *forbidden = [[NSCharacterSet whitespaceAndNewlineCharacterSet]
        mutableCopy];
    [forbidden formUnionWithCharacterSet:[NSCharacterSet controlCharacterSet]];
    if ([URI rangeOfCharacterFromSet:forbidden].location != NSNotFound) return NO;
    NSURLComponents *components = [NSURLComponents componentsWithString:URI];
    return components.scheme.length > 0;
}

static BOOL MCPResourceValidMIMEType(NSString *MIMEType) {
    if (MIMEType.length == 0 || MIMEType.length > 255) return NO;
    NSCharacterSet *forbidden = [NSCharacterSet controlCharacterSet];
    return [MIMEType rangeOfCharacterFromSet:forbidden].location == NSNotFound &&
        [MIMEType rangeOfString:@"/"].location != NSNotFound;
}

@implementation MCPResource

- (instancetype)initWithName:(NSString *)name
                        title:(NSString *)title
                          URI:(NSString *)URI
                  description:(NSString *)description
                     MIMEType:(NSString *)MIMEType
                         text:(NSString *)text
                  annotations:(NSDictionary<NSString *, id> *)annotations
                     metadata:(NSDictionary<NSString *, id> *)metadata
              contentMetadata:(NSDictionary<NSString *, id> *)contentMetadata {
    if (name.length == 0 || name.length > 128) {
        [NSException raise:NSInvalidArgumentException
                    format:@"MCP resource names must contain 1-128 characters."];
    }
    if (!MCPResourceValidURI(URI)) {
        [NSException raise:NSInvalidArgumentException
                    format:@"MCP resources require an absolute URI without whitespace or controls."];
    }
    if (!MCPResourceValidMIMEType(MIMEType)) {
        [NSException raise:NSInvalidArgumentException format:@"Invalid MCP resource MIME type."];
    }
    if (text == nil) {
        [NSException raise:NSInvalidArgumentException format:@"MCP text resources require text."];
    }
    MCPResourceRequireJSONDictionary(annotations, @"Resource annotations");
    MCPResourceRequireJSONDictionary(metadata, @"Resource metadata");
    MCPResourceRequireJSONDictionary(contentMetadata, @"Resource content metadata");

    self = [super init];
    if (self) {
        _name = [name copy];
        _title = [title copy];
        _URI = [URI copy];
        _resourceDescription = [description copy];
        _MIMEType = [MIMEType copy];
        _text = [text copy];
        _annotations = [annotations copy];
        _metadata = [metadata copy];
        _contentMetadata = [contentMetadata copy];
    }
    return self;
}

- (instancetype)initWithName:(NSString *)name
                          URI:(NSString *)URI
                     MIMEType:(NSString *)MIMEType
                         text:(NSString *)text
              contentMetadata:(NSDictionary<NSString *, id> *)contentMetadata {
    return [self initWithName:name
                        title:nil
                          URI:URI
                  description:nil
                     MIMEType:MIMEType
                         text:text
                  annotations:nil
                     metadata:nil
              contentMetadata:contentMetadata];
}

@end
