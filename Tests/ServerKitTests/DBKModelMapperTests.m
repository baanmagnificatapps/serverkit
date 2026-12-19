#import <XCTest/XCTest.h>
#import <DatabaseKit/DatabaseKit.h>

@interface DBKUserModel : NSObject <DBKModel>
@property (nonatomic, copy) NSString *userID;
@property (nonatomic, copy) NSString *email;
@property (nonatomic, copy) NSString *name;
@end

@implementation DBKUserModel

+ (NSString *)tableName {
    return @"users";
}

+ (NSDictionary<NSString *,NSString *> *)columnMappings {
    return @{
        @"id": @"userID",
        @"email": @"email",
        @"name": @"name"
    };
}

@end

@interface DBKInvalidModel : NSObject
@end

@implementation DBKInvalidModel
@end

@interface DBKModelMapperTests : XCTestCase
@end

@implementation DBKModelMapperTests

- (void)testRowReturnsValuesAndTreatsNSNullAsNil {
    DBKRow *row = [[DBKRow alloc] initWithValues:@{
        @"id": @"42",
        @"nickname": [NSNull null]
    }];

    XCTAssertEqualObjects([row valueForColumn:@"id"], @"42");
    XCTAssertNil([row valueForColumn:@"nickname"]);
    XCTAssertEqualObjects([row stringForColumn:@"nickname"], @"");
}

- (void)testMapsRowsToModelObjects {
    DBKRow *row = [[DBKRow alloc] initWithValues:@{
        @"id": @"42",
        @"email": @"stephen@example.com",
        @"name": @"Stephen"
    }];

    NSError *error = nil;
    DBKUserModel *user = [DBKModelMapper modelOfClass:[DBKUserModel class]
                                              fromRow:row
                                                error:&error];

    XCTAssertNil(error);
    XCTAssertEqualObjects(user.userID, @"42");
    XCTAssertEqualObjects(user.email, @"stephen@example.com");
    XCTAssertEqualObjects(user.name, @"Stephen");
}

- (void)testRejectsModelClassesThatDoNotConformToDBKModel {
    DBKRow *row = [[DBKRow alloc] initWithValues:@{}];

    NSError *error = nil;
    XCTAssertNil([DBKModelMapper modelOfClass:[DBKInvalidModel class]
                                      fromRow:row
                                        error:&error]);
    XCTAssertEqualObjects(error.domain, DBKModelMapperErrorDomain);
    XCTAssertEqual(error.code, DBKModelMapperErrorInvalidModelClass);
}

@end
