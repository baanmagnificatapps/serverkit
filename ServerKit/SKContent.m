#import "SKContent.h"

#import "../Platform/SKNumber.h"
#import <math.h>

NSErrorDomain const SKContentErrorDomain = @"SKContentErrorDomain";
NSString * const SKContentErrorPathKey = @"SKContentErrorPath";

static BOOL SKContentPropertyNameIsValid(NSString *name);
static BOOL SKContentNumberIsBoolean(NSNumber *number);

@interface SKContentField ()
@property (nonatomic, assign, readwrite) SKContentFieldKind kind;
@property (nonatomic, assign, readwrite, getter=isRequired) BOOL required;
@property (nonatomic, copy, readwrite, nullable) NSString *propertyName;
@property (nonatomic, assign, readwrite, nullable) Class contentClass;
@property (nonatomic, strong, readwrite, nullable) SKContentField *elementField;

- (instancetype)initWithKind:(SKContentFieldKind)kind
                     required:(BOOL)required
                 contentClass:(nullable Class)contentClass
                 elementField:(nullable SKContentField *)elementField;
@end

@implementation SKContentField

- (instancetype)initWithKind:(SKContentFieldKind)kind
                     required:(BOOL)required
                 contentClass:(Class)contentClass
                 elementField:(SKContentField *)elementField {
    self = [super init];
    if (self) {
        _kind = kind;
        _required = required;
        _contentClass = contentClass;
        _elementField = elementField;
    }
    return self;
}

+ (instancetype)fieldWithKind:(SKContentFieldKind)kind required:(BOOL)required {
    return [[self alloc] initWithKind:kind required:required contentClass:nil elementField:nil];
}

+ (instancetype)requiredString {
    return [self fieldWithKind:SKContentFieldKindString required:YES];
}

+ (instancetype)optionalString {
    return [self fieldWithKind:SKContentFieldKindString required:NO];
}

+ (instancetype)requiredNumber {
    return [self fieldWithKind:SKContentFieldKindNumber required:YES];
}

+ (instancetype)optionalNumber {
    return [self fieldWithKind:SKContentFieldKindNumber required:NO];
}

+ (instancetype)requiredBoolean {
    return [self fieldWithKind:SKContentFieldKindBoolean required:YES];
}

+ (instancetype)optionalBoolean {
    return [self fieldWithKind:SKContentFieldKindBoolean required:NO];
}

+ (instancetype)requiredISO8601Date {
    return [self fieldWithKind:SKContentFieldKindISO8601Date required:YES];
}

+ (instancetype)optionalISO8601Date {
    return [self fieldWithKind:SKContentFieldKindISO8601Date required:NO];
}

+ (instancetype)requiredObjectOfClass:(Class)contentClass {
    return [[self alloc] initWithKind:SKContentFieldKindObject
                            required:YES
                        contentClass:contentClass
                        elementField:nil];
}

+ (instancetype)optionalObjectOfClass:(Class)contentClass {
    return [[self alloc] initWithKind:SKContentFieldKindObject
                            required:NO
                        contentClass:contentClass
                        elementField:nil];
}

+ (instancetype)requiredArrayOfField:(SKContentField *)elementField {
    return [[self alloc] initWithKind:SKContentFieldKindArray
                            required:YES
                        contentClass:nil
                        elementField:elementField];
}

+ (instancetype)optionalArrayOfField:(SKContentField *)elementField {
    return [[self alloc] initWithKind:SKContentFieldKindArray
                            required:NO
                        contentClass:nil
                        elementField:elementField];
}

- (instancetype)mappedToProperty:(NSString *)propertyName {
    if (!SKContentPropertyNameIsValid(propertyName)) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Content property names must be simple Objective-C identifiers."];
    }
    SKContentField *field = [self copy];
    field.propertyName = propertyName;
    return field;
}

- (id)copyWithZone:(NSZone *)zone {
    SKContentField *copy = [[[self class] allocWithZone:zone] initWithKind:self.kind
                                                                  required:self.isRequired
                                                              contentClass:self.contentClass
                                                              elementField:[self.elementField copy]];
    copy.propertyName = self.propertyName;
    return copy;
}

@end

