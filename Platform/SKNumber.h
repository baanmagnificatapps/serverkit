#pragma once
#import <Foundation/Foundation.h>
#ifdef __APPLE__
#import <CoreFoundation/CoreFoundation.h>
#endif
static inline BOOL SKNumberIsBoolean(NSNumber *number) {
#ifdef __APPLE__
    return CFGetTypeID((__bridge CFTypeRef)number) == CFBooleanGetTypeID();
#else
    // GNUstep uses a distinct NSNumber subclass for JSON booleans.
    return [number isKindOfClass:[@(YES) class]];
#endif
}
