#import "SKMockDatabase.h"

#import <DatabaseKit/DBKResult.h>
#import <DatabaseKit/DBKRow.h>

NSErrorDomain const SKMockDatabaseErrorDomain = @"ServerKitTesting.MockDatabase";

@interface SKMockDatabaseQuery ()
@property (nonatomic, copy, readwrite) NSString *SQL;
@property (nonatomic, copy, readwrite) NSArray *parameters;
- (instancetype)initWithSQL:(NSString *)SQL parameters:(NSArray *)parameters;
@end

@implementation SKMockDatabaseQuery
- (instancetype)initWithSQL:(NSString *)SQL parameters:(NSArray *)parameters {
    self = [super init];
    if (self) { _SQL = [SQL copy]; _parameters = [parameters copy]; }
    return self;
}
@end

@interface SKMockDatabaseStub : NSObject
@property (nonatomic, copy) NSString *SQL;
@property (nonatomic, copy) NSArray *parameters;
@property (nonatomic, assign) BOOL matchesAnyParameters;
@property (nonatomic, copy) NSArray<NSDictionary<NSString *, id> *> *rows;
@property (nonatomic, assign) NSInteger rowsAffected;
@end
@implementation SKMockDatabaseStub
@end

@interface SKMockDatabase ()
@property (nonatomic, strong) NSLock *lock;
@property (nonatomic, strong) NSMutableArray<SKMockDatabaseStub *> *stubs;
@property (nonatomic, strong) NSMutableArray<SKMockDatabaseQuery *> *mutableExecutedQueries;
@end

@implementation SKMockDatabase

- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = [[NSLock alloc] init];
        _stubs = [NSMutableArray array];
        _mutableExecutedQueries = [NSMutableArray array];
    }
    return self;
}

- (NSArray<SKMockDatabaseQuery *> *)executedQueries {
    [self.lock lock];
    NSArray *queries = [self.mutableExecutedQueries copy];
    [self.lock unlock];
    return queries;
}

- (void)whenQuery:(NSString *)SQL returnRows:(NSArray<NSDictionary<NSString *,id> *> *)rows {
    if (SQL.length == 0) {
        [NSException raise:NSInvalidArgumentException format:@"A mock database query is required."];
    }
    SKMockDatabaseStub *stub = [[SKMockDatabaseStub alloc] init];
    stub.SQL = SQL;
    stub.parameters = @[];
    stub.matchesAnyParameters = YES;
    stub.rows = [rows copy] ?: @[];
    stub.rowsAffected = rows.count;
    [self.lock lock];
    [self.stubs addObject:stub];
    [self.lock unlock];
}

- (void)whenQuery:(NSString *)SQL parameters:(NSArray *)parameters
        returnRows:(NSArray<NSDictionary<NSString *,id> *> *)rows {
    [self whenQuery:SQL parameters:parameters returnRows:rows rowsAffected:rows.count];
}

- (void)whenQuery:(NSString *)SQL parameters:(NSArray *)parameters
        returnRows:(NSArray<NSDictionary<NSString *,id> *> *)rows
      rowsAffected:(NSInteger)rowsAffected {
    if (SQL.length == 0) {
        [NSException raise:NSInvalidArgumentException format:@"A mock database query is required."];
    }
    SKMockDatabaseStub *stub = [[SKMockDatabaseStub alloc] init];
    stub.SQL = SQL;
    stub.parameters = [parameters copy] ?: @[];
    stub.matchesAnyParameters = NO;
    stub.rows = [rows copy] ?: @[];
    stub.rowsAffected = rowsAffected;
    [self.lock lock];
    [self.stubs addObject:stub];
    [self.lock unlock];
}

- (DBKResult *)execute:(NSString *)SQL parameters:(NSArray *)parameters error:(NSError **)error {
    return [self execute:SQL parameters:parameters deadline:[NSDate distantFuture] error:error];
}

- (DBKResult *)execute:(NSString *)SQL parameters:(NSArray *)parameters
              deadline:(NSDate *)deadline error:(NSError **)error {
    (void)deadline;
    NSArray *actualParameters = parameters ?: @[];
    [self.lock lock];
    SKMockDatabaseQuery *query = [[SKMockDatabaseQuery alloc] initWithSQL:SQL ?: @""
                                                               parameters:actualParameters];
    [self.mutableExecutedQueries addObject:query];
    SKMockDatabaseStub *match = nil;
    for (SKMockDatabaseStub *stub in self.stubs) {
        if ([stub.SQL isEqualToString:SQL] &&
            (stub.matchesAnyParameters || [stub.parameters isEqual:actualParameters])) {
            match = stub;
            break;
        }
    }
    [self.lock unlock];

    if (match == nil) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:SKMockDatabaseErrorDomain code:1
                                     userInfo:@{NSLocalizedDescriptionKey:
                                                    [NSString stringWithFormat:@"No mock result for query: %@ parameters: %@",
                                                     SQL ?: @"", actualParameters]}];
        }
        return nil;
    }
    NSMutableArray<DBKRow *> *rows = [NSMutableArray arrayWithCapacity:match.rows.count];
    for (NSDictionary *values in match.rows) [rows addObject:[[DBKRow alloc] initWithValues:values]];
    return [[DBKResult alloc] initWithRows:rows rowsAffected:match.rowsAffected];
}

- (NSUInteger)executionCountForQuery:(NSString *)SQL {
    NSUInteger count = 0;
    [self.lock lock];
    for (SKMockDatabaseQuery *query in self.mutableExecutedQueries) {
        if ([query.SQL isEqualToString:SQL]) count += 1;
    }
    [self.lock unlock];
    return count;
}

@end