@interface SKContentDecoder ()
- (nullable id)decodeContentClass:(Class)contentClass
                           object:(NSDictionary<NSString *, id> *)object
                             path:(NSString *)path
                            depth:(NSUInteger)depth
                            error:(NSError **)error;
- (BOOL)decodeValue:(id)rawValue
           forField:(SKContentField *)field
               path:(NSString *)path
              depth:(NSUInteger)depth
              value:(id _Nullable * _Nonnull)value
              error:(NSError **)error;
- (nullable NSDate *)dateFromISO8601String:(NSString *)value;
- (BOOL)validateField:(SKContentField *)field
                 path:(NSString *)path
          schemaDepth:(NSUInteger)schemaDepth
                error:(NSError **)error;
- (BOOL)failWithCode:(SKContentErrorCode)code
                 path:(NSString *)path
          description:(NSString *)description
                error:(NSError **)error;
@end

@implementation SKContentDecoder

- (instancetype)init {
    self = [super init];
    if (self) {
        _maximumNestingDepth = 32;
        _maximumArrayElements = 10000;
        _maximumStringLength = 1024 * 1024;
    }
    return self;
}

- (id)decodeObjectOfClass:(Class)contentClass
            fromJSONObject:(id)JSONObject
                     error:(NSError **)error {
    if (error != NULL) {
        *error = nil;
    }
    if (contentClass == Nil || ![contentClass conformsToProtocol:@protocol(SKContent)]) {
        [self failWithCode:SKContentErrorInvalidSchema
                      path:@"$"
               description:@"Content class must conform to SKContent."
                     error:error];
        return nil;
    }
    if (![JSONObject isKindOfClass:[NSDictionary class]]) {
        [self failWithCode:SKContentErrorInvalidRootObject
                      path:@"$"
               description:@"JSON content must have an object at its top level."
                     error:error];
        return nil;
    }
    return [self decodeContentClass:contentClass object:JSONObject path:@"$" depth:0 error:error];
}

- (NSDictionary<NSString *, SKContentField *> *)validatedFieldsForClass:(Class)contentClass
                                                                  path:(NSString *)path
                                                                 error:(NSError **)error {
    NSDictionary<NSString *, SKContentField *> *fields = nil;
    @try {
        fields = [contentClass contentFields];
    } @catch (__unused NSException *exception) {
        [self failWithCode:SKContentErrorInvalidSchema
                      path:path
               description:@"Content class could not provide a valid field schema."
                     error:error];
        return nil;
    }
    if (![fields isKindOfClass:[NSDictionary class]]) {
        [self failWithCode:SKContentErrorInvalidSchema
                      path:path
               description:@"Content fields must be declared as a dictionary."
                     error:error];
        return nil;
    }

    NSMutableSet<NSString *> *propertyNames = [NSMutableSet setWithCapacity:fields.count];
    for (id JSONKey in fields) {
        SKContentField *field = fields[JSONKey];
        if (![JSONKey isKindOfClass:[NSString class]] || [JSONKey length] == 0 ||
            ![field isKindOfClass:[SKContentField class]]) {
            [self failWithCode:SKContentErrorInvalidSchema
                          path:path
                   description:@"Content schemas require nonempty JSON keys and SKContentField values."
                         error:error];
            return nil;
        }
        NSString *propertyName = field.propertyName ?: JSONKey;
        if (!SKContentPropertyNameIsValid(propertyName) || [propertyNames containsObject:propertyName]) {
            [self failWithCode:SKContentErrorInvalidSchema
                          path:path
                   description:@"Content schemas require unique, valid destination properties."
                         error:error];
            return nil;
        }
        [propertyNames addObject:propertyName];
        NSString *fieldPath = [path stringByAppendingFormat:@".%@", JSONKey];
        if (![self validateField:field path:fieldPath schemaDepth:0 error:error]) {
            return nil;
        }
    }

    return fields;
}

