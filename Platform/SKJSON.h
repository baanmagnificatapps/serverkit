#pragma once
#import <Foundation/Foundation.h>

// The GNUstep SDK does not expose NSJSONWritingSortedKeys.
#ifdef __APPLE__
#define SKJSONWritingSortedKeys NSJSONWritingSortedKeys
#else
#define SKJSONWritingSortedKeys ((NSJSONWritingOptions)(1UL << 16))
#endif

BOOL SKJSONValueIsValid(id value);
BOOL SKJSONObjectIsValid(id object);
NSData *SKJSONDataWithObject(id object, NSJSONWritingOptions options, NSError **error);
NSData *SKJSONDataWithValue(id value, NSJSONWritingOptions options, NSError **error);
id SKJSONObjectWithData(NSData *data, NSError **error);
