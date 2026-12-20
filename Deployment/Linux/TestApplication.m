#import <ServerKitTesting/ServerKitTesting.h>

extern int SKConfiguredMain(void);

@interface SKApplication (EntryPoint)
+ (SKApplication *)sk_applicationFromEntryPoint:(int (*)(void))entry;
@end

@implementation SKApplication (GeneratedApplication)
+ (instancetype)testApplication {
    return [self sk_applicationFromEntryPoint:SKConfiguredMain];
}
@end