- (id)decodeContentClass:(Class)contentClass
                   object:(NSDictionary<NSString *, id> *)object
                     path:(NSString *)path
                    depth:(NSUInteger)depth
                    error:(NSError **)error {
    if (depth > self.maximumNestingDepth) {
        [self failWithCode:SKContentErrorLimitExceeded
                      path:path
               description:@"JSON content exceeds the maximum nesting depth."
                     error:error];
        return nil;
    }

    NSDictionary *fields = [self validatedFieldsForClass:contentClass path:path error:error];
    if (!fields) return nil;

    BOOL rejectsUnknownFields = YES;
    if ([contentClass respondsToSelector:@selector(rejectsUnknownContentFields)]) {
        rejectsUnknownFields = [contentClass rejectsUnknownContentFields];
    }
    if (rejectsUnknownFields) {
        for (id JSONKey in object) {
            if (![JSONKey isKindOfClass:[NSString class]] || fields[JSONKey] == nil) {
                NSString *unknownPath = [JSONKey isKindOfClass:[NSString class]]
                                            ? [path stringByAppendingFormat:@".%@", JSONKey]
                                            : path;
                [self failWithCode:SKContentErrorUnknownField
                              path:unknownPath
                       description:@"JSON content contains an unknown field."
                             error:error];
                return nil;
            }
        }
    }

    id instance = [[contentClass alloc] init];
    if (instance == nil) {
        [self failWithCode:SKContentErrorAssignmentFailed
                      path:path
               description:@"Content class could not be initialized."
                     error:error];
        return nil;
    }

    for (NSString *JSONKey in fields) {
        SKContentField *field = fields[JSONKey];
        NSString *fieldPath = [path stringByAppendingFormat:@".%@", JSONKey];
        id rawValue = object[JSONKey];
        if (rawValue == nil || rawValue == [NSNull null]) {
            if (field.isRequired) {
                [self failWithCode:SKContentErrorMissingRequiredField
                              path:fieldPath
                       description:@"JSON content is missing a required field."
                             error:error];
                return nil;
            }
            continue;
        }

        id decodedValue = nil;
        if (![self decodeValue:rawValue
                      forField:field
                          path:fieldPath
                         depth:depth + 1
                         value:&decodedValue
                         error:error]) {
            return nil;
        }

        NSString *propertyName = field.propertyName ?: JSONKey;
        @try {
            [instance setValue:decodedValue forKey:propertyName];
        } @catch (__unused NSException *exception) {
            [self failWithCode:SKContentErrorAssignmentFailed
                          path:fieldPath
                   description:@"Decoded value could not be assigned to its declared property."
                         error:error];
            return nil;
        }
    }
    return instance;
}

