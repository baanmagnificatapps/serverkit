#import "MCPTool.h"
#import "../Platform/SKNumber.h"
#import "../Platform/SKJSON.h"
#include <math.h>

static BOOL MCPValidToolName(NSString *name) {
    if (name.length == 0 || name.length > 128) return NO;
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
        @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.-"];
    return [name rangeOfCharacterFromSet:[allowed invertedSet]].location == NSNotFound;
}

static void MCPRequireJSONDictionary(NSDictionary<NSString *, id> *dictionary,
                                     NSString *label) {
    if (dictionary == nil || !SKJSONObjectIsValid(dictionary)) {
        [NSException raise:NSInvalidArgumentException
                    format:@"%@ must be a valid JSON object.", label];
    }
}

static BOOL MCPToolIsJSONBoolean(NSNumber *number) {
    return SKNumberIsBoolean(number);
}

static BOOL MCPToolIsFiniteNumber(id value) {
    return [value isKindOfClass:[NSNumber class]] && !MCPToolIsJSONBoolean(value) &&
        isfinite([value doubleValue]);
}

static BOOL MCPToolIsNonnegativeInteger(id value) {
    if (!MCPToolIsFiniteNumber(value)) return NO;
    double number = [value doubleValue];
    return number >= 0 && floor(number) == number;
}

static NSSet<NSString *> *MCPSupportedSchemaTypes(void) {
    static NSSet<NSString *> *types;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        types = [NSSet setWithArray:@[
            @"object", @"array", @"string", @"boolean", @"number", @"integer", @"null"
        ]];
    });
    return types;
}

static NSSet<NSString *> *MCPSupportedSchemaKeywords(void) {
    static NSSet<NSString *> *keywords;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        keywords = [NSSet setWithArray:@[
            @"$schema", @"$id", @"$comment", @"title", @"description", @"default",
            @"examples", @"deprecated", @"readOnly", @"writeOnly", @"type", @"enum",
            @"const", @"required", @"properties", @"additionalProperties", @"items",
            @"minLength", @"maxLength", @"format", @"pattern", @"minimum", @"maximum",
            @"exclusiveMinimum", @"exclusiveMaximum", @"minItems", @"maxItems",
            @"uniqueItems", @"minProperties", @"maxProperties", @"allOf", @"anyOf",
            @"oneOf", @"not"
        ]];
    });
    return keywords;
}

static void MCPInvalidSchema(NSString *label, NSString *path, NSString *reason) {
    [NSException raise:NSInvalidArgumentException format:@"%@ at %@ %@", label, path, reason];
}

