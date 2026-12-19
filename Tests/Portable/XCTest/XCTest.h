#pragma once
#import <Foundation/Foundation.h>
#include <math.h>

@interface XCTestExpectation : NSObject
@property (atomic) BOOL fulfilled;
@property (nonatomic, copy) NSString *label;
- (void)fulfill;
@end

@interface XCTestCase : NSObject
- (void)setUp;
- (void)tearDown;
- (XCTestExpectation *)expectationWithDescription:(NSString *)label;
- (void)waitForExpectations:(NSArray<XCTestExpectation *> *)items timeout:(NSTimeInterval)timeout;
@end

void SKTestFail(const char *file, int line, const char *condition);
#define SK_CHECK(expr) do { if (!(expr)) SKTestFail(__FILE__, __LINE__, #expr); } while (0)
#define XCTAssertTrue(a, ...) SK_CHECK((a))
#define XCTAssertFalse(a, ...) SK_CHECK(!(a))
#define XCTAssertNil(a, ...) SK_CHECK((a) == nil)
#define XCTAssertNotNil(a, ...) SK_CHECK((a) != nil)
#define XCTAssertEqual(a,b,...) SK_CHECK((a) == (b))
#define XCTAssertNotEqual(a,b,...) SK_CHECK((a) != (b))
#define XCTAssertGreaterThan(a,b,...) SK_CHECK((a) > (b))
#define XCTAssertGreaterThanOrEqual(a,b,...) SK_CHECK((a) >= (b))
#define XCTAssertLessThan(a,b,...) SK_CHECK((a) < (b))
#define XCTAssertLessThanOrEqual(a,b,...) SK_CHECK((a) <= (b))
#define XCTAssertEqualWithAccuracy(a,b,c,...) SK_CHECK(fabs((double)(a)-(double)(b)) <= (c))
static inline BOOL SKObjectsEqual(id a, id b) { return a == b || [a isEqual:b]; }
#define XCTAssertEqualObjects(a,b,...) SK_CHECK(SKObjectsEqual((a),(b)))
#define XCTAssertNotEqualObjects(a,b,...) SK_CHECK(!SKObjectsEqual((a),(b)))
#define XCTFail(...) SKTestFail(__FILE__, __LINE__, #__VA_ARGS__)
#define XCTSkip(reason,...) [NSException raise:@"SKTestSkip" format:@"%@", (reason)]
#define XCTAssertThrows(a,...) do { BOOL caught_ = NO; @try { (void)(a); } @catch (id ex_) { caught_ = YES; } SK_CHECK(caught_); } while (0)
#define XCTAssertThrowsSpecificNamed(a,t,n,...) do { BOOL caught_ = NO; @try { (void)(a); } @catch (t *ex_) { caught_ = [ex_.name isEqual:(n)]; } SK_CHECK(caught_); } while (0)
#define XCTAssertNoThrow(a,...) do { @try { (void)(a); } @catch (id ex_) { XCTFail(a); } } while (0)