- (BOOL)decodeValue:(id)rawValue
           forField:(SKContentField *)field
               path:(NSString *)path
              depth:(NSUInteger)depth
              value:(id *)value
              error:(NSError **)error {
    if (depth > self.maximumNestingDepth) {
        return [self failWithCode:SKContentErrorLimitExceeded
                             path:path
                      description:@"JSON content exceeds the maximum nesting depth."
                            error:error];
    }

    switch (field.kind) {
        case SKContentFieldKindString:
            if (![rawValue isKindOfClass:[NSString class]]) {
                return [self failWithCode:SKContentErrorTypeMismatch
                                     path:path
                              description:@"Expected a JSON string."
                                    error:error];
            }
            if ([rawValue length] > self.maximumStringLength) {
                return [self failWithCode:SKContentErrorLimitExceeded
                                     path:path
                              description:@"JSON string exceeds the configured length limit."
                                    error:error];
            }
            *value = [rawValue copy];
            return YES;

        case SKContentFieldKindNumber:
            if (![rawValue isKindOfClass:[NSNumber class]] ||
                SKContentNumberIsBoolean(rawValue) ||
                !isfinite([rawValue doubleValue])) {
                return [self failWithCode:SKContentErrorTypeMismatch
                                     path:path
                              description:@"Expected a JSON number."
                                    error:error];
            }
            *value = rawValue;
            return YES;

        case SKContentFieldKindBoolean:
            if (![rawValue isKindOfClass:[NSNumber class]] || !SKContentNumberIsBoolean(rawValue)) {
                return [self failWithCode:SKContentErrorTypeMismatch
                                     path:path
                              description:@"Expected a JSON boolean."
                                    error:error];
            }
            *value = rawValue;
            return YES;

        case SKContentFieldKindISO8601Date: {
            if (![rawValue isKindOfClass:[NSString class]]) {
                return [self failWithCode:SKContentErrorTypeMismatch
                                     path:path
                              description:@"Expected an ISO 8601 date string."
                                    error:error];
            }
            if ([rawValue length] > self.maximumStringLength) {
                return [self failWithCode:SKContentErrorLimitExceeded
                                     path:path
                              description:@"ISO 8601 date string exceeds the configured length limit."
                                    error:error];
            }
            NSDate *date = [self dateFromISO8601String:rawValue];
            if (date == nil) {
                return [self failWithCode:SKContentErrorInvalidDate
                                     path:path
                              description:@"Expected a valid ISO 8601 internet date and time."
                                    error:error];
            }
            *value = date;
            return YES;
        }

        case SKContentFieldKindObject:
            if (![rawValue isKindOfClass:[NSDictionary class]]) {
                return [self failWithCode:SKContentErrorTypeMismatch
                                     path:path
                              description:@"Expected a JSON object."
                                    error:error];
            }
            *value = [self decodeContentClass:field.contentClass
                                        object:rawValue
                                          path:path
                                         depth:depth
                                         error:error];
            return *value != nil;

        case SKContentFieldKindArray: {
            if (![rawValue isKindOfClass:[NSArray class]]) {
                return [self failWithCode:SKContentErrorTypeMismatch
                                     path:path
                              description:@"Expected a JSON array."
                                    error:error];
            }
            NSArray *array = rawValue;
            if (array.count > self.maximumArrayElements) {
                return [self failWithCode:SKContentErrorLimitExceeded
                                     path:path
                              description:@"JSON array exceeds the configured element limit."
                                    error:error];
            }
            NSMutableArray *decoded = [NSMutableArray arrayWithCapacity:array.count];
            for (NSUInteger index = 0; index < array.count; ++index) {
                id element = array[index];
                NSString *elementPath = [path stringByAppendingFormat:@"[%lu]", (unsigned long)index];
                if (element == [NSNull null]) {
                    [self failWithCode:SKContentErrorTypeMismatch
                                  path:elementPath
                           description:@"Typed JSON arrays cannot contain null elements."
                                 error:error];
                    return NO;
                }
                id decodedElement = nil;
                if (![self decodeValue:element
                              forField:field.elementField
                                  path:elementPath
                                 depth:depth + 1
                                 value:&decodedElement
                                 error:error]) {
                    return NO;
                }
                [decoded addObject:decodedElement];
            }
            *value = [decoded copy];
            return YES;
        }
    }
    return [self failWithCode:SKContentErrorInvalidSchema
                         path:path
                  description:@"Content field has an unsupported type."
                        error:error];
}

- (BOOL)validateField:(SKContentField *)field
                 path:(NSString *)path
          schemaDepth:(NSUInteger)schemaDepth
                error:(NSError **)error {
    if (schemaDepth > 64) {
        return [self failWithCode:SKContentErrorInvalidSchema
                             path:path
                      description:@"Content field schema is nested too deeply or contains a cycle."
                            error:error];
    }
    if (field.kind > SKContentFieldKindArray) {
        return [self failWithCode:SKContentErrorInvalidSchema
                             path:path
                      description:@"Content field has an unsupported type."
                            error:error];
    }
    if (field.kind == SKContentFieldKindObject &&
        (field.contentClass == Nil ||
         ![field.contentClass conformsToProtocol:@protocol(SKContent)])) {
        return [self failWithCode:SKContentErrorInvalidSchema
                             path:path
                      description:@"Nested object fields must reference an SKContent class."
                            error:error];
    }
    if (field.kind == SKContentFieldKindArray) {
        if (field.elementField == nil) {
            return [self failWithCode:SKContentErrorInvalidSchema
                                 path:path
                          description:@"Array fields must declare an element field."
                                error:error];
        }
        return [self validateField:field.elementField
                              path:[path stringByAppendingString:@"[]"]
                       schemaDepth:schemaDepth + 1
                             error:error];
    }
    return YES;
}

- (NSDate *)dateFromISO8601String:(NSString *)value {
    NSISO8601DateFormatter *formatter = [[NSISO8601DateFormatter alloc] init];
    formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime |
                              NSISO8601DateFormatWithFractionalSeconds;
    NSDate *date = [formatter dateFromString:value];
    if (date != nil) {
        return date;
    }
    formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime;
    return [formatter dateFromString:value];
}

