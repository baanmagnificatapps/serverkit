#import <Foundation/Foundation.h>

#import <DatabaseKit/DBKDatabase.h>
#import <DatabaseKit/DBKModelMapper.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString * const DBKModelContextErrorDomain;

typedef NS_ENUM(NSInteger, DBKModelContextErrorCode) {
    DBKModelContextErrorInvalidModel = 1,
    DBKModelContextErrorInvalidIdentifier = 2,
    DBKModelContextErrorMissingPrimaryKeyMapping = 3,
    DBKModelContextErrorDatabaseWriteFailed = 4,
    DBKModelContextErrorMappingFailed = 5,
    DBKModelContextErrorCallbackFailed = 6,
    DBKModelContextErrorRecordNotFound = 7,
    DBKModelContextErrorDeadlineUnsupported = 8
};

/// Opt-in protocol for models that can be persisted by DBKModelContext.
///
/// This is intentionally separate from DBKModel so SQL-first row mapping can
/// continue to work without automatic insert/update/delete behavior.
@protocol DBKPersistableModel <DBKModel>

+ (NSString *)tableName;
+ (NSString *)primaryKeyColumn;
+ (NSSet<NSString *> *)writableColumns;

/// Columns included with the primary key in UPDATE and DELETE predicates.
/// Return an empty set to explicitly permit primary-key-only persistence.
+ (NSSet<NSString *> *)persistenceScopeColumns;

@optional
- (BOOL)beforeSave:(NSError **)error;
- (void)afterSave;
- (void)afterSaveFailedWithError:(NSError *)error;
- (BOOL)beforeDelete:(NSError **)error;
- (void)afterDelete;
- (void)afterDeleteFailedWithError:(NSError *)error;

@end

/// Small opt-in persistence context for DBKPersistableModel objects.
///
/// The context owns the database dependency. Models remain plain Objective-C
/// objects and do not hold shared database state.
@interface DBKModelContext : NSObject

@property (nonatomic, strong, readonly) id<DBKDatabase> database;

- (instancetype)init NS_UNAVAILABLE;
- (instancetype)initWithDatabase:(id<DBKDatabase>)database NS_DESIGNATED_INITIALIZER;

- (BOOL)save:(id<DBKPersistableModel>)model error:(NSError **)error;
- (BOOL)save:(id<DBKPersistableModel>)model
    deadline:(NSDate *)deadline
       error:(NSError **)error;
- (BOOL)deleteModel:(id<DBKPersistableModel>)model error:(NSError **)error;
- (BOOL)deleteModel:(id<DBKPersistableModel>)model
           deadline:(NSDate *)deadline
              error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