static void MCPValidateSchemaDefinition(NSDictionary<NSString *, id> *schema,
                                        NSString *label,
                                        NSString *path) {
    for (NSString *key in schema) {
        if (![MCPSupportedSchemaKeywords() containsObject:key]) {
            MCPInvalidSchema(label, path,
                             [NSString stringWithFormat:@"uses unsupported keyword '%@'.", key]);
        }
    }

    id type = schema[@"type"];
    if (type != nil) {
        NSArray *types = [type isKindOfClass:[NSArray class]] ? type : @[type];
        if (types.count == 0) MCPInvalidSchema(label, path, @"has an empty type list.");
        for (id candidate in types) {
            if (![candidate isKindOfClass:[NSString class]] ||
                ![MCPSupportedSchemaTypes() containsObject:candidate]) {
                MCPInvalidSchema(label, path, @"contains an unsupported type.");
            }
        }
    }

    if (schema[@"enum"] != nil && ![schema[@"enum"] isKindOfClass:[NSArray class]]) {
        MCPInvalidSchema(label, path, @"requires enum to be an array.");
    }
    if (schema[@"required"] != nil) {
        if (![schema[@"required"] isKindOfClass:[NSArray class]]) {
            MCPInvalidSchema(label, path, @"requires required to be an array.");
        }
        for (id key in schema[@"required"]) {
            if (![key isKindOfClass:[NSString class]]) {
                MCPInvalidSchema(label, path, @"requires string property names in required.");
            }
        }
    }

    id properties = schema[@"properties"];
    if (properties != nil && ![properties isKindOfClass:[NSDictionary class]]) {
        MCPInvalidSchema(label, path, @"requires properties to be an object.");
    }
    for (NSString *key in (NSDictionary *)(properties ?: @{})) {
        id child = properties[key];
        if (![child isKindOfClass:[NSDictionary class]]) {
            MCPInvalidSchema(label, path, @"requires every property schema to be an object.");
        }
        MCPValidateSchemaDefinition(child, label,
                                    [NSString stringWithFormat:@"%@.properties.%@", path, key]);
    }

    id additional = schema[@"additionalProperties"];
    if (additional != nil) {
        if ([additional isKindOfClass:[NSDictionary class]]) {
            MCPValidateSchemaDefinition(additional, label,
                                        [path stringByAppendingString:@".additionalProperties"]);
        } else if (![additional isKindOfClass:[NSNumber class]] ||
                   !MCPToolIsJSONBoolean(additional)) {
            MCPInvalidSchema(label, path,
                             @"requires additionalProperties to be a boolean or schema object.");
        }
    }

    id items = schema[@"items"];
    if (items != nil) {
        if (![items isKindOfClass:[NSDictionary class]]) {
            MCPInvalidSchema(label, path, @"requires items to be a schema object.");
        }
        MCPValidateSchemaDefinition(items, label, [path stringByAppendingString:@".items"]);
    }

    for (NSString *keyword in @[@"minLength", @"maxLength", @"minItems", @"maxItems",
                                  @"minProperties", @"maxProperties"]) {
        if (schema[keyword] != nil && !MCPToolIsNonnegativeInteger(schema[keyword])) {
            MCPInvalidSchema(label, path,
                             [NSString stringWithFormat:@"requires %@ to be a nonnegative integer.", keyword]);
        }
    }
    for (NSString *keyword in @[@"minimum", @"maximum", @"exclusiveMinimum",
                                  @"exclusiveMaximum"]) {
        if (schema[keyword] != nil && !MCPToolIsFiniteNumber(schema[keyword])) {
            MCPInvalidSchema(label, path,
                             [NSString stringWithFormat:@"requires %@ to be a finite number.", keyword]);
        }
    }
    if (schema[@"uniqueItems"] != nil &&
        (![schema[@"uniqueItems"] isKindOfClass:[NSNumber class]] ||
         !MCPToolIsJSONBoolean(schema[@"uniqueItems"]))) {
        MCPInvalidSchema(label, path, @"requires uniqueItems to be a boolean.");
    }
    if (schema[@"format"] && ![schema[@"format"] isEqual:@"date-time"])
        MCPInvalidSchema(label, path, @"requires the date-time format.");
    if (schema[@"pattern"] != nil) {
        if (![schema[@"pattern"] isKindOfClass:[NSString class]] ||
            [NSRegularExpression regularExpressionWithPattern:schema[@"pattern"]
                                                       options:0 error:NULL] == nil) {
            MCPInvalidSchema(label, path, @"contains an invalid regular-expression pattern.");
        }
    }

    for (NSString *keyword in @[@"allOf", @"anyOf", @"oneOf"]) {
        id collection = schema[keyword];
        if (collection == nil) continue;
        if (![collection isKindOfClass:[NSArray class]] || [collection count] == 0) {
            MCPInvalidSchema(label, path,
                             [NSString stringWithFormat:@"requires %@ to be a nonempty schema array.", keyword]);
        }
        NSUInteger index = 0;
        for (id child in collection) {
            if (![child isKindOfClass:[NSDictionary class]]) {
                MCPInvalidSchema(label, path,
                                 [NSString stringWithFormat:@"requires schemas in %@.", keyword]);
            }
            MCPValidateSchemaDefinition(child, label,
                                        [NSString stringWithFormat:@"%@.%@[%lu]", path, keyword,
                                                                   (unsigned long)index]);
            index += 1;
        }
    }
    if (schema[@"not"] != nil) {
        if (![schema[@"not"] isKindOfClass:[NSDictionary class]]) {
            MCPInvalidSchema(label, path, @"requires not to be a schema object.");
        }
        MCPValidateSchemaDefinition(schema[@"not"], label, [path stringByAppendingString:@".not"]);
    }
}

