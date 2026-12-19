#import <ServerKit/ServerKit.h>
#if SK_POSTGRES
#import <PostgresKit/PostgresKit.h>
#endif
#include <stdlib.h>
#include <stdio.h>

extern void RegisterRoutes(SKApplication *app);
int main(int argc, char **argv) {
    @autoreleasepool {
        NSDictionary *env = NSProcessInfo.processInfo.environment;
        if (argc > 1 && [@(argv[1]) isEqual:@"db:migrate"]) {
#if SK_POSTGRES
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
        SKApplication *app = [SKApplication application];
        if (argc > 1 && [@(argv[1]) isEqual:@"routes"]) {
            RegisterRoutes(app);
            fputs(app.routeListing.UTF8String, stdout);
            return 0;
        }
        NSString *input = env[@"SERVERKIT_PORT"] ?: @"3000";
        if (!input.length || [input rangeOfCharacterFromSet:[[NSCharacterSet decimalDigitCharacterSet] invertedSet]].location != NSNotFound ||
            input.integerValue < 1 || input.integerValue > 65535) return 64;
        if (app.environment.isProduction) {
            [app.configuration applyProductionDefaults];
            NSString *host = env[@"SERVERKIT_ALLOWED_HOST"];
            if (!host.length) {
                NSLog(@"Set SERVERKIT_ALLOWED_HOST to the public hostname");
                return 64;
            }
            app.configuration.allowedHosts = [NSSet setWithObject:host];
        }
        RegisterRoutes(app);
        [app listenOnPort:input.integerValue];
        return 0;
    }
}
