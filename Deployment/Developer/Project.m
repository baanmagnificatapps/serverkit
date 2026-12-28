#import "Developer.h"
#import <PostgresKit/PostgresKit.h>
#import <SQLiteKit/SQLiteKit.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

// Read only the bundled guide. Topic strings never become paths.
NSDictionary *Documentation(NSString *prefix, NSString *topic) {
    NSString *path = [prefix stringByAppendingPathComponent:@"share/serverkit/developer_documentation.md"];
    NSString *guide = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    if (!guide) return nil;
    NSDictionary *aliases = @{
        @"Your application object": @"app", @"Create an application with optional modules": @"modules",
        @"Application Structure": @"structure", @"Application Tests": @"testing",
        @"SQLite": @"sqlite", @"PostgreSQL Setup": @"postgres", @"Running SQL": @"sql", @"SQL Migrations": @"migrations",
        @"MCP Servers": @"mcp", @"HTML Rendering With ViewKit": @"viewkit",
        @"Asynchronous Routes": @"async", @"Developer tools": @"tools"
    };
    NSMutableArray *topics = [NSMutableArray array];
    NSArray *sections = [guide componentsSeparatedByString:@"\n## "];
    for (NSUInteger i = 1; i < sections.count; i++) {
        NSString *section = sections[i];
        NSString *title = [section componentsSeparatedByString:@"\n"].firstObject;
        NSString *slug = [title.lowercaseString stringByReplacingOccurrencesOfString:@" " withString:@"-"];
        NSString *name = aliases[title] ?: slug;
        [topics addObject:name];
        if ([topic.lowercaseString isEqual:name] || [topic.lowercaseString isEqual:slug]) {
            return @{@"version": SDKVersion, @"topic": name, @"markdown": [@"## " stringByAppendingString:section]};
        }
    }
    if (topic.length) return nil;
    return @{@"version": SDKVersion, @"topics": [topics sortedArrayUsingSelector:@selector(compare:)]};
}

NSDictionary *DatabaseSchema(NSString **failure) {
    NSDictionary *env = NSProcessInfo.processInfo.environment;
    NSString *url = env[@"SERVERKIT_DATABASE_URL"];
    NSString *path = env[@"SERVERKIT_SQLITE_PATH"];
    if (path) {
        if (url || !path.length || [path isEqual:@":memory:"] || [path hasPrefix:@"file:"]) {
            *failure = @"Set only SERVERKIT_SQLITE_PATH to an existing SQLite file.";
            return nil;
        }
        SQLiteConnection *db = [[SQLiteConnection alloc] initReadOnlyWithPath:path];
        NSString *sql = @"SELECT s.name AS relation, c.name, c.type, c.[notnull] AS required, c.pk "
                         "FROM main.sqlite_schema AS s JOIN pragma_table_xinfo(s.name, 'main') AS c "
                         "WHERE s.type IN ('table', 'view') AND s.name NOT GLOB 'sqlite_*' AND c.hidden != 1 "
                         "ORDER BY s.name, c.cid";
        DBKResult *result = [db execute:sql parameters:@[] error:NULL];
        if (!result) {
            *failure = @"Could not inspect SQLite. Check the file and permissions.";
            return nil;
        }
        NSMutableDictionary *tables = [NSMutableDictionary dictionary];
        for (DBKRow *row in result.rows) {
            NSString *table = [row stringForColumn:@"relation"];
            if (!tables[table]) tables[table] = [NSMutableArray array];
            BOOL pk = [[row valueForColumn:@"pk"] boolValue];
            BOOL required = [[row valueForColumn:@"required"] boolValue];
            NSString *type = [row stringForColumn:@"type"];
            [tables[table] addObject:@{@"name": [row stringForColumn:@"name"], @"type": type,
                                       @"nullable": @(!(required || (pk && [type.uppercaseString isEqual:@"INTEGER"]))),
                                       @"primaryKey": @(pk)}];
        }
        return @{@"schema": @"main", @"tables": tables};
    }
    if (!url.length) {
        *failure = @"Set SERVERKIT_DATABASE_URL or SERVERKIT_SQLITE_PATH for a development or test database.";
        return nil;
    }
    NSString *schema = env[@"SERVERKIT_DATABASE_SCHEMA"] ?: @"public";
    PGKConnection *db = [[PGKConnection alloc] initWithConnectionString:url];
    // Never select records, default expressions, comments or function bodies.
    NSString *sql = @"SELECT c.relname AS relation, a.attname AS name, "
        "pg_catalog.format_type(a.atttypid, a.atttypmod) AS type, "
        "NOT a.attnotnull AS nullable, EXISTS (SELECT FROM pg_catalog.pg_constraint k "
        "WHERE k.conrelid=c.oid AND k.contype='p' AND a.attnum=ANY(k.conkey)) AS pk "
        "FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace "
        "JOIN pg_catalog.pg_attribute a ON a.attrelid=c.oid "
        "WHERE n.nspname=$1 AND c.relkind IN ('r','p','v','m','f') "
        "AND a.attnum>0 AND NOT a.attisdropped AND pg_catalog.has_schema_privilege(n.oid,'USAGE') "
        "AND pg_catalog.has_column_privilege(c.oid,a.attnum,'SELECT') ORDER BY c.relname, a.attnum";
    DBKResult *result = nil;
    if ([db connectWithError:NULL]) {
        result = [db execute:sql parameters:@[schema] deadline:[NSDate dateWithTimeIntervalSinceNow:10] error:NULL];
    }
    [db disconnect];
    if (!result) {
        *failure = @"Could not inspect PostgreSQL. Check libpq, connection settings and database permissions.";
        return nil;
    }
    NSMutableDictionary *tables = [NSMutableDictionary dictionary];
    for (DBKRow *row in result.rows) {
        NSString *table = [row stringForColumn:@"relation"];
        if (!tables[table]) tables[table] = [NSMutableArray array];
        [tables[table] addObject:@{@"name": [row stringForColumn:@"name"], @"type": [row stringForColumn:@"type"],
                                   @"nullable": @([[row stringForColumn:@"nullable"] isEqual:@"t"]),
                                   @"primaryKey": @([[row stringForColumn:@"pk"] isEqual:@"t"])}];
    }
    return @{@"schema": schema, @"tables": tables};
}

