#pragma once
#import <Foundation/Foundation.h>
#include <dispatch/dispatch.h>
#include <sys/socket.h>
#ifndef __APPLE__
#include <stdlib.h>
#include <string.h>
#include <time.h>
extern char **environ;
#endif
#ifdef __APPLE__
#include <os/lock.h>
typedef os_unfair_lock SKLock;
#define SK_LOCK_INIT OS_UNFAIR_LOCK_INIT
#define SKLockAcquire os_unfair_lock_lock
#define SKLockRelease os_unfair_lock_unlock
#define SK_SEND_FLAGS 0
#define SK_DISPATCH_PROPERTY strong
#define SKDispatchRelease(value) ((void)0)
#define SKDispatchRetain(value) ((void)0)
#define SKQueueContext(queue) ((__bridge void *)(queue))
static inline dispatch_queue_attr_t SKQueueAttributes(dispatch_queue_attr_t base) {
    return dispatch_queue_attr_make_with_autorelease_frequency(base, DISPATCH_AUTORELEASE_FREQUENCY_WORK_ITEM);
}
#else
#include <pthread.h>
typedef pthread_mutex_t SKLock;
#define SK_LOCK_INIT PTHREAD_MUTEX_INITIALIZER
#define SKLockAcquire pthread_mutex_lock
#define SKLockRelease pthread_mutex_unlock
#define SK_SEND_FLAGS MSG_NOSIGNAL
#define SK_DISPATCH_PROPERTY assign
#define SKDispatchRelease(value) do { if (value) dispatch_release(value); } while (0)
#define SKDispatchRetain(value) do { if (value) dispatch_retain(value); } while (0)
#define SKQueueContext(queue) ((void *)(queue))
static inline dispatch_queue_attr_t SKQueueAttributes(dispatch_queue_attr_t base) { return base; }
#endif

// GNUstep snapshots NSProcessInfo.environment at process start, while Apple
// Foundation reflects later setenv()/unsetenv() changes. Read the live
// environment on Linux so tests and runtime reconfiguration behave the same.
static inline NSDictionary<NSString *, NSString *> *SKProcessEnvironment(void) {
#ifdef __APPLE__
    return [[NSProcessInfo processInfo] environment];
#else
    NSMutableDictionary<NSString *, NSString *> *environment = [NSMutableDictionary dictionary];
    for (char **entry = environ; entry != NULL && *entry != NULL; entry++) {
        const char *separator = strchr(*entry, '=');
        if (separator == NULL) {
            continue;
        }
        NSString *name = [[NSString alloc] initWithBytes:*entry
                                                  length:(NSUInteger)(separator - *entry)
                                                encoding:NSUTF8StringEncoding];
        NSString *value = [NSString stringWithUTF8String:separator + 1];
        if (name != nil) {
            environment[name] = value ?: @"";
        }
    }
    return [environment copy];
#endif
}

// GNUstep reports systemUptime in whole seconds. Use the real monotonic clock
// on Linux so shutdown deadlines and elapsed-time checks keep sub-second
// precision, matching Foundation on Apple platforms.
static inline NSTimeInterval SKMonotonicTime(void) {
#ifdef __APPLE__
    return [NSProcessInfo processInfo].systemUptime;
#else
    struct timespec timestamp;
    clock_gettime(CLOCK_MONOTONIC, &timestamp);
    return (NSTimeInterval)timestamp.tv_sec +
           ((NSTimeInterval)timestamp.tv_nsec / 1000000000.0);
#endif
}
