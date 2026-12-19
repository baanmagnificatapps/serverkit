#import <XCTest/XCTest.h>
#import <DatabaseKit/DatabaseKit.h>

@interface DBKFakeModelContextDatabase : NSObject <DBKDatabase>
@property (nonatomic, strong) NSMutableArray<NSString *> *executedSQL;
@property (nonatomic, strong) NSMutableArray<NSArray *> *executedParameters;
@property (nonatomic, strong) DBKResult *nextResult;
@property (nonatomic, strong) NSError *nextError;
@end

@implementation DBKFakeModelContextDatabase

- (instancetype)init {
    self = [super init];
    if (self) {
        _executedSQL = [NSMutableArray array];
        _executedParameters = [NSMutableArray array];
    }
    return self;
}

- (DBKResult *)execute:(NSString *)sql
            parameters:(NSArray *)parameters
                 error:(NSError **)error {
    [self.executedSQL addObject:sql];
    [self.executedParameters addObject:parameters ?: @[]];
    if (self.nextError != nil) {
        if (error != NULL) {
            *error = self.nextError;
        }
        return nil;
    }
    return self.nextResult;
}

@end

@interface DBKDeadlineModelContextDatabase : DBKFakeModelContextDatabase <DBKDeadlineDatabase>
@property (nonatomic, strong) NSDate *receivedDeadline;
@end

@implementation DBKDeadlineModelContextDatabase
- (DBKResult *)execute:(NSString *)sql
            parameters:(NSArray *)parameters
              deadline:(NSDate *)deadline
                 error:(NSError **)error {
    self.receivedDeadline = deadline;
    return [super execute:sql parameters:parameters error:error];
}
@end

@interface DBKPostPersistableModel : NSObject <DBKPersistableModel>
@property (nonatomic, strong) NSNumber *postID;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *message;
@property (nonatomic, copy) NSString *createdAt;
@property (nonatomic, strong) NSMutableArray<NSString *> *events;
@property (nonatomic, assign) BOOL rejectBeforeSave;
@property (nonatomic, assign) BOOL rejectBeforeDelete;
@property (nonatomic, strong) NSError *lastFailure;
@end

@implementation DBKPostPersistableModel

+ (NSString *)tableName {
    return @"public.posts";
}

+ (NSString *)primaryKeyColumn {
    return @"id";
}

+ (NSSet<NSString *> *)writableColumns {
    return [NSSet setWithArray:@[ @"title", @"message" ]];
}

+ (NSSet<NSString *> *)persistenceScopeColumns {
    return [NSSet set];
}

+ (NSDictionary<NSString *, NSString *> *)columnMappings {
    return @{
        @"id": @"postID",
        @"title": @"title",
        @"message": @"message",
        @"created_at": @"createdAt"
    };
}

- (NSMutableArray<NSString *> *)events {
    if (_events == nil) {
        _events = [NSMutableArray array];
    }
    return _events;
}

- (BOOL)beforeSave:(NSError **)error {
    [self.events addObject:@"beforeSave"];
    if (self.rejectBeforeSave) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:@"DBKPostPersistableModel"
                                         code:1
                                     userInfo:@{ NSLocalizedDescriptionKey: @"Rejected before save." }];
        }
        return NO;
    }
    return YES;
}

- (void)afterSave {
    [self.events addObject:@"afterSave"];
}

- (void)afterSaveFailedWithError:(NSError *)error {
    self.lastFailure = error;
    [self.events addObject:@"afterSaveFailed"];
}

- (BOOL)beforeDelete:(NSError **)error {
    [self.events addObject:@"beforeDelete"];
    if (self.rejectBeforeDelete) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:@"DBKPostPersistableModel"
                                         code:2
                                     userInfo:@{ NSLocalizedDescriptionKey: @"Rejected before delete." }];
        }
        return NO;
    }
    return YES;
}

- (void)afterDelete {
    [self.events addObject:@"afterDelete"];
}

- (void)afterDeleteFailedWithError:(NSError *)error {
    self.lastFailure = error;
    [self.events addObject:@"afterDeleteFailed"];
}

@end

@interface DBKTenantPersistableModel : DBKPostPersistableModel
@property (nonatomic, strong) NSNumber *tenantID;
@end