NSArray *MigrationNames(NSString **failure) {
    NSString *directory = NSProcessInfo.processInfo.environment[@"SERVERKIT_MIGRATIONS_PATH"] ?: @"Database/Migrations";
    NSError *error = nil;
    NSArray *names = [NSFileManager.defaultManager contentsOfDirectoryAtPath:directory error:&error];
    if (!names && [NSFileManager.defaultManager fileExistsAtPath:directory]) {
        *failure = @"Unable to list migration files.";
        return nil;
    }
    NSMutableArray *files = [NSMutableArray array];
    for (NSString *name in names) {
        if (![name hasPrefix:@"."] && [name.pathExtension isEqual:@"sql"]) [files addObject:name];
    }
    return [files sortedArrayUsingSelector:@selector(compare:)];
}

// Only two fixed SDK commands can run. Give them their own process group and
// keep their stdin, build logs and test output off the MCP protocol stream.
static BOOL RunCommand(NSString *prefix, NSMutableData *routes) {
    NSString *cli = [prefix stringByAppendingPathComponent:@"bin/serverkit"];
    char *argv[] = {(char *)cli.fileSystemRepresentation, routes ? "routes" : "test", routes ? "--json" : NULL, NULL};
    int output[2];
    if (pipe(output)) return NO;
    posix_spawn_file_actions_t files;
    posix_spawnattr_t attrs;
    pid_t child = 0;
    BOOL haveFiles = posix_spawn_file_actions_init(&files) == 0;
    BOOL haveAttrs = posix_spawnattr_init(&attrs) == 0;
    BOOL started = haveFiles && haveAttrs &&
        posix_spawnattr_setflags(&attrs, POSIX_SPAWN_SETPGROUP) == 0 &&
        posix_spawnattr_setpgroup(&attrs, 0) == 0 &&
        posix_spawn_file_actions_addopen(&files, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0 &&
        posix_spawn_file_actions_adddup2(&files, output[1], STDOUT_FILENO) == 0 &&
        posix_spawn_file_actions_addclose(&files, output[0]) == 0 &&
        posix_spawn_file_actions_addclose(&files, output[1]) == 0 &&
        posix_spawn(&child, argv[0], &files, &attrs, argv, environ) == 0;
    if (haveFiles) posix_spawn_file_actions_destroy(&files);
    if (haveAttrs) posix_spawnattr_destroy(&attrs);
    close(output[1]);
    BOOL success = NO;
    if (started) {
        struct pollfd fd = {output[0], POLLIN, 0};
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:120];
        int status = 0;
        BOOL eof = NO;
        while (deadline.timeIntervalSinceNow > 0) {
            if (eof) {
                pid_t pid = waitpid(child, &status, WNOHANG);
                if (pid == child) {
                    success = WIFEXITED(status) && WEXITSTATUS(status) == 0;
                    child = 0;
                    break;
                }
                if (pid < 0 && errno != EINTR) break;
                usleep(10000);
                continue;
            }
            int ready = poll(&fd, 1, 200);
            if (ready == 0 || (ready < 0 && errno == EINTR)) continue;
            if (ready < 0) break;
            char buffer[8192];
            ssize_t n = read(fd.fd, buffer, sizeof(buffer));
            if (n < 0 && errno == EINTR) continue;
            if (n < 0 || routes.length + n > 4 * 1024 * 1024) break;
            if (n == 0) eof = YES;
            else [routes appendBytes:buffer length:n];
        }
        if (child > 0) {
            kill(-child, SIGKILL);
            while (waitpid(child, NULL, 0) < 0 && errno == EINTR) {}
        }
    }
    close(output[0]);
    return success;
}

BOOL RunTests(NSString *prefix) {
    return RunCommand(prefix, nil);
}

NSDictionary *InspectProject(NSString *prefix, BOOL context, BOOL database, NSString **failure) {
    NSMutableData *output = [NSMutableData data];
    id inspection = RunCommand(prefix, output) ? SKJSONObjectWithData(output, NULL) : nil;
    if (![inspection isKindOfClass:NSDictionary.class] ||
        ![inspection[@"routes"] isKindOfClass:NSArray.class] || ![inspection[@"tools"] isKindOfClass:NSArray.class]) {
        *failure = @"Project inspection failed. Check serverkit routes --json and send startup logs to stderr.";
        return nil;
    }
    if (!context) return inspection;
    NSMutableDictionary *result = [inspection mutableCopy];
    NSString *modules = [NSString stringWithContentsOfFile:@"build/serverkit-modules.txt"
                                                  encoding:NSUTF8StringEncoding error:NULL];
    result[@"framework"] = @"serverkit";
    result[@"version"] = SDKVersion;
    result[@"modules"] = modules.length ? [modules componentsSeparatedByString:@";"] : @[];
    result[@"commands"] = @[@"serverkit build", @"serverkit test", @"serverkit routes --json", @"serverkit openapi --json", @"serverkit modules --json", @"serverkit docs"];
    NSArray *names = MigrationNames(failure);
    if (!names) return nil;
    result[@"migrations"] = names;
    if (database) {
        NSDictionary *schema = DatabaseSchema(failure);
        if (!schema) return nil;
        result[@"database"] = schema;
    }
    return result;
}
