#import <XCTest/XCTest.h>
#import <ViewKit/ViewKit.h>

@interface VKFileTemplateRendererTests : XCTestCase
@property (nonatomic, copy) NSString *viewsDirectory;
@end

@implementation VKFileTemplateRendererTests

- (void)setUp {
    [super setUp];
    NSString *directoryName = [[NSUUID UUID].UUIDString stringByAppendingPathExtension:@"views"];
    self.viewsDirectory = [NSTemporaryDirectory() stringByAppendingPathComponent:directoryName];
    [[NSFileManager defaultManager] createDirectoryAtPath:self.viewsDirectory
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
}

- (void)tearDown {
    [[NSFileManager defaultManager] removeItemAtPath:self.viewsDirectory error:NULL];
    self.viewsDirectory = nil;
    [super tearDown];
}

- (void)writeTemplate:(NSString *)template toPath:(NSString *)path {
    NSString *fullPath = [self.viewsDirectory stringByAppendingPathComponent:path];
    [[NSFileManager defaultManager] createDirectoryAtPath:fullPath.stringByDeletingLastPathComponent
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    [template writeToFile:fullPath atomically:YES encoding:NSUTF8StringEncoding error:NULL];
}

- (void)testRendersEscapedLocalValues {
    [self writeTemplate:@"<h1>{{ title }}</h1><p>{{count}}</p>" toPath:@"posts/show.html"];
    VKFileTemplateRenderer *renderer = [[VKFileTemplateRenderer alloc] initWithViewsDirectory:self.viewsDirectory];

    NSError *error = nil;
    NSString *html = [renderer renderTemplateNamed:@"posts/show"
                                            locals:@{
        @"title": @"Tom & \"<Admin>\"",
        @"count": @3
    }
                                             error:&error];

    XCTAssertNil(error);
    XCTAssertEqualObjects(html, @"<h1>Tom &amp; &quot;&lt;Admin&gt;&quot;</h1><p>3</p>");
}

- (void)testMissingLocalsRenderAsEmptyStrings {
    [self writeTemplate:@"Hello {{name}}" toPath:@"hello.html"];
    VKFileTemplateRenderer *renderer = [[VKFileTemplateRenderer alloc] initWithViewsDirectory:self.viewsDirectory];

    NSString *html = [renderer renderTemplateNamed:@"hello" locals:@{} error:NULL];

    XCTAssertEqualObjects(html, @"Hello ");
}

- (void)testRejectsTraversalAndHiddenTemplates {
    [self writeTemplate:@"secret" toPath:@".secret.html"];
    VKFileTemplateRenderer *renderer = [[VKFileTemplateRenderer alloc] initWithViewsDirectory:self.viewsDirectory];

    NSError *traversalError = nil;
    XCTAssertNil([renderer renderTemplateNamed:@"../secret" locals:@{} error:&traversalError]);
    XCTAssertEqualObjects(traversalError.domain, VKTemplateRendererErrorDomain);
    XCTAssertEqual(traversalError.code, VKTemplateRendererErrorInvalidTemplateName);

    NSError *hiddenError = nil;
    XCTAssertNil([renderer renderTemplateNamed:@".secret" locals:@{} error:&hiddenError]);
    XCTAssertEqualObjects(hiddenError.domain, VKTemplateRendererErrorDomain);
    XCTAssertEqual(hiddenError.code, VKTemplateRendererErrorInvalidTemplateName);
}

- (void)testRejectsOversizedTemplates {
    [self writeTemplate:@"hello" toPath:@"small.html"];
    VKFileTemplateRenderer *renderer = [[VKFileTemplateRenderer alloc] initWithViewsDirectory:self.viewsDirectory];
    renderer.maximumTemplateBytes = 1;

    NSError *error = nil;
    XCTAssertNil([renderer renderTemplateNamed:@"small" locals:@{} error:&error]);
    XCTAssertEqualObjects(error.domain, VKTemplateRendererErrorDomain);
    XCTAssertEqual(error.code, VKTemplateRendererErrorTemplateTooLarge);
}

- (void)testRendersBoundedLoopsWithNestedDictionaryValuesAndElse {
    [self writeTemplate:
        @"<ul>{{#each posts}}<li>{{@index}}: {{title}} by {{author.name}}</li>"
         "{{else}}<li>None</li>{{/each}}</ul>"
                 toPath:@"posts/index.html"];
    VKFileTemplateRenderer *renderer =
        [[VKFileTemplateRenderer alloc] initWithViewsDirectory:self.viewsDirectory];

    NSError *error = nil;
    NSString *html = [renderer renderTemplateNamed:@"posts/index"
                                            locals:@{
        @"posts": @[
            @{ @"title": @"First <Post>", @"author": @{ @"name": @"Alice & Bob" } },
            @{ @"title": @"Second", @"author": @{ @"name": @"Carol" } }
        ]
    }
                                             error:&error];

    XCTAssertNil(error);
    XCTAssertEqualObjects(
        html,
        @"<ul><li>0: First &lt;Post&gt; by Alice &amp; Bob</li>"
         "<li>1: Second by Carol</li></ul>");

    NSString *empty = [renderer renderTemplateNamed:@"posts/index"
                                             locals:@{ @"posts": @[] }
                                              error:&error];
    XCTAssertEqualObjects(empty, @"<ul><li>None</li></ul>");
}

- (void)testRendersPrimitiveLoopItemsThroughThis {
    [self writeTemplate:@"{{#each names}}<p>{{this}}</p>{{/each}}"
                 toPath:@"names.html"];
    VKFileTemplateRenderer *renderer =
        [[VKFileTemplateRenderer alloc] initWithViewsDirectory:self.viewsDirectory];

    NSString *html = [renderer renderTemplateNamed:@"names"
                                            locals:@{ @"names": @[ @"A", @"B & C" ] }
                                             error:NULL];

    XCTAssertEqualObjects(html, @"<p>A</p><p>B &amp; C</p>");
}

- (void)testRendersFixedPartialsInsideLoops {
    [self writeTemplate:@"<section>{{#each posts}}{{> shared/post}}{{/each}}</section>"
                 toPath:@"index.html"];
    [self writeTemplate:@"<article><h2>{{title}}</h2></article>"
                 toPath:@"shared/post.html"];
    VKFileTemplateRenderer *renderer =
        [[VKFileTemplateRenderer alloc] initWithViewsDirectory:self.viewsDirectory];

    NSError *error = nil;
    NSString *html = [renderer renderTemplateNamed:@"index"
                                            locals:@{
        @"posts": @[ @{ @"title": @"One" }, @{ @"title": @"Two < Three" } ]
    }
                                             error:&error];

    XCTAssertNil(error);
    XCTAssertEqualObjects(
        html,
        @"<section><article><h2>One</h2></article>"
         "<article><h2>Two &lt; Three</h2></article></section>");
}

- (void)testRejectsPartialCyclesAndExcessiveNesting {
    [self writeTemplate:@"{{> b}}" toPath:@"a.html"];
    [self writeTemplate:@"{{> a}}" toPath:@"b.html"];
    VKFileTemplateRenderer *renderer =
        [[VKFileTemplateRenderer alloc] initWithViewsDirectory:self.viewsDirectory];

    NSError *cycleError = nil;
    XCTAssertNil([renderer renderTemplateNamed:@"a" locals:@{} error:&cycleError]);
    XCTAssertEqual(cycleError.code, VKTemplateRendererErrorInvalidSyntax);

    [self writeTemplate:@"{{> leaf}}" toPath:@"root.html"];
    [self writeTemplate:@"done" toPath:@"leaf.html"];
    renderer.maximumNestingDepth = 0;
    NSError *depthError = nil;
    XCTAssertNil([renderer renderTemplateNamed:@"root" locals:@{} error:&depthError]);
    XCTAssertEqual(depthError.code, VKTemplateRendererErrorNestingLimitExceeded);
}

- (void)testEnforcesAggregateLoopAndRenderedOutputLimits {
    [self writeTemplate:@"{{#each values}}{{this}}{{/each}}" toPath:@"loop.html"];
    [self writeTemplate:@"{{value}}" toPath:@"output.html"];
    VKFileTemplateRenderer *renderer =
        [[VKFileTemplateRenderer alloc] initWithViewsDirectory:self.viewsDirectory];

    renderer.maximumLoopIterations = 2;
    NSError *loopError = nil;
    NSDictionary *loopLocals = @{ @"values": @[ @1, @2, @3 ] };
    NSString *loopOutput = [renderer renderTemplateNamed:@"loop"
                                                   locals:loopLocals
                                                    error:&loopError];
    XCTAssertNil(loopOutput);
    XCTAssertEqual(loopError.code, VKTemplateRendererErrorLoopLimitExceeded);

    renderer.maximumRenderedBytes = 5;
    NSError *outputError = nil;
    XCTAssertNil([renderer renderTemplateNamed:@"output"
                                        locals:@{ @"value": @"123456" }
                                         error:&outputError]);
    XCTAssertEqual(outputError.code, VKTemplateRendererErrorOutputTooLarge);
}

- (void)testAllowsExternalBrowserJavaScriptAndRejectsInlineCode {
    [self writeTemplate:@"<script src=\"/assets/app.js\"></script><p>Ready</p>"
                 toPath:@"external-script.html"];
    [self writeTemplate:@"<script>window.serverKitReady = true;</script>"
                 toPath:@"inline-script.html"];
    VKFileTemplateRenderer *renderer =
        [[VKFileTemplateRenderer alloc] initWithViewsDirectory:self.viewsDirectory];

    NSError *error = nil;
    NSString *html = [renderer renderTemplateNamed:@"external-script"
                                            locals:@{}
                                             error:&error];

    XCTAssertNil(error);
    XCTAssertEqualObjects(
        html,
        @"<script src=\"/assets/app.js\"></script><p>Ready</p>");

    NSError *inlineError = nil;
    XCTAssertNil([renderer renderTemplateNamed:@"inline-script"
                                        locals:@{}
                                         error:&inlineError]);
    XCTAssertEqual(inlineError.code, VKTemplateRendererErrorUnsafeContext);
}

- (void)testTextAfterCommentsQuotedAttributesAndRawText {
    NSString *prefix = @"<!-- valid --><div data-n=one title=\"Bob's > test\">"
                        "<title>Page</title><textarea>2 < 3</textarea></div>";
    [self writeTemplate:[prefix stringByAppendingString:@"{{name}}"] toPath:@"safe.html"];
    VKFileTemplateRenderer *renderer =
        [[VKFileTemplateRenderer alloc] initWithViewsDirectory:self.viewsDirectory];
    NSString *html = [renderer renderTemplateNamed:@"safe" locals:@{@"name": @"<"} error:NULL];
    XCTAssertEqualObjects(html, [prefix stringByAppendingString:@"&lt;"]);
}

- (void)testAllowsTextAfterDoctypeAndLiteralLessThan {
    NSString *prefix = @"<!DOCTYPE html><p>1 < 2 </> and <!--->";
    [self writeTemplate:[prefix stringByAppendingString:@"{{name}}</p>"] toPath:@"lt.html"];
    VKFileTemplateRenderer *renderer =
        [[VKFileTemplateRenderer alloc] initWithViewsDirectory:self.viewsDirectory];
    NSError *error = nil;
    NSString *html = [renderer renderTemplateNamed:@"lt" locals:@{@"name": @"<b>"} error:&error];
    XCTAssertNil(error);
    XCTAssertEqualObjects(html, [prefix stringByAppendingString:@"&lt;b&gt;</p>"]);
}

- (void)testRejectsDynamicValuesInExecutableHTMLContexts {
    NSDictionary<NSString *, NSString *> *templates = @{
        @"script": @"<script>window.name = '{{name}}';</script>",
        @"script-json": @"<script>window.data = {{json data}};</script>",
        @"attribute": @"<a href=\"{{url}}\">Link</a>",
        @"legacy": @"<!--x--!><script>var a='--> {{a}}'; var b='{{b}}';</script>",
        @"abrupt": @"<!--><ScRiPt>run('-->')</ScRiPt>",
        @"dash": @"<!---><script>run('-->')</script>",
        @"unquoted": @"<div data-user=Bob's><a href=\"javascript:alert(' > {{url}}\">click</a>",
        @"double": @"<div data-x=a=b\"><a href='\" > {{url}}'>link</a>",
        @"textarea": @"<textarea></textareax>{{name}}</textarea>",
        @"title": @"<TITLE>{{name}}</TITLE>",
        @"iframe": @"<iframe>{{name}}</iframe>",
        @"noscript": @"<noscript>{{name}}</noscript>",
        @"plaintext": @"<plaintext></plaintext>{{name}}",
        @"tag-open": @"<p>a <{{name}}</p>",
        @"end-tag-open": @"<p>a </{{name}}</p>",
        @"bogus-comment": @"<!x {{name}}>",
        @"svg-script": @"<svg><script>run()</script></svg>",
        @"style": @"<style>.hero { color: {{color}}; }</style>",
        @"comment": @"<!-- {{note}} -->"
    };
    VKFileTemplateRenderer *renderer =
        [[VKFileTemplateRenderer alloc] initWithViewsDirectory:self.viewsDirectory];
    NSDictionary *locals = @{
        @"name": @"attacker",
        @"data": @{ @"admin": @YES },
        @"url": @"javascript:alert(1)",
        @"color": @"red",
        @"note": @"ignored"
    };

    [templates enumerateKeysAndObjectsUsingBlock:^(NSString *name,
                                                    NSString *template,
                                                    BOOL *stop) {
        [self writeTemplate:template toPath:[name stringByAppendingPathExtension:@"html"]];
        NSError *error = nil;
        NSString *html = [renderer renderTemplateNamed:name locals:locals error:&error];
        XCTAssertNil(html);
        XCTAssertEqualObjects(error.domain, VKTemplateRendererErrorDomain);
        XCTAssertEqual(error.code, VKTemplateRendererErrorUnsafeContext);
    }];
}

- (void)testDoesNotConfuseAttributeTextOrFakeEndTagsForScriptBoundaries {
    [self writeTemplate:
        @"<script data-note='type=\"application/json\"'>{{json data}}</script>"
                 toPath:@"spoofed-json.html"];
    [self writeTemplate:
        @"<script>window.value = 1;</scriptx>{{value}}</script>"
                 toPath:@"fake-close.html"];
    VKFileTemplateRenderer *renderer =
        [[VKFileTemplateRenderer alloc] initWithViewsDirectory:self.viewsDirectory];

    NSError *spoofError = nil;
    XCTAssertNil([renderer renderTemplateNamed:@"spoofed-json"
                                        locals:@{ @"data": @{} }
                                         error:&spoofError]);
    XCTAssertEqual(spoofError.code, VKTemplateRendererErrorUnsafeContext);

    NSError *closeError = nil;
    XCTAssertNil([renderer renderTemplateNamed:@"fake-close"
                                        locals:@{ @"value": @"attacker" }
                                         error:&closeError]);
    XCTAssertEqual(closeError.code, VKTemplateRendererErrorUnsafeContext);
}

- (void)testRendersScriptSafeJSONOnlyInApplicationJSONBlocks {
    [self writeTemplate:
        @"<script type=\"application/json\" id=\"page-data\">{{json pageData}}</script>"
         "<script src=\"/assets/app.js\"></script>"
                 toPath:@"page.html"];
    VKFileTemplateRenderer *renderer =
        [[VKFileTemplateRenderer alloc] initWithViewsDirectory:self.viewsDirectory];
    NSDictionary *pageData = @{
        @"closing": @"</script><script>alert('xss')</script>",
        @"ampersand": @"A&B"
    };

    NSError *error = nil;
    NSString *html = [renderer renderTemplateNamed:@"page"
                                            locals:@{ @"pageData": pageData }
                                             error:&error];

    XCTAssertNil(error);
    XCTAssertFalse([html containsString:@"</script><script>alert"]);
    XCTAssertTrue([html containsString:@"\\u003C"]);
    XCTAssertTrue([html containsString:@"\\u003E"]);

    NSString *opening = @"<script type=\"application/json\" id=\"page-data\">";
    NSRange JSONStart = [html rangeOfString:opening];
    NSRange JSONEnd = [html rangeOfString:@"</script>"
                                  options:0
                                    range:NSMakeRange(NSMaxRange(JSONStart),
                                                      html.length - NSMaxRange(JSONStart))];
    NSString *JSONString = [html substringWithRange:
        NSMakeRange(NSMaxRange(JSONStart), JSONEnd.location - NSMaxRange(JSONStart))];
    NSData *JSONData = [JSONString dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *decoded = [NSJSONSerialization JSONObjectWithData:JSONData
                                                             options:0
                                                               error:&error];
    XCTAssertNil(error);
    XCTAssertEqualObjects(decoded, pageData);
}

- (void)testRejectsInvalidJSONValuesAndPaths {
    [self writeTemplate:@"<script type='application/json'>{{json value}}</script>"
                 toPath:@"invalid-value.html"];
    [self writeTemplate:@"<script type='application/json'>{{json invalid path}}</script>"
                 toPath:@"invalid-path.html"];
    VKFileTemplateRenderer *renderer =
        [[VKFileTemplateRenderer alloc] initWithViewsDirectory:self.viewsDirectory];

    NSError *valueError = nil;
    XCTAssertNil([renderer renderTemplateNamed:@"invalid-value"
                                        locals:@{ @"value": [NSDate date] }
                                         error:&valueError]);
    XCTAssertEqual(valueError.code, VKTemplateRendererErrorInvalidValue);

    NSError *pathError = nil;
    XCTAssertNil([renderer renderTemplateNamed:@"invalid-path" locals:@{} error:&pathError]);
    XCTAssertEqual(pathError.code, VKTemplateRendererErrorInvalidSyntax);
}

- (void)testRejectsMalformedLoopsAndNonArrayCollections {
    [self writeTemplate:@"{{#each posts}}missing close" toPath:@"unclosed.html"];
    [self writeTemplate:@"{{else}}" toPath:@"unmatched.html"];
    [self writeTemplate:@"{{#each posts}}{{this}}{{/each}}" toPath:@"not-array.html"];
    VKFileTemplateRenderer *renderer =
        [[VKFileTemplateRenderer alloc] initWithViewsDirectory:self.viewsDirectory];

    NSError *unclosedError = nil;
    XCTAssertNil([renderer renderTemplateNamed:@"unclosed" locals:@{} error:&unclosedError]);
    XCTAssertEqual(unclosedError.code, VKTemplateRendererErrorInvalidSyntax);

    NSError *unmatchedError = nil;
    XCTAssertNil([renderer renderTemplateNamed:@"unmatched" locals:@{} error:&unmatchedError]);
    XCTAssertEqual(unmatchedError.code, VKTemplateRendererErrorInvalidSyntax);

    NSError *valueError = nil;
    XCTAssertNil([renderer renderTemplateNamed:@"not-array"
                                        locals:@{ @"posts": @"not an array" }
                                         error:&valueError]);
    XCTAssertEqual(valueError.code, VKTemplateRendererErrorInvalidValue);
}

- (void)testRejectsSymlinkedTemplates {
    NSString *outsidePath = [NSTemporaryDirectory()
        stringByAppendingPathComponent:[[NSUUID UUID].UUIDString
            stringByAppendingPathExtension:@"html"]];
    [@"outside" writeToFile:outsidePath
                  atomically:YES
                    encoding:NSUTF8StringEncoding
                       error:NULL];
    NSString *linkPath = [self.viewsDirectory stringByAppendingPathComponent:@"link.html"];
    NSError *linkError = nil;
    XCTAssertTrue([[NSFileManager defaultManager] createSymbolicLinkAtPath:linkPath
                                                       withDestinationPath:outsidePath
                                                                    error:&linkError]);
    XCTAssertNil(linkError);

    VKFileTemplateRenderer *renderer =
        [[VKFileTemplateRenderer alloc] initWithViewsDirectory:self.viewsDirectory];
    NSError *renderError = nil;
    XCTAssertNil([renderer renderTemplateNamed:@"link" locals:@{} error:&renderError]);
    XCTAssertEqualObjects(renderError.domain, VKTemplateRendererErrorDomain);
    XCTAssertTrue(renderError.code == VKTemplateRendererErrorInvalidTemplateName ||
                  renderError.code == VKTemplateRendererErrorReadFailed);

    [[NSFileManager defaultManager] removeItemAtPath:outsidePath error:NULL];
}

@end