@implementation DBKTenantPersistableModel
+ (NSDictionary<NSString *, NSString *> *)columnMappings {
    return @{
        @"id": @"postID",
        @"tenant_id": @"tenantID",
        @"title": @"title",
        @"message": @"message"
    };
}
+ (NSSet<NSString *> *)persistenceScopeColumns {
    return [NSSet setWithObject:@"tenant_id"];
}
@end

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wprotocol"
@interface DBKIncompletePersistableModel : NSObject <DBKPersistableModel>
@property (nonatomic, strong) NSNumber *recordID;
@end

@implementation DBKIncompletePersistableModel
+ (NSString *)tableName { return @"records"; }
+ (NSString *)primaryKeyColumn { return @"id"; }
+ (NSDictionary<NSString *, NSString *> *)columnMappings { return @{ @"id": @"recordID" }; }
@end
#pragma clang diagnostic pop

@interface DBKUnsafePersistableModel : NSObject <DBKPersistableModel>
@property (nonatomic, strong) NSNumber *unsafeID;
@property (nonatomic, copy) NSString *title;
@end

@implementation DBKUnsafePersistableModel

+ (NSString *)tableName {
    return @"posts; DROP TABLE posts";
}

+ (NSString *)primaryKeyColumn {
    return @"id";
}

+ (NSDictionary<NSString *, NSString *> *)columnMappings {
    return @{ @"id": @"unsafeID", @"title": @"title" };
}

+ (NSSet<NSString *> *)writableColumns {
    return [NSSet setWithObject:@"title"];
}

+ (NSSet<NSString *> *)persistenceScopeColumns {
    return [NSSet set];
}

@end

@interface DBKModelContextTests : XCTestCase
@end

@implementation DBKModelContextTests

- (void)testInsertGeneratesSQLMapsReturnedRowAndRunsSaveCallbacks {
    DBKFakeModelContextDatabase *database = [[DBKFakeModelContextDatabase alloc] init];
    database.nextResult =
        [[DBKResult alloc] initWithRows:@[
            [[DBKRow alloc] initWithValues:@{
                @"id": @42,
                @"title": @"Hello",
                @"message": @"Body",
                @"created_at": @"2026-09-06T00:00:00Z"
            }]
        ]
                            rowsAffected:1];
    DBKModelContext *context = [[DBKModelContext alloc] initWithDatabase:database];
    DBKPostPersistableModel *post = [[DBKPostPersistableModel alloc] init];
    post.title = @"Hello";
    post.message = @"Body";

    NSError *error = nil;
    XCTAssertTrue([context save:post error:&error]);

    XCTAssertNil(error);
    XCTAssertEqualObjects(database.executedSQL.firstObject,
                          @"INSERT INTO \"public\".\"posts\" (\"message\", \"title\") VALUES ($1, $2) RETURNING \"created_at\", \"id\", \"message\", \"title\"");
    XCTAssertEqualObjects(database.executedParameters.firstObject, (@[ @"Body", @"Hello" ]));
    XCTAssertEqualObjects(post.postID, @42);
    XCTAssertEqualObjects(post.createdAt, @"2026-09-06T00:00:00Z");
    XCTAssertEqualObjects(post.events, (@[ @"beforeSave", @"afterSave" ]));
}

- (void)testUpdateGeneratesSQLAndDoesNotWriteReadOnlyMappedColumns {
    DBKFakeModelContextDatabase *database = [[DBKFakeModelContextDatabase alloc] init];
    database.nextResult =
        [[DBKResult alloc] initWithRows:@[
            [[DBKRow alloc] initWithValues:@{
                @"id": @42,
                @"title": @"Updated",
                @"message": [NSNull null],
                @"created_at": @"unchanged"
            }]
        ]
                            rowsAffected:1];
    DBKModelContext *context = [[DBKModelContext alloc] initWithDatabase:database];
    DBKPostPersistableModel *post = [[DBKPostPersistableModel alloc] init];
    post.postID = @42;
    post.title = @"Updated";
    post.message = nil;
    post.createdAt = @"original";

    NSError *error = nil;
    XCTAssertTrue([context save:post error:&error]);

    XCTAssertNil(error);
    XCTAssertEqualObjects(database.executedSQL.firstObject,
                          @"UPDATE \"public\".\"posts\" SET \"message\" = $1, \"title\" = $2 WHERE \"id\" = $3 RETURNING \"created_at\", \"id\", \"message\", \"title\"");
    XCTAssertEqualObjects(database.executedParameters.firstObject,
                          (@[ [NSNull null], @"Updated", @42 ]));
    XCTAssertEqualObjects(post.createdAt, @"unchanged");
    XCTAssertEqualObjects(post.events, (@[ @"beforeSave", @"afterSave" ]));
}

