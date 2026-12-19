#pragma once
#import <Foundation/Foundation.h>
#include "ServerKitCore/postgres.h"

// ARC keeps the libpq handle alive until the last connection releases it.
@interface SKLibPQ : NSObject {
@public
    sk_pq api;
}
+ (instancetype)loadMode:(sk_pg_mode)mode domain:(NSString *)domain
             unavailable:(NSInteger)unavailable missing:(NSInteger)missing error:(NSError **)error;
@end
