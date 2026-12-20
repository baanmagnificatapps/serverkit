#import "Developer.h"

static int usage(void) {
    fputs("Usage: serverkit docs [TOPIC] [--json] | context [--json] [--with-db] | db:schema [--json] | mcp [--allow-project] [--allow-tests] [--allow-db]\n", stderr);
    return 64;
}

static BOOL take(NSMutableArray *arguments, NSString *flag) {
    NSUInteger index = [arguments indexOfObject:flag];
    if (index == NSNotFound) return NO;
    [arguments removeObjectAtIndex:index];
    return YES;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 3) return usage();
        NSString *prefix = @(argv[1]), *command = @(argv[2]);
        NSMutableArray *args = [NSMutableArray array];
        for (int i = 3; i < argc; i++) [args addObject:@(argv[i])];
        BOOL docs = [command isEqual:@"docs"];
        NSString *env = NSProcessInfo.processInfo.environment[@"SERVERKIT_ENV"];
        if (!docs && env.length && ![env isEqual:@"development"] && ![env isEqual:@"test"]) {
            fputs("Developer tools require SERVERKIT_ENV=development or test.\n", stderr);
            return 64;
        }
        if ([command isEqual:@"mcp"]) {
            BOOL project = take(args, @"--allow-project");
            BOOL tests = take(args, @"--allow-tests");
            BOOL database = take(args, @"--allow-db");
            return args.count ? usage() : ServeMCP(prefix, project, tests, database);
        }
        BOOL json = take(args, @"--json");
        NSDictionary *result = nil;
        NSString *failure = nil;
        if (docs) {
            if (args.count > 1 || [args.firstObject hasPrefix:@"-"]) return usage();
            result = Documentation(prefix, args.firstObject);
            if (!result) {
                fputs("Unknown or unavailable topic. Run serverkit docs to list topics.\n", stderr);
                return 64;
            }
            if (!json) {
                NSString *text = result[@"markdown"] ?: [result[@"topics"] componentsJoinedByString:@"\n"];
                return puts(text.UTF8String) == EOF ? 1 : 0;
            }
        } else if ([command isEqual:@"context"]) {
            BOOL database = take(args, @"--with-db");
            if (args.count) return usage();
            result = InspectProject(prefix, YES, database, &failure);
        } else if ([command isEqual:@"db:schema"] && !args.count) {
            result = DatabaseSchema(&failure);
        } else return usage();
        NSData *data = result ? SKJSONDataWithObject(result, json ? 0 : NSJSONWritingPrettyPrinted, NULL) : nil;
        if (!data) {
            fprintf(stderr, "%s\n", (failure ?: @"Could not encode developer information.").UTF8String);
            return 1;
        }
        return fwrite(data.bytes, 1, data.length, stdout) == data.length && putchar('\n') != EOF ? 0 : 1;
    }
}
