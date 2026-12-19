#import "VKFileTemplateRenderer.h"
#import "../Platform/SKJSON.h"

#import <errno.h>
#import <fcntl.h>
#import <sys/stat.h>
#import <unistd.h>

NSString * const VKTemplateRendererErrorDomain = @"VKTemplateRendererErrorDomain";

typedef NS_ENUM(NSUInteger, VKHTMLContext) {
    VKHTMLContextText = 0,
    VKHTMLContextTag,
    VKHTMLContextComment,
    VKHTMLContextBogusComment,
    VKHTMLContextScript,
    VKHTMLContextJSONScript,
    VKHTMLContextStyle,
    VKHTMLContextRawText
};

typedef NS_ENUM(NSUInteger, VKHTMLTagState) {
    VKHTMLTagStateName = 0,
    VKHTMLTagStateBeforeAttributeName,
    VKHTMLTagStateAttributeName,
    VKHTMLTagStateAfterAttributeName,
    VKHTMLTagStateBeforeAttributeValue,
    VKHTMLTagStateAttributeValueQuoted,
    VKHTMLTagStateAttributeValueUnquoted,
    VKHTMLTagStateAfterAttributeValueQuoted
};

@interface VKHTMLScanner : NSObject
@property (nonatomic, assign) VKHTMLContext context;
@property (nonatomic, assign) VKHTMLTagState tagState;
@property (nonatomic, assign) unichar quote;
@property (nonatomic, assign) BOOL commentStart;
@property (nonatomic, strong) NSMutableString *tag;
@property (nonatomic, copy) NSString *rawTextEndName;
@property (nonatomic, assign) BOOL containsInlineExecutableScript;
- (void)consumeString:(NSString *)string;
@end

@interface VKRenderState : NSObject
@property (nonatomic, strong) NSMutableString *output;
@property (nonatomic, copy) NSDictionary<NSString *, id> *rootLocals;
@property (nonatomic, strong) NSMutableArray<NSString *> *partialStack;
@property (nonatomic, assign) NSUInteger renderedBytes;
@property (nonatomic, assign) NSUInteger loopIterations;
@property (nonatomic, assign) NSUInteger maximumRenderedBytes;
@property (nonatomic, assign) NSUInteger maximumLoopIterations;
@property (nonatomic, assign) NSUInteger maximumNestingDepth;
@end

@implementation VKRenderState
@end

@interface VKFileTemplateRenderer ()
@property (nonatomic, copy, readwrite) NSString *viewsDirectory;
@property (nonatomic, assign) int viewsDirectoryDescriptor;
@end

@implementation VKFileTemplateRenderer

- (instancetype)initWithViewsDirectory:(NSString *)viewsDirectory {
    if (viewsDirectory.length == 0) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Views directory cannot be empty."];
    }

    NSString *resolved =
        [[viewsDirectory stringByStandardizingPath] stringByResolvingSymlinksInPath];
    int descriptor = open(resolved.fileSystemRepresentation,
                          O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (descriptor < 0) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Views directory cannot be opened safely: %@", resolved];
    }

    self = [super init];
    if (self) {
        _viewsDirectory = [resolved copy];
        _viewsDirectoryDescriptor = descriptor;
        _maximumTemplateBytes = 256 * 1024;
        _maximumRenderedBytes = 2 * 1024 * 1024;
        _maximumLoopIterations = 10000;
        _maximumNestingDepth = 16;
    } else {
        close(descriptor);
    }
    return self;
}

- (void)dealloc {
    if (_viewsDirectoryDescriptor >= 0) {
        close(_viewsDirectoryDescriptor);
        _viewsDirectoryDescriptor = -1;
    }
}

- (NSString *)renderTemplateNamed:(NSString *)templateName
                           locals:(NSDictionary<NSString *,id> *)locals
                            error:(NSError **)error {
    NSString *normalizedName = [self normalizedTemplateName:templateName error:error];
    if (normalizedName == nil) {
        return nil;
    }
    NSString *template = [self readTemplateNamed:normalizedName error:error];
    if (template == nil) {
        return nil;
    }

    VKRenderState *state = [[VKRenderState alloc] init];
    state.output = [NSMutableString string];
    state.rootLocals = [locals copy] ?: @{};
    state.partialStack = [NSMutableArray arrayWithObject:normalizedName];
    state.maximumRenderedBytes = self.maximumRenderedBytes;
    state.maximumLoopIterations = self.maximumLoopIterations;
    state.maximumNestingDepth = self.maximumNestingDepth;

    VKHTMLScanner *scanner = [[VKHTMLScanner alloc] init];
    NSArray<NSDictionary<NSString *, id> *> *scopes = @[ state.rootLocals ];
    if (![self renderString:template
                     scopes:scopes
                      depth:0
                    scanner:scanner
                      state:state
                      error:error]) {
        return nil;
    }
    if (scanner.context != VKHTMLContextText) {
        if (error != NULL) {
            *error = [self errorWithCode:VKTemplateRendererErrorInvalidSyntax
                             description:@"Template ended inside an HTML tag, comment, script, or style block."];
        }
        return nil;
    }
    return [state.output copy];
}

