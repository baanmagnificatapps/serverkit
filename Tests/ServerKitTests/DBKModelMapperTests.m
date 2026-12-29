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

@interface DBKModelQueryDatabase : NSObject <DBKDeadlineDatabase>
@property (nonatomic, strong) DBKResult *result;
@property (nonatomic, strong) NSError *queryError;
@property (nonatomic, copy) NSString *receivedSQL;
@property (nonatomic, copy) NSArray *receivedParameters;
@property (nonatomic, strong) NSDate *receivedDeadline;
@end

@implementation DBKModelQueryDatabase

- (DBKResult *)execute:(NSString *)sql parameters:(NSArray *)parameters error:(NSError **)error {
    XCTFail(@"Model queries must use the supplied deadline.");
    return nil;
}

- (DBKResult *)execute:(NSString *)sql parameters:(NSArray *)parameters
              deadline:(NSDate *)deadline error:(NSError **)error {
    self.receivedSQL = sql;
    self.receivedParameters = parameters;
    self.receivedDeadline = deadline;
    if (error != NULL) {
        *error = self.queryError;
    }
    return self.result;
}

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

- (void)testQueryMapsFirstRowOrAllRowsInResultOrder {
    DBKModelQueryDatabase *database = [DBKModelQueryDatabase new];
    DBKRow *firstRow = [[DBKRow alloc] initWithValues:@{ @"id": @"42" }];
    DBKRow *secondRow = [[DBKRow alloc] initWithValues:@{ @"id": @"43" }];
    database.result = [[DBKResult alloc] initWithRows:@[firstRow, secondRow] rowsAffected:0];
    NSString *sql = @"SELECT id FROM users WHERE id >= $1 ORDER BY id";
    NSArray *parameters = @[@"42"];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:1];
    NSError *error = nil;

    DBKUserModel *first = [DBKModelMapper firstModelOfClass:DBKUserModel.class
                                                  database:database sql:sql parameters:parameters
                                                  deadline:deadline error:&error];
    XCTAssertEqualObjects(first.userID, @"42");
    XCTAssertEqualObjects(database.receivedSQL, sql);
    XCTAssertEqualObjects(database.receivedParameters, parameters);
    XCTAssertEqualObjects(database.receivedDeadline, deadline);

    NSArray<DBKUserModel *> *models = [DBKModelMapper modelsOfClass:DBKUserModel.class
                                                           database:database sql:sql parameters:parameters
                                                           deadline:deadline error:&error];
    XCTAssertNil(error);
    XCTAssertEqualObjects([models valueForKey:@"userID"], (@[@"42", @"43"]));
}

- (void)testQueryDistinguishesEmptyResultsFromFailures {
    DBKModelQueryDatabase *database = [DBKModelQueryDatabase new];
    database.result = [[DBKResult alloc] initWithRows:@[] rowsAffected:0];
    NSString *sql = @"SELECT id FROM users";
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:1];
    NSError *queryError = [NSError errorWithDomain:@"DBKModelQueryDatabase" code:1 userInfo:nil];
    NSError *error = queryError;

    XCTAssertNil([DBKModelMapper firstModelOfClass:DBKUserModel.class database:database
                                               sql:sql parameters:@[] deadline:deadline error:&error]);
    XCTAssertEqualObjects(error, queryError);
    XCTAssertEqualObjects([DBKModelMapper modelsOfClass:DBKUserModel.class database:database
                                                   sql:sql parameters:@[] deadline:deadline error:NULL], @[]);

    database.result = nil;
    database.queryError = queryError;
    error = nil;
    XCTAssertNil([DBKModelMapper modelsOfClass:DBKUserModel.class database:database
                                          sql:sql parameters:@[] deadline:deadline error:&error]);
    XCTAssertEqualObjects(error, queryError);

    DBKRow *row = [[DBKRow alloc] initWithValues:@{ @"id": @"42" }];
    database.result = [[DBKResult alloc] initWithRows:@[row] rowsAffected:0];
    database.queryError = nil;
    XCTAssertNil([DBKModelMapper firstModelOfClass:DBKInvalidModel.class database:database
                                               sql:sql parameters:@[] deadline:deadline error:&error]);
    XCTAssertEqualObjects(error.domain, DBKModelMapperErrorDomain);
    XCTAssertEqual(error.code, DBKModelMapperErrorInvalidModelClass);
}

@end
