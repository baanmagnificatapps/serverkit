#import "SKRoute.h"

typedef void (^SKPathCapture)(NSString *path, const char *bytes, NSMutableDictionary *parameters);

typedef NSDictionary *(^SKRequestPathCapture)(NSString *path);

NSDictionary *SKOpenAPIDocument(NSArray<SKRoute *> *routes, NSString *title, NSString *version);

@interface SKRoute ()
@property (nonatomic, copy, readwrite) NSDictionary *contract;
@property (nonatomic, copy) SKRequestPathCapture requestPathCapture;
@property (nonatomic, copy) SKPathCapture pathCapture;
@property (nonatomic, copy) NSArray<NSString *> *patternSegments;
@property (nonatomic, assign) NSUInteger parameterCount;
@property (nonatomic, copy) NSString *builderName;
- (NSComparisonResult)compareForRouting:(SKRoute *)other;
- (BOOL)matchesValidatedBytes:(const char *)bytes;
- (void)capturePath:(NSString *)path bytes:(const char *)bytes
         parameters:(NSMutableDictionary<NSString *, NSString *> *)parameters;
@end

NSArray<NSDictionary *> *SKDescribeRoutes(NSArray<SKRoute *> *http, NSArray<SKRoute *> *webSockets, NSArray *middleware);
NSString *SKFormatRoutes(NSArray<SKRoute *> *http, NSArray<SKRoute *> *webSockets, NSArray *middleware);
