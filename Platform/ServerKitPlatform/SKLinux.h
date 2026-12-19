#pragma once
#import <Foundation/Foundation.h>
#include <dispatch/dispatch.h>
#include <stdint.h>
#include <unistd.h>
#include <errno.h>
#include <string.h>
#include <math.h>
// Older Base headers expose the underlying strings without these aliases.
typedef NSString *NSErrorDomain;
typedef NSString *NSErrorUserInfoKey;
typedef NSString *NSFileAttributeKey;
#ifndef FOUNDATION_EXTERN
#define FOUNDATION_EXTERN FOUNDATION_EXPORT
#endif
#ifndef NS_ERROR_ENUM
#define NS_ERROR_ENUM(domain, name) NS_ENUM(NSInteger, name)
#endif
#ifndef NSJSONWritingFragmentsAllowed
#define NSJSONWritingFragmentsAllowed 0
#endif
#ifndef __unused
#define __unused __attribute__((unused))
#endif
#ifndef QOS_CLASS_DEFAULT
#define QOS_CLASS_DEFAULT DISPATCH_QUEUE_PRIORITY_DEFAULT
#define QOS_CLASS_UTILITY DISPATCH_QUEUE_PRIORITY_LOW
#define QOS_CLASS_USER_INITIATED DISPATCH_QUEUE_PRIORITY_HIGH
#endif
#ifdef SK_BUILDING_FRAMEWORK
// Linux dispatch queues do not drain Objective-C autorelease pools.
static inline dispatch_block_t SKPooledBlock(dispatch_block_t work) {
    // Copy a stack block before capturing it. With Clang 21 and libobjc2,
    // a generic retain can create a heap copy whose result ARC discards,
    // keeping every captured object alive after the callback finishes.
    dispatch_block_t ownedWork = work;
    return ^{ @autoreleasepool { ownedWork(); } };
}
#define dispatch_async(q, ...) dispatch_async(q, SKPooledBlock(__VA_ARGS__))
#define dispatch_after(t, q, ...) dispatch_after(t, q, SKPooledBlock(__VA_ARGS__))
#define dispatch_source_set_event_handler(s, ...) dispatch_source_set_event_handler(s, SKPooledBlock(__VA_ARGS__))
#define dispatch_source_set_cancel_handler(s, ...) dispatch_source_set_cancel_handler(s, SKPooledBlock(__VA_ARGS__))
#endif
