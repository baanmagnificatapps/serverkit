#import <ServerKit/ServerKit.h>
#if SK_POSTGRES
#import <PostgresKit/PostgresKit.h>
#endif
#if SK_SQLITE
#import <SQLiteKit/SQLiteKit.h>
#endif
#include <string.h>

extern int SKConfiguredMain(void);

// Process CLI-only commands before constructing any application dependencies.
int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "db:migrate") == 0) {
        @autoreleasepool {
#if SK_POSTGRES || SK_SQLITE
            NSDictionary *env = NSProcessInfo.processInfo.environment;
            NSString *url = env[@"SERVERKIT_DATABASE_URL"];
            NSString *path = env[@"SERVERKIT_SQLITE_PATH"];
            id<DBKDatabase> db = nil;
#if SK_SQLITE
#if !SK_POSTGRES
            if (!url && !path) path = @"Database/app.sqlite3";
#endif
            if (!url && path.length) {
                if ([path isEqual:@":memory:"] || [path hasPrefix:@"file:"]) return 64;
                db = [[SQLiteConnection alloc] initWithPath:path];
            }
#endif
#if SK_POSTGRES
            if (!path && url.length) db = [[PGKConnection alloc] initWithConnectionString:url];
#endif
            if (!db) {
                NSLog(@"Set one migration target for an enabled module (SERVERKIT_SQLITE_PATH or SERVERKIT_DATABASE_URL).");
                return 64;
            }
            DBKSQLMigrator *migrator = [[DBKSQLMigrator alloc] initWithDatabase:db migrationsPath:(env[@"SERVERKIT_MIGRATIONS_PATH"] ?: @"Database/Migrations")];
            NSError *error = nil;
            BOOL success = [migrator migrateWithError:&error];
            if (!success) NSLog(@"Migration failed (%@, %ld)", error.domain, (long)error.code);
            return success ? 0 : 1;
#else
            NSLog(@"Enable the sqlite or postgres module for migrations");
            return 64;
#endif
        }
    }
    return SKConfiguredMain();
}