- (void)testDeleteGeneratesSQLAndRunsDeleteCallbacks {
    DBKFakeModelContextDatabase *database = [[DBKFakeModelContextDatabase alloc] init];
    database.nextResult =
        [[DBKResult alloc] initWithRows:@[
            [[DBKRow alloc] initWithValues:@{ @"id": @42 }]
        ]
                            rowsAffected:1];
    DBKModelContext *context = [[DBKModelContext alloc] initWithDatabase:database];
    DBKPostPersistableModel *post = [[DBKPostPersistableModel alloc] init];
    post.postID = @42;

    NSError *error = nil;
    XCTAssertTrue([context deleteModel:post error:&error]);

    XCTAssertNil(error);
    XCTAssertEqualObjects(database.executedSQL.firstObject,
                          @"DELETE FROM \"public\".\"posts\" WHERE \"id\" = $1 RETURNING \"id\"");
    XCTAssertEqualObjects(database.executedParameters.firstObject, (@[ @42 ]));
    XCTAssertEqualObjects(post.events, (@[ @"beforeDelete", @"afterDelete" ]));
}

- (void)testSaveFailureRunsFailureCallback {
    DBKFakeModelContextDatabase *database = [[DBKFakeModelContextDatabase alloc] init];
    database.nextError = [NSError errorWithDomain:@"DBKFakeDatabase"
                                             code:123
                                         userInfo:@{ NSLocalizedDescriptionKey: @"Write failed." }];
    DBKModelContext *context = [[DBKModelContext alloc] initWithDatabase:database];
    DBKPostPersistableModel *post = [[DBKPostPersistableModel alloc] init];
    post.title = @"Hello";

    NSError *error = nil;
    XCTAssertFalse([context save:post error:&error]);

    XCTAssertEqualObjects(error.domain, DBKModelContextErrorDomain);
    XCTAssertEqual(error.code, DBKModelContextErrorDatabaseWriteFailed);
    XCTAssertEqualObjects(post.lastFailure, error);
    XCTAssertEqualObjects(post.events, (@[ @"beforeSave", @"afterSaveFailed" ]));
}

- (void)testBeforeSaveCanRejectWithoutExecutingSQL {
    DBKFakeModelContextDatabase *database = [[DBKFakeModelContextDatabase alloc] init];
    DBKModelContext *context = [[DBKModelContext alloc] initWithDatabase:database];
    DBKPostPersistableModel *post = [[DBKPostPersistableModel alloc] init];
    post.rejectBeforeSave = YES;

    NSError *error = nil;
    XCTAssertFalse([context save:post error:&error]);

    XCTAssertEqualObjects(error.domain, @"DBKPostPersistableModel");
    XCTAssertEqual(database.executedSQL.count, (NSUInteger)0);
    XCTAssertEqualObjects(post.events, (@[ @"beforeSave" ]));
}

- (void)testRejectsUnsafeTableNameBeforeExecutingSQL {
    DBKFakeModelContextDatabase *database = [[DBKFakeModelContextDatabase alloc] init];
    DBKModelContext *context = [[DBKModelContext alloc] initWithDatabase:database];
    DBKUnsafePersistableModel *model = [[DBKUnsafePersistableModel alloc] init];
    model.title = @"Unsafe";

    NSError *error = nil;
    XCTAssertFalse([context save:model error:&error]);

    XCTAssertEqualObjects(error.domain, DBKModelContextErrorDomain);
    XCTAssertEqual(error.code, DBKModelContextErrorInvalidIdentifier);
    XCTAssertEqual(database.executedSQL.count, (NSUInteger)0);
}

