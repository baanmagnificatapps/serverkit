#import <Foundation/Foundation.h>

// Shared input corpus, used at each independent entry point. Expected outcomes
// are explicit test data, never calculated by the production validator.
static inline NSArray<NSString *> *SKRejectedPathCases(void) {
    NSMutableArray<NSString *> *paths = [@[
        @"/../../", @"/.", @"/..", @"/a/./b", @"/a/../b", @"/a/..",
        @"/%2e", @"/%2E%2e/", @"/.%2e/", @"/%2e./", @"/a/%2e%2e/b",
        @"/a%2fb", @"/a%2Fb", @"/a%5cb", @"/a%5Cb", @"/a\\b",
        @"//a", @"///a", @"/a//b", @"/a//", @"//",
        @"/%252e%252e/", @"/%25252e%25252e/", @"/a%252fb", @"/a%255cb",
        @"/a%2500", @"/%25%32%65", @"/%252e%252e.txt", @"/%2561dmin",
        @"/bad%", @"/bad%2", @"/bad%GG", @"/bad%0g", @"/bad%u002e",
        @"/%c0%ae%c0%ae", @"/%c0%af", @"/%e0%80%af", @"/%ff", @"/%80",
        @"/%ed%a0%80", @"/%f4%90%80%80", @"/%e2%82", @"/%c2%85",
        @"/a b", @"/a\tb", @"/a\nb", @"/a\rb", @"/a#fragment", @"/a?query",
        @"relative", @"", @"http://localhost/admin", @"https://localhost/admin", @"*"
    ] mutableCopy];
    for (NSUInteger byte = 0; byte < 32; byte++) {
        [paths addObject:[NSString stringWithFormat:@"/bad%%%02lx", (unsigned long)byte]];
    }
    [paths addObject:@"/bad%7f"];
    unichar nul[] = { '/', 'a', 0, 'b' };
    [paths addObject:[NSString stringWithCharacters:nul length:4]];
    return paths;
}

static inline NSArray<NSString *> *SKAcceptedPathCases(void) {
    return @[
        @"/", @"/admin", @"/admin/", @"/report.pdf", @"/.well-known/acme-challenge/token",
        @"/file..txt", @"/...", @"/files/a%20b", @"/caf%C3%A9", @"/%E6%97%A5%E6%9C%AC",
        @"/%F0%9F%98%80", @"/100%25.txt", @"/files/a+b", @"/files/a;b",
        @"/files/a%3fb", @"/files/a%23b", @"/%61dmin", @"/file%2Etxt",
        @"/%E2%88%95", @"/%ef%bc%8e%ef%bc%8e"
    ];
}
