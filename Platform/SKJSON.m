#import "SKJSON.h"
#import "SKNumber.h"
#include "ThirdParty/yyjson/yyjson.h"
#include <math.h>

static NSError *SKJSONError(NSString *message) {
    return [NSError errorWithDomain:NSCocoaErrorDomain code:3840
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

static BOOL SKContainer(id value) {
    return [value isKindOfClass:NSArray.class] || [value isKindOfClass:NSDictionary.class];
}

static NSString *SKString(yyjson_val *v) {
    return [[NSString alloc] initWithBytes:yyjson_get_str(v) length:yyjson_get_len(v)
                                 encoding:NSUTF8StringEncoding];
}

static id SKDecode(yyjson_val *v, unsigned depth) {
    if (!v || depth > 512) return nil;
    if (yyjson_is_str(v)) return SKString(v);
    if (yyjson_is_null(v)) return NSNull.null;
    if (yyjson_is_bool(v)) return [NSNumber numberWithBool:yyjson_get_bool(v)];
    if (yyjson_is_uint(v)) return @(yyjson_get_uint(v));
    if (yyjson_is_sint(v)) return @(yyjson_get_sint(v));
    if (yyjson_is_real(v)) return @(yyjson_get_real(v));
    size_t i, count;
    yyjson_val *key, *child;
    if (yyjson_is_arr(v)) {
        NSMutableArray *items = [NSMutableArray arrayWithCapacity:yyjson_get_len(v)];
        yyjson_arr_foreach(v, i, count, child) {
            id item = SKDecode(child, depth+1);
            if (!item) return nil;
            [items addObject:item];
        }
        return [items copy];
    }
    if (!yyjson_is_obj(v)) return nil;
    NSMutableDictionary *items = [NSMutableDictionary dictionaryWithCapacity:yyjson_get_len(v)];
    yyjson_obj_foreach(v, i, count, key, child) {
        NSString *name = SKString(key);
        id item = SKDecode(child, depth+1);
        if (!item || !name) return nil;
        items[name] = item;
    }
    return [items copy];
}

id SKJSONObjectWithData(NSData *data, NSError **error) {
    yyjson_doc *doc = yyjson_read(data.bytes, data.length, 0);
    yyjson_val *root = yyjson_doc_get_root(doc);
    id result = (yyjson_is_obj(root) || yyjson_is_arr(root)) ? SKDecode(root, 0) : nil;
    yyjson_doc_free(doc);
    if (!result && error) *error = SKJSONError(@"Invalid JSON object or array.");
    return result;
}

static yyjson_mut_val *SKEncode(yyjson_mut_doc *doc, id value, unsigned depth, BOOL sorted) {
    if (!value || depth > 512) return NULL;
    if ([value isKindOfClass:NSString.class]) {
        NSData *bytes = [value dataUsingEncoding:NSUTF8StringEncoding];
        if (!bytes) return NULL;
        return yyjson_mut_strncpy(doc, bytes.bytes ?: "", bytes.length);
    }
    if ([value isKindOfClass:NSNull.class]) return yyjson_mut_null(doc);
    if ([value isKindOfClass:NSNumber.class]) {
        NSNumber *number = value;
        if (SKNumberIsBoolean(number)) return yyjson_mut_bool(doc, number.boolValue);
        char type = number.objCType[0];
        if (strchr("CSILQ", type)) return yyjson_mut_uint(doc, number.unsignedLongLongValue);
        if (strchr("csilq", type)) return yyjson_mut_sint(doc, number.longLongValue);
        double d = number.doubleValue;
        return isfinite(d) ? yyjson_mut_real(doc, d) : NULL;
    }
    if ([value isKindOfClass:NSArray.class]) {
        yyjson_mut_val *arr = yyjson_mut_arr(doc);
        for (id child in (NSArray *)value)
            if (!yyjson_mut_arr_append(arr, SKEncode(doc, child, depth+1, sorted))) return NULL;
        return arr;
    }
    if (![value isKindOfClass:NSDictionary.class]) return NULL;
    NSDictionary *object = value;
    NSArray *keys = object.allKeys;
    for (id key in keys) if (![key isKindOfClass:NSString.class]) return NULL;
    if (sorted) keys = [keys sortedArrayUsingSelector:@selector(compare:)];
    yyjson_mut_val *obj = yyjson_mut_obj(doc);
    for (NSString *key in keys) {
        yyjson_mut_val *name = SKEncode(doc, key, depth, NO);
        yyjson_mut_val *item = SKEncode(doc, object[key], depth+1, sorted);
        if (!yyjson_mut_obj_add(obj, name, item)) return NULL;
    }
    return obj;
}

BOOL SKJSONValueIsValid(id value) {
    yyjson_mut_doc *doc = yyjson_mut_doc_new(NULL);
    BOOL ok = doc && SKEncode(doc, value, 0, NO) != NULL;
    yyjson_mut_doc_free(doc);
    return ok;
}

BOOL SKJSONObjectIsValid(id object) {
    return SKContainer(object) && SKJSONValueIsValid(object);
}

NSData *SKJSONDataWithValue(id value, NSJSONWritingOptions options, NSError **error) {
    BOOL sorted = NO;
#ifdef __APPLE__
    sorted = (options & NSJSONWritingSortedKeys) != 0;
#endif
    yyjson_mut_doc *doc = yyjson_mut_doc_new(NULL);
    yyjson_mut_val *root = doc ? SKEncode(doc, value, 0, sorted) : NULL;
    size_t size = 0;
    char *data = NULL;
    if (root) {
        yyjson_mut_doc_set_root(doc, root);
        data = yyjson_mut_write(doc, options & NSJSONWritingPrettyPrinted ? YYJSON_WRITE_PRETTY : 0, &size);
    }
    yyjson_mut_doc_free(doc);
    if (!data && error) *error = SKJSONError(@"Cannot serialize JSON value.");
    return data ? [NSData dataWithBytesNoCopy:data length:size freeWhenDone:YES] : nil;
}

NSData *SKJSONDataWithObject(id object, NSJSONWritingOptions options, NSError **error) {
    if (SKContainer(object)) return SKJSONDataWithValue(object, options, error);
    if (error) *error = SKJSONError(@"Expected a JSON object or array.");
    return nil;
}
