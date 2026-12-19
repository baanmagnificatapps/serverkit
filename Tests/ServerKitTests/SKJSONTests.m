#import <XCTest/XCTest.h>
#import "Platform/SKJSON.h"
#import "Platform/SKNumber.h"

@interface SKJSONTests : XCTestCase
@end
@implementation SKJSONTests
- (void)testLongDecimalSignificand {
    NSString *digits = [@"" stringByPaddingToLength:4096 withString:@"0" startingAtIndex:0];
    NSString *number = [NSString stringWithFormat:@"[1.25%@1]", digits];
    XCTAssertEqualObjects(SKJSONObjectWithData([number dataUsingEncoding:NSUTF8StringEncoding], NULL),
                          @[@1.25]);
    NSString *invalid = [NSString stringWithFormat:@"[1.%@e+]", digits];
    XCTAssertNil(SKJSONObjectWithData([invalid dataUsingEncoding:NSUTF8StringEncoding], NULL));
}

- (void)testScalarTypesAndNestedValues {
    NSString *embedded = [NSString stringWithFormat:@"a%Cb", (unichar)0];
    NSArray *values = @[@(YES), @1, @(-9223372036854775807LL), @(UINT64_MAX),
                        embedded, @{@"unicode": @"🌙"}, NSNull.null];
    NSData *encoded = SKJSONDataWithObject(values, 0, NULL);
    NSArray *decoded = SKJSONObjectWithData(encoded, NULL);
    XCTAssertEqualObjects(values, decoded);
    XCTAssertTrue(SKNumberIsBoolean(decoded[0]));
    XCTAssertFalse(SKNumberIsBoolean(decoded[1]));
    XCTAssertNil(SKJSONDataWithObject(@[@{@"bad": @(NAN)}], 0, NULL));
    XCTAssertNil(SKJSONDataWithObject(@[@{@"bad": [NSDate date]}], 0, NULL));
    XCTAssertNil(SKJSONObjectWithData([@"[] trailing" dataUsingEncoding:NSUTF8StringEncoding], NULL));
}
@end
