#import "SKApplication.h"

// Optional adapters can supply metadata at inspection time without linking MCPKit into ServerKit.
typedef NSArray<NSDictionary *> *(^SKToolInspector)(void);

@interface SKApplication (Inspection)
- (void)sk_registerToolInspector:(SKToolInspector)inspector;
@end
