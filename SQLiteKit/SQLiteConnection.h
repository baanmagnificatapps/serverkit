#import <DatabaseKit/DatabaseKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Errors use SQLite result codes. SQLITE_INTERRUPT indicates a deadline.
FOUNDATION_EXPORT NSString *const SQLiteConnectionErrorDomain;

/// One lazy, serialized connection. Use a local file or :memory:.
/// Calls are synchronous. Use the transaction/session handle inside its block.
@interface SQLiteConnection : NSObject <DBKTransactionalDatabase, DBKMigrationStorage>

@property (nonatomic, copy, readonly) NSString *path;

/// Uses SERVERKIT_SQLITE_PATH or Database/app.sqlite3. Tests use :memory:.
+ (instancetype)connectionFromEnvironment;
- (instancetype)initWithPath:(NSString *)path;
- (instancetype)initReadOnlyWithPath:(NSString *)path;
- (instancetype)init NS_UNAVAILABLE;

- (BOOL)connectWithError:(NSError **)error;
/// Ends the current connection. The next operation reopens it.
- (void)disconnect;

@end

NS_ASSUME_NONNULL_END
