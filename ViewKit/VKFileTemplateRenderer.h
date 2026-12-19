#import <Foundation/Foundation.h>

#import <ViewKit/VKTemplateRenderer.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString * const VKTemplateRendererErrorDomain;

typedef NS_ENUM(NSInteger, VKTemplateRendererErrorCode) {
    VKTemplateRendererErrorInvalidTemplateName = 1,
    VKTemplateRendererErrorTemplateNotFound = 2,
    VKTemplateRendererErrorTemplateTooLarge = 3,
    VKTemplateRendererErrorReadFailed = 4,
    VKTemplateRendererErrorInvalidSyntax = 5,
    VKTemplateRendererErrorUnsafeContext = 6,
    VKTemplateRendererErrorOutputTooLarge = 7,
    VKTemplateRendererErrorLoopLimitExceeded = 8,
    VKTemplateRendererErrorNestingLimitExceeded = 9,
    VKTemplateRendererErrorInvalidValue = 10
};

/// Minimal file-backed template renderer.
///
/// Supports escaped HTML-text interpolation, bounded `each` blocks, fixed
/// partials, and JSON data blocks for external browser-side JavaScript. Dynamic
/// values and inline executable scripts are rejected in unsafe HTML contexts.
@interface VKFileTemplateRenderer : NSObject <VKTemplateRenderer>

@property (nonatomic, copy, readonly) NSString *viewsDirectory;

/// Defaults to 256 KiB.
@property (nonatomic, assign) NSUInteger maximumTemplateBytes;

/// Maximum UTF-8 size of one completed render. Defaults to 2 MiB.
@property (nonatomic, assign) NSUInteger maximumRenderedBytes;

/// Aggregate number of loop iterations permitted per render. Defaults to 10,000.
@property (nonatomic, assign) NSUInteger maximumLoopIterations;

/// Maximum nested loop and partial depth. Defaults to 16.
@property (nonatomic, assign) NSUInteger maximumNestingDepth;

- (instancetype)initWithViewsDirectory:(NSString *)viewsDirectory;

+ (NSString *)escapeHTMLString:(NSString *)string;

@end

NS_ASSUME_NONNULL_END