- (BOOL)failWithCode:(SKContentErrorCode)code
                 path:(NSString *)path
          description:(NSString *)description
                error:(NSError **)error {
    if (error != NULL) {
        *error = [NSError errorWithDomain:SKContentErrorDomain
                                    code:code
                                userInfo:@{
            NSLocalizedDescriptionKey: description,
            SKContentErrorPathKey: path
        }];
    }
    return NO;
}

@end

static BOOL SKContentPropertyNameIsValid(NSString *name) {
    if (name.length == 0) {
        return NO;
    }
    NSCharacterSet *firstCharacters =
        [NSCharacterSet characterSetWithCharactersInString:
            @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_"];
    NSCharacterSet *remainingCharacters =
        [NSCharacterSet characterSetWithCharactersInString:
            @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_0123456789"];
    if (![firstCharacters characterIsMember:[name characterAtIndex:0]]) {
        return NO;
    }
    for (NSUInteger index = 1; index < name.length; index += 1) {
        if (![remainingCharacters characterIsMember:[name characterAtIndex:index]]) {
            return NO;
        }
    }
    return YES;
}

static BOOL SKContentNumberIsBoolean(NSNumber *number) {
    return SKNumberIsBoolean(number);
}

static NSDictionary *SKObjectSchema(Class<SKContent> cls, SKContentDecoder *decoder,
                                    NSMutableSet *ancestors, NSUInteger depth);

static NSDictionary *SKFieldSchema(SKContentField *field, SKContentDecoder *decoder,
                                   NSMutableSet *ancestors, NSUInteger depth) {
    if (depth > decoder.maximumNestingDepth)
        [NSException raise:NSInvalidArgumentException format:@"Content schema exceeds decoder depth."];
    switch (field.kind) {
        case SKContentFieldKindString: return @{@"type": @"string"};
        case SKContentFieldKindNumber: return @{@"type": @"number"};
        case SKContentFieldKindBoolean: return @{@"type": @"boolean"};
        case SKContentFieldKindISO8601Date: return @{@"type": @"string", @"format": @"date-time"};
        case SKContentFieldKindObject: return SKObjectSchema(field.contentClass, decoder, ancestors, depth);
        case SKContentFieldKindArray:
            return @{@"type": @"array", @"maxItems": @(decoder.maximumArrayElements),
                     @"items": SKFieldSchema(field.elementField, decoder, ancestors, depth + 1)};
    }
}

static NSDictionary *SKObjectSchema(Class<SKContent> cls, SKContentDecoder *decoder,
                                    NSMutableSet *ancestors, NSUInteger depth) {
    if (![cls conformsToProtocol:@protocol(SKContent)] || [ancestors containsObject:cls])
        [NSException raise:NSInvalidArgumentException format:@"Invalid or recursive content class %@", cls];
    [ancestors addObject:cls];
    NSError *error = nil;
    NSDictionary *fields = [decoder validatedFieldsForClass:cls path:@"$" error:&error];
    if (!fields) [NSException raise:NSInvalidArgumentException format:@"%@", error.localizedDescription];
    NSMutableDictionary *properties = [NSMutableDictionary dictionary];
    NSMutableArray *required = [NSMutableArray array];
    for (NSString *key in [fields.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        SKContentField *field = fields[key];
        NSDictionary *schema = SKFieldSchema(field, decoder, ancestors, depth + 1);
        if (field.isRequired) [required addObject:key];
        else schema = @{@"anyOf": @[schema, @{@"type": @"null"}]};
        properties[key] = schema;
    }
    [ancestors removeObject:cls];
    BOOL extra = [cls respondsToSelector:@selector(rejectsUnknownContentFields)] && ![cls rejectsUnknownContentFields];
    NSMutableDictionary *schema = [@{@"type": @"object", @"properties": [properties copy],
                                     @"additionalProperties": @(extra)} mutableCopy];
    if (required.count) schema[@"required"] = [required copy];
    return [schema copy];
}

NSDictionary *SKJSONSchemaForContentClass(Class<SKContent> contentClass) {
    return SKObjectSchema(contentClass, [SKContentDecoder new], [NSMutableSet set], 0);
}
