#pragma once
#import <Foundation/Foundation.h>

BOOL SKJSONValueIsValid(id value);
BOOL SKJSONObjectIsValid(id object);
NSData *SKJSONDataWithObject(id object, NSJSONWritingOptions options, NSError **error);
NSData *SKJSONDataWithValue(id value, NSJSONWritingOptions options, NSError **error);
id SKJSONObjectWithData(NSData *data, NSError **error);