+ (NSString *)escapeHTMLString:(NSString *)string {
    NSMutableString *escaped = [NSMutableString stringWithString:string ?: @""];
    [escaped replaceOccurrencesOfString:@"&" withString:@"&amp;"
                                options:0 range:NSMakeRange(0, escaped.length)];
    [escaped replaceOccurrencesOfString:@"<" withString:@"&lt;"
                                options:0 range:NSMakeRange(0, escaped.length)];
    [escaped replaceOccurrencesOfString:@">" withString:@"&gt;"
                                options:0 range:NSMakeRange(0, escaped.length)];
    [escaped replaceOccurrencesOfString:@"\"" withString:@"&quot;"
                                options:0 range:NSMakeRange(0, escaped.length)];
    [escaped replaceOccurrencesOfString:@"'" withString:@"&#39;"
                                options:0 range:NSMakeRange(0, escaped.length)];
    return escaped;
}

- (BOOL)renderString:(NSString *)template
              scopes:(NSArray<NSDictionary<NSString *, id> *> *)scopes
               depth:(NSUInteger)depth
             scanner:(VKHTMLScanner *)scanner
               state:(VKRenderState *)state
               error:(NSError **)error {
    NSUInteger cursor = 0;
    while (cursor < template.length) {
        NSRange remaining = NSMakeRange(cursor, template.length - cursor);
        NSRange opening = [template rangeOfString:@"{{" options:0 range:remaining];
        if (opening.location == NSNotFound) {
            return [self appendLiteral:[template substringFromIndex:cursor]
                               scanner:scanner state:state error:error];
        }
        NSString *literal =
            [template substringWithRange:NSMakeRange(cursor, opening.location - cursor)];
        if (![self appendLiteral:literal scanner:scanner state:state error:error]) {
            return NO;
        }

        NSUInteger tokenStart = NSMaxRange(opening);
        NSRange tokenSearch = NSMakeRange(tokenStart, template.length - tokenStart);
        NSRange closing = [template rangeOfString:@"}}" options:0 range:tokenSearch];
        if (closing.location == NSNotFound) {
            if (error != NULL) {
                *error = [self errorWithCode:VKTemplateRendererErrorInvalidSyntax
                                 description:@"Template contains an unterminated directive."];
            }
            return NO;
        }

        NSString *token = [[template substringWithRange:
            NSMakeRange(tokenStart, closing.location - tokenStart)]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSUInteger afterToken = NSMaxRange(closing);
        if ([token hasPrefix:@"#each "]) {
            if (scanner.context != VKHTMLContextText) {
                return [self rejectUnsafeDirective:token error:error];
            }
            NSString *path = [[token substringFromIndex:6]
                stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            NSRange bodyRange = NSMakeRange(0, 0);
            NSRange elseRange = NSMakeRange(NSNotFound, 0);
            NSUInteger blockEnd = 0;
            if (![self findEachBlockInTemplate:template
                                     fromIndex:afterToken
                                     bodyRange:&bodyRange
                                     elseRange:&elseRange
                                      endIndex:&blockEnd
                                         error:error]) {
                return NO;
            }
            if (![self renderEachPath:path
                             template:template
                            bodyRange:bodyRange
                            elseRange:elseRange
                               scopes:scopes
                                depth:depth
                                state:state
                                error:error]) {
                return NO;
            }
            cursor = blockEnd;
            continue;
        }
        if ([token isEqualToString:@"/each"] || [token isEqualToString:@"else"]) {
            if (error != NULL) {
                *error = [self errorWithCode:VKTemplateRendererErrorInvalidSyntax
                                 description:@"Template contains an unmatched loop directive."];
            }
            return NO;
        }
        if ([token hasPrefix:@">"]) {
            if (scanner.context != VKHTMLContextText) {
                return [self rejectUnsafeDirective:token error:error];
            }
            NSString *name = [[token substringFromIndex:1]
                stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (![self renderPartialNamed:name scopes:scopes depth:depth
                                    state:state error:error]) {
                return NO;
            }
            cursor = afterToken;
            continue;
        }
        if ([token hasPrefix:@"json "]) {
            if (scanner.context != VKHTMLContextJSONScript) {
                return [self rejectUnsafeDirective:token error:error];
            }
            NSString *path = [[token substringFromIndex:5]
                stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            BOOL validPath = NO;
            id value = [self valueForPath:path scopes:scopes valid:&validPath];
            if (!validPath) {
                if (error != NULL) {
                    *error = [self errorWithCode:VKTemplateRendererErrorInvalidSyntax
                                     description:@"JSON value path is invalid."];
                }
                return NO;
            }
            if (![self appendJSONValue:value ?: [NSNull null] state:state error:error]) {
                return NO;
            }
            cursor = afterToken;
            continue;
        }
        if (scanner.context != VKHTMLContextText) {
            return [self rejectUnsafeDirective:token error:error];
        }
        BOOL validPath = NO;
        id value = [self valueForPath:token scopes:scopes valid:&validPath];
        if (!validPath) {
            if (error != NULL) {
                *error = [self errorWithCode:VKTemplateRendererErrorInvalidSyntax
                                 description:@"Template variable path is invalid."];
            }
            return NO;
        }
        NSString *stringValue = nil;
        if (value == nil || value == [NSNull null]) {
            stringValue = @"";
        } else if ([value isKindOfClass:[NSString class]]) {
            stringValue = value;
        } else if ([value isKindOfClass:[NSNumber class]]) {
            stringValue = [(NSNumber *)value stringValue];
        } else {
            if (error != NULL) {
                *error = [self errorWithCode:VKTemplateRendererErrorInvalidValue
                                 description:@"HTML values must be strings, numbers, or null."];
            }
            return NO;
        }
        if (![self appendEscapedString:stringValue state:state error:error]) {
            return NO;
        }
        cursor = afterToken;
    }
    return YES;
}

- (BOOL)findEachBlockInTemplate:(NSString *)template
                      fromIndex:(NSUInteger)fromIndex
                      bodyRange:(NSRange *)bodyRange
                      elseRange:(NSRange *)elseRange
                       endIndex:(NSUInteger *)endIndex
                          error:(NSError **)error {
    NSUInteger cursor = fromIndex;
    NSUInteger depth = 1;
    NSRange elseTokenRange = NSMakeRange(NSNotFound, 0);
    while (cursor < template.length) {
        NSRange opening = [template rangeOfString:@"{{" options:0
                                            range:NSMakeRange(cursor, template.length - cursor)];
        if (opening.location == NSNotFound) {
            break;
        }
        NSUInteger tokenStart = NSMaxRange(opening);
        NSRange closing = [template rangeOfString:@"}}" options:0
                                            range:NSMakeRange(tokenStart, template.length - tokenStart)];
        if (closing.location == NSNotFound) {
            break;
        }
        NSString *token = [[template substringWithRange:
            NSMakeRange(tokenStart, closing.location - tokenStart)]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([token hasPrefix:@"#each "]) {
            depth += 1;
        } else if ([token isEqualToString:@"/each"]) {
            depth -= 1;
            if (depth == 0) {
                NSUInteger bodyEnd = elseTokenRange.location == NSNotFound
                    ? opening.location : elseTokenRange.location;
                *bodyRange = NSMakeRange(fromIndex, bodyEnd - fromIndex);
                if (elseTokenRange.location != NSNotFound) {
                    NSUInteger elseStart = NSMaxRange(elseTokenRange);
                    *elseRange = NSMakeRange(elseStart, opening.location - elseStart);
                }
                *endIndex = NSMaxRange(closing);
                return YES;
            }
        } else if ([token isEqualToString:@"else"] && depth == 1) {
            if (elseTokenRange.location != NSNotFound) {
                if (error != NULL) {
                    *error = [self errorWithCode:VKTemplateRendererErrorInvalidSyntax
                                     description:@"A loop may contain only one else block."];
                }
                return NO;
            }
            elseTokenRange = NSMakeRange(opening.location, NSMaxRange(closing) - opening.location);
        }
        cursor = NSMaxRange(closing);
    }
    if (error != NULL) {
        *error = [self errorWithCode:VKTemplateRendererErrorInvalidSyntax
                         description:@"Template contains an unterminated each block."];
    }
    return NO;
}

- (BOOL)renderEachPath:(NSString *)path
              template:(NSString *)template
             bodyRange:(NSRange)bodyRange
             elseRange:(NSRange)elseRange
                scopes:(NSArray<NSDictionary<NSString *, id> *> *)scopes
                 depth:(NSUInteger)depth
                 state:(VKRenderState *)state
                 error:(NSError **)error {
    if (depth >= state.maximumNestingDepth) {
        if (error != NULL) {
            *error = [self errorWithCode:VKTemplateRendererErrorNestingLimitExceeded
                             description:@"Template nesting limit was exceeded."];
        }
        return NO;
    }
    BOOL validPath = NO;
    id value = [self valueForPath:path scopes:scopes valid:&validPath];
    if (!validPath) {
        if (error != NULL) {
            *error = [self errorWithCode:VKTemplateRendererErrorInvalidSyntax
                             description:@"Loop collection path is invalid."];
        }
        return NO;
    }
    NSArray *items = nil;
    if (value == nil || value == [NSNull null]) {
        items = @[];
    } else if ([value isKindOfClass:[NSArray class]]) {
        items = value;
    } else {
        if (error != NULL) {
            *error = [self errorWithCode:VKTemplateRendererErrorInvalidValue
                             description:@"Each blocks can iterate only NSArray values."];
        }
        return NO;
    }

    if (items.count == 0) {
        if (elseRange.location == NSNotFound) {
            return YES;
        }
        return [self renderIsolatedString:[template substringWithRange:elseRange]
                                  scopes:scopes depth:depth + 1 state:state error:error];
    }
    if (items.count > state.maximumLoopIterations - MIN(state.loopIterations,
                                                        state.maximumLoopIterations)) {
        if (error != NULL) {
            *error = [self errorWithCode:VKTemplateRendererErrorLoopLimitExceeded
                             description:@"Aggregate loop iteration limit was exceeded."];
        }
        return NO;
    }
    state.loopIterations += items.count;
    NSString *body = [template substringWithRange:bodyRange];
    NSUInteger index = 0;
    for (id item in items) {
        NSMutableDictionary<NSString *, id> *scope = [NSMutableDictionary dictionary];
        if ([item isKindOfClass:[NSDictionary class]]) {
            [scope addEntriesFromDictionary:item];
        }
        scope[@"this"] = item ?: [NSNull null];
        scope[@"@index"] = @(index);
        NSArray *nestedScopes = [scopes arrayByAddingObject:[scope copy]];
        if (![self renderIsolatedString:body scopes:nestedScopes depth:depth + 1
                                  state:state error:error]) {
            return NO;
        }
        index += 1;
    }
    return YES;
}

- (BOOL)renderPartialNamed:(NSString *)name
                    scopes:(NSArray<NSDictionary<NSString *, id> *> *)scopes
                     depth:(NSUInteger)depth
                     state:(VKRenderState *)state
                     error:(NSError **)error {
    if (depth >= state.maximumNestingDepth) {
        if (error != NULL) {
            *error = [self errorWithCode:VKTemplateRendererErrorNestingLimitExceeded
                             description:@"Template nesting limit was exceeded."];
        }
        return NO;
    }
    NSString *normalizedName = [self normalizedTemplateName:name error:error];
    if (normalizedName == nil) {
        return NO;
    }
    if ([state.partialStack containsObject:normalizedName]) {
        if (error != NULL) {
            *error = [self errorWithCode:VKTemplateRendererErrorInvalidSyntax
                             description:@"Template partial cycle detected."];
        }
        return NO;
    }
    NSString *partial = [self readTemplateNamed:normalizedName error:error];
    if (partial == nil) {
        return NO;
    }
    [state.partialStack addObject:normalizedName];
    BOOL rendered = [self renderIsolatedString:partial scopes:scopes depth:depth + 1
                                         state:state error:error];
    [state.partialStack removeLastObject];
    return rendered;
}

- (BOOL)renderIsolatedString:(NSString *)template
                      scopes:(NSArray<NSDictionary<NSString *, id> *> *)scopes
                       depth:(NSUInteger)depth
                       state:(VKRenderState *)state
                       error:(NSError **)error {
    VKHTMLScanner *scanner = [[VKHTMLScanner alloc] init];
    if (![self renderString:template scopes:scopes depth:depth scanner:scanner
                      state:state error:error]) {
        return NO;
    }
    if (scanner.context != VKHTMLContextText) {
        if (error != NULL) {
            *error = [self errorWithCode:VKTemplateRendererErrorInvalidSyntax
                             description:@"A loop body or partial must contain a complete HTML fragment."];
        }
        return NO;
    }
    return YES;
}

- (BOOL)appendLiteral:(NSString *)literal
               scanner:(VKHTMLScanner *)scanner
                 state:(VKRenderState *)state
                 error:(NSError **)error {
    if (![self appendOutputString:literal state:state error:error]) {
        return NO;
    }
    [scanner consumeString:literal];
    if (scanner.containsInlineExecutableScript) {
        if (error != NULL) {
            *error = [self errorWithCode:VKTemplateRendererErrorUnsafeContext
                             description:@"Inline executable scripts are not permitted; use an external script file."];
        }
        return NO;
    }
    return YES;
}

- (BOOL)appendEscapedString:(NSString *)string
                       state:(VKRenderState *)state
                       error:(NSError **)error {
    NSUInteger rawBytes = [string lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    NSUInteger remaining = state.renderedBytes < state.maximumRenderedBytes
        ? state.maximumRenderedBytes - state.renderedBytes : 0;
    if (rawBytes > remaining) {
        if (error != NULL) {
            *error = [self errorWithCode:VKTemplateRendererErrorOutputTooLarge
                             description:@"Rendered output exceeds the configured size limit."];
        }
        return NO;
    }
    return [self appendOutputString:[[self class] escapeHTMLString:string]
                              state:state error:error];
}

- (BOOL)appendJSONValue:(id)value
                   state:(VKRenderState *)state
                   error:(NSError **)error {
    if (!SKJSONValueIsValid(value)) {
        if (error != NULL) {
            *error = [self errorWithCode:VKTemplateRendererErrorInvalidValue
                             description:@"Value is not valid JSON."];
        }
        return NO;
    }
    NSError *JSONError = nil;
    NSData *data = nil;
    @try {
        data = SKJSONDataWithValue(value, 0, &JSONError);
    } @catch (NSException *exception) {
        if (error != NULL) {
            *error = [self errorWithCode:VKTemplateRendererErrorInvalidValue
                             description:@"Value could not be encoded as JSON."];
        }
        return NO;
    }
    if (data == nil) {
        if (error != NULL) {
            *error = [self errorWithCode:VKTemplateRendererErrorInvalidValue
                             description:JSONError.localizedDescription ?: @"Value is not valid JSON."];
        }
        return NO;
    }
    NSMutableString *JSON = [[[NSString alloc] initWithData:data
                                                  encoding:NSUTF8StringEncoding] mutableCopy];
    [JSON replaceOccurrencesOfString:@"<" withString:@"\\u003C"
                             options:0 range:NSMakeRange(0, JSON.length)];
    [JSON replaceOccurrencesOfString:@">" withString:@"\\u003E"
                             options:0 range:NSMakeRange(0, JSON.length)];
    [JSON replaceOccurrencesOfString:@"&" withString:@"\\u0026"
                             options:0 range:NSMakeRange(0, JSON.length)];
    [JSON replaceOccurrencesOfString:@"\u2028" withString:@"\\u2028"
                             options:0 range:NSMakeRange(0, JSON.length)];
    [JSON replaceOccurrencesOfString:@"\u2029" withString:@"\\u2029"
                             options:0 range:NSMakeRange(0, JSON.length)];
    return [self appendOutputString:JSON state:state error:error];
}

- (BOOL)appendOutputString:(NSString *)string
                      state:(VKRenderState *)state
                      error:(NSError **)error {
    NSUInteger bytes = [string lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    if (bytes > state.maximumRenderedBytes ||
        state.renderedBytes > state.maximumRenderedBytes - bytes) {
        if (error != NULL) {
            *error = [self errorWithCode:VKTemplateRendererErrorOutputTooLarge
                             description:@"Rendered output exceeds the configured size limit."];
        }
        return NO;
    }
    [state.output appendString:string];
    state.renderedBytes += bytes;
    return YES;
}

- (BOOL)rejectUnsafeDirective:(NSString *)directive error:(NSError **)error {
    if (error != NULL) {
        NSString *description = [NSString stringWithFormat:
            @"Dynamic directive '{{%@}}' is not permitted in this HTML context.", directive];
        *error = [self errorWithCode:VKTemplateRendererErrorUnsafeContext
                         description:description];
    }
    return NO;
}

- (NSString *)readTemplateNamed:(NSString *)normalizedName error:(NSError **)error {
    NSArray<NSString *> *components = normalizedName.pathComponents;
    int descriptor = dup(self.viewsDirectoryDescriptor);
    if (descriptor < 0) {
        if (error != NULL) {
            *error = [self errorWithCode:VKTemplateRendererErrorReadFailed
                             description:@"Could not access the views directory."];
        }
        return nil;
    }

    for (NSUInteger index = 0; index < components.count; index += 1) {
        BOOL finalComponent = index + 1 == components.count;
        int flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW;
        if (!finalComponent) {
            flags |= O_DIRECTORY;
        }
        int nextDescriptor = openat(descriptor,
                                    components[index].fileSystemRepresentation,
                                    flags);
        int savedErrno = errno;
        close(descriptor);
        descriptor = nextDescriptor;
        if (descriptor < 0) {
            if (error != NULL) {
                VKTemplateRendererErrorCode code =
                    savedErrno == ENOENT
                        ? VKTemplateRendererErrorTemplateNotFound
                        : (savedErrno == ELOOP
                            ? VKTemplateRendererErrorInvalidTemplateName
                            : VKTemplateRendererErrorReadFailed);
                NSString *description =
                    savedErrno == ELOOP
                        ? @"Template symlinks are not permitted."
                        : (savedErrno == ENOENT
                            ? @"Template was not found."
                            : @"Template could not be opened safely.");
                *error = [self errorWithCode:code description:description];
            }
            return nil;
        }
    }

    struct stat attributes;
    if (fstat(descriptor, &attributes) != 0 || !S_ISREG(attributes.st_mode)) {
        close(descriptor);
        if (error != NULL) {
            *error = [self errorWithCode:VKTemplateRendererErrorReadFailed
                             description:@"Template must be a regular file."];
        }
        return nil;
    }
    if (attributes.st_size < 0 ||
        (uint64_t)attributes.st_size > (uint64_t)self.maximumTemplateBytes) {
        close(descriptor);
        if (error != NULL) {
            *error = [self errorWithCode:VKTemplateRendererErrorTemplateTooLarge
                             description:@"Template exceeds the configured size limit."];
        }
        return nil;
    }

    NSMutableData *data =
        [NSMutableData dataWithCapacity:(NSUInteger)attributes.st_size];
    uint8_t buffer[8192];
    while (YES) {
        ssize_t count = read(descriptor, buffer, sizeof(buffer));
        if (count < 0 && errno == EINTR) {
            continue;
        }
        if (count < 0) {
            close(descriptor);
            if (error != NULL) {
                *error = [self errorWithCode:VKTemplateRendererErrorReadFailed
                                 description:@"Could not read template."];
            }
            return nil;
        }
        if (count == 0) {
            break;
        }
        if ((NSUInteger)count > self.maximumTemplateBytes ||
            data.length > self.maximumTemplateBytes - (NSUInteger)count) {
            close(descriptor);
            if (error != NULL) {
                *error = [self errorWithCode:VKTemplateRendererErrorTemplateTooLarge
                                 description:@"Template exceeds the configured size limit."];
            }
            return nil;
        }
        [data appendBytes:buffer length:(NSUInteger)count];
    }
    close(descriptor);

    NSString *template = [[NSString alloc] initWithData:data
                                               encoding:NSUTF8StringEncoding];
    if (template == nil) {
        if (error != NULL) {
            *error = [self errorWithCode:VKTemplateRendererErrorReadFailed
                             description:@"Template is not valid UTF-8."];
        }
        return nil;
    }
    return template;
}

- (NSString *)normalizedTemplateName:(NSString *)templateName
                                error:(NSError **)error {
    if (![self templateNameIsSafe:templateName]) {
        if (error != NULL) {
            *error = [self errorWithCode:VKTemplateRendererErrorInvalidTemplateName
                             description:@"Template name is not safe."];
        }
        return nil;
    }
    return templateName.pathExtension.length == 0
        ? [templateName stringByAppendingPathExtension:@"html"]
        : templateName;
}

- (BOOL)templateNameIsSafe:(NSString *)templateName {
    if (templateName.length == 0 ||
        templateName.isAbsolutePath ||
        [templateName rangeOfString:@"\0"].location != NSNotFound) {
        return NO;
    }
    for (NSString *component in templateName.pathComponents) {
        if ([component isEqualToString:@".."] ||
            [component isEqualToString:@"."] ||
            [component hasPrefix:@"."] ||
            [component rangeOfString:@":"].location != NSNotFound) {
            return NO;
        }
    }
    return YES;
}

- (id)valueForPath:(NSString *)path
            scopes:(NSArray<NSDictionary<NSString *, id> *> *)scopes
             valid:(BOOL *)valid {
    NSArray<NSString *> *components = [path componentsSeparatedByString:@"."];
    BOOL pathIsValid = components.count > 0;
    for (NSString *component in components) {
        if (![self templatePathComponentIsSafe:component]) {
            pathIsValid = NO;
            break;
        }
    }
    if (valid != NULL) {
        *valid = pathIsValid;
    }
    if (!pathIsValid) {
        return nil;
    }

    NSString *first = components.firstObject;
    id value = nil;
    BOOL found = NO;
    for (NSDictionary<NSString *, id> *scope in [scopes reverseObjectEnumerator]) {
        value = scope[first];
        if (value != nil) {
            found = YES;
            break;
        }
    }
    if (!found) {
        return nil;
    }
    for (NSUInteger index = 1; index < components.count; index += 1) {
        if (![value isKindOfClass:[NSDictionary class]]) {
            return nil;
        }
        value = ((NSDictionary *)value)[components[index]];
        if (value == nil) {
            return nil;
        }
    }
    return value;
}

- (BOOL)templatePathComponentIsSafe:(NSString *)component {
    if ([component isEqualToString:@"this"] ||
        [component isEqualToString:@"@index"]) {
        return YES;
    }
    if (component.length == 0) {
        return NO;
    }
    NSCharacterSet *firstCharacters =
        [NSCharacterSet characterSetWithCharactersInString:
            @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_"];
    NSCharacterSet *remainingCharacters =
        [NSCharacterSet characterSetWithCharactersInString:
            @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_0123456789-"];
    if (![firstCharacters characterIsMember:[component characterAtIndex:0]]) {
        return NO;
    }
    return [component rangeOfCharacterFromSet:[remainingCharacters invertedSet]].location
        == NSNotFound;
}

- (NSError *)errorWithCode:(VKTemplateRendererErrorCode)code
               description:(NSString *)description {
    return [NSError errorWithDomain:VKTemplateRendererErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: description}];
}

@end

static BOOL VKStringHasPrefixAtIndex(NSString *string,
                                     NSString *prefix,
                                     NSUInteger index,
                                     NSStringCompareOptions options) {
    if (index > string.length || prefix.length > string.length - index) {
        return NO;
    }
    return [string compare:prefix
                   options:options
                     range:NSMakeRange(index, prefix.length)] == NSOrderedSame;
}

static BOOL VKIsHTMLWhitespace(unichar character) {
    return character == ' ' || character == '\t' || character == '\n' ||
        character == '\r' || character == '\f';
}

static BOOL VKScriptTagCarriesJSON(NSString *tag) {
    NSString *lowercase = tag.lowercaseString;
    NSString *prefix = @"<script";
    if (![lowercase hasPrefix:prefix]) {
        return NO;
    }

    NSUInteger index = prefix.length;
    BOOL foundType = NO;
    NSString *typeValue = nil;
    BOOL typeWasQuoted = NO;
    while (index < lowercase.length) {
        while (index < lowercase.length &&
               VKIsHTMLWhitespace([lowercase characterAtIndex:index])) {
            index += 1;
        }
        if (index >= lowercase.length || [lowercase characterAtIndex:index] == '>') {
            break;
        }
        if ([lowercase characterAtIndex:index] == '/') {
            index += 1;
            continue;
        }

        NSUInteger nameStart = index;
        while (index < lowercase.length) {
            unichar character = [lowercase characterAtIndex:index];
            if (VKIsHTMLWhitespace(character) || character == '=' ||
                character == '/' || character == '>') {
                break;
            }
            index += 1;
        }
        if (index == nameStart) {
            return NO;
        }
        NSString *name = [lowercase substringWithRange:
            NSMakeRange(nameStart, index - nameStart)];
        while (index < lowercase.length &&
               VKIsHTMLWhitespace([lowercase characterAtIndex:index])) {
            index += 1;
        }

        NSString *value = @"";
        BOOL quoted = NO;
        if (index < lowercase.length && [lowercase characterAtIndex:index] == '=') {
            index += 1;
            while (index < lowercase.length &&
                   VKIsHTMLWhitespace([lowercase characterAtIndex:index])) {
                index += 1;
            }
            if (index >= lowercase.length) {
                return NO;
            }
            unichar quote = [lowercase characterAtIndex:index];
            if (quote == '"' || quote == '\'') {
                quoted = YES;
                index += 1;
                NSUInteger valueStart = index;
                while (index < lowercase.length &&
                       [lowercase characterAtIndex:index] != quote) {
                    index += 1;
                }
                if (index >= lowercase.length) {
                    return NO;
                }
                value = [lowercase substringWithRange:
                    NSMakeRange(valueStart, index - valueStart)];
                index += 1;
            } else {
                NSUInteger valueStart = index;
                while (index < lowercase.length) {
                    unichar character = [lowercase characterAtIndex:index];
                    if (VKIsHTMLWhitespace(character) || character == '>') {
                        break;
                    }
                    index += 1;
                }
                value = [lowercase substringWithRange:
                    NSMakeRange(valueStart, index - valueStart)];
            }
        }

        if ([name isEqualToString:@"type"] && !foundType) {
            foundType = YES;
            typeValue = value;
            typeWasQuoted = quoted;
        }
    }
    return foundType && typeWasQuoted &&
        [typeValue isEqualToString:@"application/json"];
}

static BOOL VKEndTagStartsAtIndex(NSString *string,
                                   NSString *name,
                                   NSUInteger index) {
    NSString *prefix = [@"</" stringByAppendingString:name];
    if (!VKStringHasPrefixAtIndex(string, prefix, index, NSCaseInsensitiveSearch)) {
        return NO;
    }
    NSUInteger nextIndex = index + prefix.length;
    if (nextIndex >= string.length) {
        return YES;
    }
    unichar next = [string characterAtIndex:nextIndex];
    return next == '>' || next == '/' || VKIsHTMLWhitespace(next);
}

static BOOL VKIsASCIIAlpha(unichar character) {
    return (character >= 'a' && character <= 'z') ||
        (character >= 'A' && character <= 'Z');
}

// Elements whose content the HTML5 tokenizer reads as raw text or RCDATA
// until the matching end tag. Dynamic values are never permitted inside
// them. plaintext has no end tag (NSNull).
static id VKRawTextEndNameForElement(NSString *name) {
    static NSString * const rawTextElements[] = {
        @"title", @"textarea", @"iframe", @"noembed", @"noframes", @"noscript", @"xmp"
    };
    if ([name isEqualToString:@"plaintext"]) {
        return [NSNull null];
    }
    for (size_t i = 0; i < sizeof(rawTextElements) / sizeof(rawTextElements[0]); i++) {
        if ([name isEqualToString:rawTextElements[i]]) {
            return rawTextElements[i];
        }
    }
    return nil;
}

@implementation VKHTMLScanner

- (instancetype)init {
    self = [super init];
    if (self) {
        _context = VKHTMLContextText;
        _tag = [NSMutableString string];
    }
    return self;
}

- (void)beginTag:(NSString *)opening {
    self.context = VKHTMLContextTag;
    self.tagState = VKHTMLTagStateName;
    self.quote = 0;
    [self.tag setString:opening];
}

// Follows the HTML5 tokenizer's data, tag-open, comment and attribute states
// closely enough that the scanner never believes it is in text while a
// browser is inside a comment, tag, attribute, script, or raw-text element.
// Where the next character is not available (the literal ends at a template
// directive), the scanner stays out of the text context so the directive is
// rejected.
- (void)consumeString:(NSString *)string {
    NSUInteger index = 0;
    NSUInteger length = string.length;
    while (index < length) {
        unichar character = [string characterAtIndex:index];
        switch (self.context) {
        case VKHTMLContextText: {
            if (character != '<') {
                index += 1;
                break;
            }
            if (VKStringHasPrefixAtIndex(string, @"<!--", index, 0)) {
                self.context = VKHTMLContextComment;
                self.commentStart = YES;
                index += 4;
            } else if (VKStringHasPrefixAtIndex(string, @"<!", index, 0) ||
                       VKStringHasPrefixAtIndex(string, @"<?", index, 0)) {
                // DOCTYPE, CDATA outside foreign content, processing
                // instructions and other markup declarations end at '>'.
                self.context = VKHTMLContextBogusComment;
                index += 2;
            } else if (VKStringHasPrefixAtIndex(string, @"</", index, 0)) {
                if (index + 2 >= length || VKIsASCIIAlpha([string characterAtIndex:index + 2])) {
                    [self beginTag:@"</"];
                    index += 2;
                } else if ([string characterAtIndex:index + 2] == '>') {
                    index += 3;
                } else {
                    self.context = VKHTMLContextBogusComment;
                    index += 2;
                }
            } else if (index + 1 >= length || VKIsASCIIAlpha([string characterAtIndex:index + 1])) {
                [self beginTag:@"<"];
                index += 1;
            } else {
                index += 1;
            }
            break;
        }
        case VKHTMLContextComment: {
            if (self.commentStart) {
                self.commentStart = NO;
                if (character == '>') {
                    self.context = VKHTMLContextText;
                    index += 1;
                    break;
                }
                if (VKStringHasPrefixAtIndex(string, @"->", index, 0)) {
                    self.context = VKHTMLContextText;
                    index += 2;
                    break;
                }
            }
            if (VKStringHasPrefixAtIndex(string, @"-->", index, 0)) {
                self.context = VKHTMLContextText;
                index += 3;
            } else if (VKStringHasPrefixAtIndex(string, @"--!>", index, 0)) {
                self.context = VKHTMLContextText;
                index += 4;
            } else {
                index += 1;
            }
            break;
        }
        case VKHTMLContextBogusComment: {
            if (character == '>') {
                self.context = VKHTMLContextText;
            }
            index += 1;
            break;
        }
        case VKHTMLContextScript:
        case VKHTMLContextJSONScript:
        case VKHTMLContextStyle:
        case VKHTMLContextRawText: {
            NSString *closingName = self.rawTextEndName;
            if (closingName != nil && VKEndTagStartsAtIndex(string, closingName, index)) {
                [self beginTag:@"</"];
                index += 2;
                break;
            }
            if (self.context == VKHTMLContextScript && !VKIsHTMLWhitespace(character)) {
                self.containsInlineExecutableScript = YES;
            }
            index += 1;
            break;
        }
        case VKHTMLContextTag: {
            [self.tag appendFormat:@"%C", character];
            index += 1;
            [self consumeTagCharacter:character];
            break;
        }
        }
    }
}

- (void)consumeTagCharacter:(unichar)character {
    BOOL whitespace = VKIsHTMLWhitespace(character);
    switch (self.tagState) {
    case VKHTMLTagStateName:
        if (whitespace || character == '/') {
            self.tagState = VKHTMLTagStateBeforeAttributeName;
        } else if (character == '>') {
            [self finishTag];
        }
        break;
    case VKHTMLTagStateBeforeAttributeName:
        if (character == '>') {
            [self finishTag];
        } else if (!whitespace && character != '/') {
            self.tagState = VKHTMLTagStateAttributeName;
        }
        break;
    case VKHTMLTagStateAttributeName:
        if (whitespace) {
            self.tagState = VKHTMLTagStateAfterAttributeName;
        } else if (character == '/') {
            self.tagState = VKHTMLTagStateBeforeAttributeName;
        } else if (character == '=') {
            self.tagState = VKHTMLTagStateBeforeAttributeValue;
        } else if (character == '>') {
            [self finishTag];
        }
        break;
    case VKHTMLTagStateAfterAttributeName:
        if (character == '/') {
            self.tagState = VKHTMLTagStateBeforeAttributeName;
        } else if (character == '=') {
            self.tagState = VKHTMLTagStateBeforeAttributeValue;
        } else if (character == '>') {
            [self finishTag];
        } else if (!whitespace) {
            self.tagState = VKHTMLTagStateAttributeName;
        }
        break;
    case VKHTMLTagStateBeforeAttributeValue:
        if (character == '"' || character == '\'') {
            self.quote = character;
            self.tagState = VKHTMLTagStateAttributeValueQuoted;
        } else if (character == '>') {
            [self finishTag];
        } else if (!whitespace) {
            // Quotes, '=' and backticks inside an unquoted value are literal
            // characters, not delimiters.
            self.tagState = VKHTMLTagStateAttributeValueUnquoted;
        }
        break;
    case VKHTMLTagStateAttributeValueQuoted:
        if (character == self.quote) {
            self.quote = 0;
            self.tagState = VKHTMLTagStateAfterAttributeValueQuoted;
        }
        break;
    case VKHTMLTagStateAttributeValueUnquoted:
        if (whitespace) {
            self.tagState = VKHTMLTagStateBeforeAttributeName;
        } else if (character == '>') {
            [self finishTag];
        }
        break;
    case VKHTMLTagStateAfterAttributeValueQuoted:
        if (whitespace || character == '/') {
            self.tagState = VKHTMLTagStateBeforeAttributeName;
        } else if (character == '>') {
            [self finishTag];
        } else {
            self.tagState = VKHTMLTagStateAttributeName;
        }
        break;
    }
}

- (void)finishTag {
    NSString *tag = [self.tag copy];
    [self.tag setString:@""];
    self.quote = 0;
    self.rawTextEndName = nil;
    self.context = VKHTMLContextText;
    if ([tag hasPrefix:@"</"]) {
        return;
    }
    NSUInteger nameEnd = 1;
    while (nameEnd < tag.length) {
        unichar character = [tag characterAtIndex:nameEnd];
        if (VKIsHTMLWhitespace(character) || character == '/' || character == '>') {
            break;
        }
        nameEnd += 1;
    }
    NSString *name = [[tag substringWithRange:NSMakeRange(1, nameEnd - 1)] lowercaseString];
    if ([name isEqualToString:@"script"]) {
        self.context = VKScriptTagCarriesJSON(tag)
            ? VKHTMLContextJSONScript : VKHTMLContextScript;
        self.rawTextEndName = @"script";
    } else if ([name isEqualToString:@"style"]) {
        self.context = VKHTMLContextStyle;
        self.rawTextEndName = @"style";
    } else {
        id endName = VKRawTextEndNameForElement(name);
        if (endName != nil) {
            self.context = VKHTMLContextRawText;
            self.rawTextEndName = endName == [NSNull null] ? nil : endName;
        }
    }
}

@end
