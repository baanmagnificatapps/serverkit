#import "SKLibPQ.h"

@implementation SKLibPQ
+ (instancetype)loadMode:(sk_pg_mode)mode domain:(NSString *)domain
             unavailable:(NSInteger)unavailable missing:(NSInteger)missing error:(NSError **)error {
    SKLibPQ *library = [[self alloc] init];
    bool symbolMissing = false;
    if (sk_pq_load(&library->api, mode, &symbolMissing)) return library;
    if (error) {
        NSString *message = symbolMissing ? @"Loaded libpq is missing required symbols." : @"Could not load libpq.";
        *error = [NSError errorWithDomain:domain code:symbolMissing ? missing : unavailable
                                 userInfo:@{NSLocalizedDescriptionKey: message}];
    }
    return nil;
}

- (void)dealloc { sk_pq_unload(&api); }
@end