@implementation MCPTool

- (instancetype)initWithName:(NSString *)name
                        title:(NSString *)title
                  description:(NSString *)description
                  inputSchema:(NSDictionary<NSString *, id> *)inputSchema
                 outputSchema:(NSDictionary<NSString *, id> *)outputSchema
                  annotations:(NSDictionary<NSString *, id> *)annotations
              securitySchemes:(NSArray<NSDictionary<NSString *, id> *> *)securitySchemes
                     metadata:(NSDictionary<NSString *, id> *)metadata
                      handler:(MCPToolHandler)handler {
    if (!MCPValidToolName(name)) {
        [NSException raise:NSInvalidArgumentException
                    format:@"MCP tool names must be 1-128 ASCII letters, digits, '.', '_', or '-'."];
    }
    if (description.length == 0 || handler == nil) {
        [NSException raise:NSInvalidArgumentException
                    format:@"MCP tools require a description and handler."];
    }
    MCPRequireJSONDictionary(inputSchema, @"Input schema");
    if (outputSchema != nil) MCPRequireJSONDictionary(outputSchema, @"Output schema");
    if (annotations != nil) MCPRequireJSONDictionary(annotations, @"Annotations");
    if (securitySchemes != nil && !SKJSONObjectIsValid(securitySchemes)) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Security schemes must be a valid JSON array."];
    }
    for (id scheme in securitySchemes ?: @[]) {
        if (![scheme isKindOfClass:[NSDictionary class]]) {
            [NSException raise:NSInvalidArgumentException
                        format:@"Every security scheme must be a JSON object."];
        }
    }
    if (metadata != nil) MCPRequireJSONDictionary(metadata, @"Tool metadata");
    MCPValidateSchemaDefinition(inputSchema, @"Input schema", @"$");
    if (outputSchema != nil) MCPValidateSchemaDefinition(outputSchema, @"Output schema", @"$");

    self = [super init];
    if (self) {
        _name = [name copy];
        _title = [title copy];
        _toolDescription = [description copy];
        _inputSchema = [inputSchema copy];
        _outputSchema = [outputSchema copy];
        _annotations = [annotations copy];
        _securitySchemes = [securitySchemes copy];
        _metadata = [metadata copy];
        _handler = [handler copy];
    }
    return self;
}

- (instancetype)initWithName:(NSString *)name
                        title:(NSString *)title
                  description:(NSString *)description
                  inputSchema:(NSDictionary<NSString *, id> *)inputSchema
                 outputSchema:(NSDictionary<NSString *, id> *)outputSchema
                  annotations:(NSDictionary<NSString *, id> *)annotations
                      handler:(MCPToolHandler)handler {
    return [self initWithName:name
                        title:title
                  description:description
                  inputSchema:inputSchema
                 outputSchema:outputSchema
                  annotations:annotations
              securitySchemes:nil
                     metadata:nil
                      handler:handler];
}

- (instancetype)initWithName:(NSString *)name
                  description:(NSString *)description
                  inputSchema:(NSDictionary<NSString *, id> *)inputSchema
                      handler:(MCPToolHandler)handler {
    return [self initWithName:name
                        title:nil
                  description:description
                  inputSchema:inputSchema
                  outputSchema:nil
                  annotations:nil
              securitySchemes:nil
                     metadata:nil
                      handler:handler];
}

@end