- (void)testUpdateAndDeleteIncludeExplicitPersistenceScope {
    DBKFakeModelContextDatabase *database = [[DBKFakeModelContextDatabase alloc] init];
    database.nextResult = [[DBKResult alloc] initWithRows:@[
        [[DBKRow alloc] initWithValues:@{
            @"id": @42, @"tenant_id": @7, @"title": @"Updated", @"message": @"Body"
        }]
    ] rowsAffected:1];
    DBKModelContext *context = [[DBKModelContext alloc] initWithDatabase:database];
    DBKTenantPersistableModel *post = [[DBKTenantPersistableModel alloc] init];
    post.postID = @42;
    post.tenantID = @7;
    post.title = @"Updated";
    post.message = @"Body";

    XCTAssertTrue([context save:post error:NULL]);
    XCTAssertTrue([database.executedSQL.lastObject containsString:
        @"WHERE \"id\" = $3 AND \"tenant_id\" = $4"]);
    XCTAssertEqualObjects(database.executedParameters.lastObject,
                          (@[ @"Body", @"Updated", @42, @7 ]));

    database.nextResult = [[DBKResult alloc] initWithRows:@[
        [[DBKRow alloc] initWithValues:@{ @"id": @42 }]
    ] rowsAffected:1];
    XCTAssertTrue([context deleteModel:post error:NULL]);
    XCTAssertTrue([database.executedSQL.lastObject containsString:
        @"WHERE \"id\" = $1 AND \"tenant_id\" = $2"]);
    XCTAssertEqualObjects(database.executedParameters.lastObject, (@[ @42, @7 ]));
}

- (void)testPersistenceScopeCannotBeNil {
    DBKFakeModelContextDatabase *database = [[DBKFakeModelContextDatabase alloc] init];
    DBKModelContext *context = [[DBKModelContext alloc] initWithDatabase:database];
    DBKTenantPersistableModel *post = [[DBKTenantPersistableModel alloc] init];
    post.postID = @42;
    post.title = @"Updated";

    NSError *error = nil;
    XCTAssertFalse([context save:post error:&error]);
    XCTAssertEqual(error.code, DBKModelContextErrorInvalidModel);
    XCTAssertEqual(database.executedSQL.count, 0u);
}

- (void)testFiniteDeadlineIsPropagatedOrRejected {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:1.0];
    DBKDeadlineModelContextDatabase *deadlineDatabase =
        [[DBKDeadlineModelContextDatabase alloc] init];
    deadlineDatabase.nextResult = [[DBKResult alloc] initWithRows:@[
        [[DBKRow alloc] initWithValues:@{
            @"id": @42, @"title": @"Hello", @"message": @"Body", @"created_at": @"now"
        }]
    ] rowsAffected:1];
    DBKModelContext *context = [[DBKModelContext alloc] initWithDatabase:deadlineDatabase];
    DBKPostPersistableModel *post = [[DBKPostPersistableModel alloc] init];
    post.title = @"Hello";
    post.message = @"Body";

    XCTAssertTrue([context save:post deadline:deadline error:NULL]);
    XCTAssertEqualObjects(deadlineDatabase.receivedDeadline, deadline);

    DBKFakeModelContextDatabase *plainDatabase = [[DBKFakeModelContextDatabase alloc] init];
    context = [[DBKModelContext alloc] initWithDatabase:plainDatabase];
    post = [[DBKPostPersistableModel alloc] init];
    post.title = @"Hello";
    NSError *error = nil;
    XCTAssertFalse([context save:post deadline:deadline error:&error]);
    XCTAssertEqual(error.code, DBKModelContextErrorDeadlineUnsupported);
}

- (void)testMissingExplicitPersistenceMetadataFailsWithoutException {
    DBKModelContext *context = [[DBKModelContext alloc]
        initWithDatabase:[[DBKFakeModelContextDatabase alloc] init]];
    NSError *error = nil;

    XCTAssertFalse([context save:[[DBKIncompletePersistableModel alloc] init] error:&error]);
    XCTAssertEqual(error.code, DBKModelContextErrorInvalidModel);
}

@end
