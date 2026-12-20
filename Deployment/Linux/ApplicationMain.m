#import <ServerKit/ServerKit.h>
#if SK_POSTGRES
#import <PostgresKit/PostgresKit.h>
#endif
#include <string.h>

extern int SKConfiguredMain(void);

// Process CLI-only commands before constructing any application dependencies.
int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "db:migrate") == 0) {
        @autoreleasepool {
#if SK_POSTGRES
            NSDictionary *env = NSProcessInfo.processInfo.environment;
            NSString *url = env[@"SERVERKIT_DATABASE_URL"];
            if (!url.length) return 64;
            PGKConnection *db = [[PGKConnection alloc] initWithConnectionString:url];
            DBKSQLMigrator *migrator = [[DBKSQLMigrator alloc] initWithDatabase:db migrationsPath:(env[@"SERVERKIT_MIGRATIONS_PATH"] ?: @"Database/Migrations")];
            NSError *error = nil;
            BOOL success = [db connectWithError:&error] && [migrator migrateWithError:&error];
            [db disconnect];
            if (!success) NSLog(@"Migration failed (%@, %ld)", error.domain, (long)error.code);
            return success ? 0 : 1;
#else
            NSLog(@"Enable the postgres module for migrations");
            return 64;
#endif
        }
    }
    return SKConfiguredMain();
}
