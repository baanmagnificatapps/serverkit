#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSErrorDomain const SKContentErrorDomain;
FOUNDATION_EXPORT NSString * const SKContentErrorPathKey;

typedef NS_ERROR_ENUM(SKContentErrorDomain, SKContentErrorCode) {
    SKContentErrorInvalidSchema = 1,
    SKContentErrorMalformedJSON,
    SKContentErrorInvalidRootObject,
    SKContentErrorUnknownField,
    SKContentErrorMissingRequiredField,
    SKContentErrorTypeMismatch,
    SKContentErrorInvalidDate,
    SKContentErrorAssignmentFailed,
    SKContentErrorLimitExceeded
};

typedef NS_ENUM(NSUInteger, SKContentFieldKind) {
    SKContentFieldKindString,
    SKContentFieldKindNumber,
    SKContentFieldKindBoolean,
    SKContentFieldKindISO8601Date,
    SKContentFieldKindObject,
    SKContentFieldKindArray
};

@protocol SKContent;

/// Describes one explicitly allowed JSON field and its destination property.
@interface SKContentField : NSObject <NSCopying>

@property (nonatomic, assign, readonly) SKContentFieldKind kind;
@property (nonatomic, assign, readonly, getter=isRequired) BOOL required;
@property (nonatomic, copy, readonly, nullable) NSString *propertyName;
@property (nonatomic, assign, readonly, nullable) Class contentClass;
@property (nonatomic, strong, readonly, nullable) SKContentField *elementField;

- (instancetype)init NS_UNAVAILABLE;

+ (instancetype)requiredString;
+ (instancetype)optionalString;
+ (instancetype)requiredNumber;
+ (instancetype)optionalNumber;
+ (instancetype)requiredBoolean;
+ (instancetype)optionalBoolean;
+ (instancetype)requiredISO8601Date;
+ (instancetype)optionalISO8601Date;
+ (instancetype)requiredObjectOfClass:(Class)contentClass;
+ (instancetype)optionalObjectOfClass:(Class)contentClass;
+ (instancetype)requiredArrayOfField:(SKContentField *)elementField;
+ (instancetype)optionalArrayOfField:(SKContentField *)elementField;

/// Returns a copy that assigns the JSON field to `propertyName`.
- (instancetype)mappedToProperty:(NSString *)propertyName;

@end

/// An explicitly declared JSON-to-object mapping. Dictionary keys are incoming
/// JSON field names; descriptors determine types and destination properties.
@protocol SKContent <NSObject>

+ (NSDictionary<NSString *, SKContentField *> *)contentFields;

@optional
/// Defaults to YES. Returning NO permits unrecognized JSON fields, but they are
/// never assigned to the destination object.
+ (BOOL)rejectsUnknownContentFields;

@end

/// Generates an inline JSON Schema using wire keys. Invalid or recursive
/// declarations raise NSInvalidArgumentException.
FOUNDATION_EXPORT NSDictionary *SKJSONSchemaForContentClass(Class<SKContent> contentClass);

/// Decodes JSON-compatible Foundation objects into classes conforming to
/// `SKContent`. Decoder instances may be reused after configuration is complete.
@interface SKContentDecoder : NSObject

/// Maximum combined nested object and array depth. Defaults to 32.
@property (nonatomic, assign) NSUInteger maximumNestingDepth;

/// Maximum number of elements accepted by any one array. Defaults to 10,000.
@property (nonatomic, assign) NSUInteger maximumArrayElements;

/// Maximum UTF-16 length accepted by any one string. Defaults to 1 MiB.
@property (nonatomic, assign) NSUInteger maximumStringLength;

- (nullable id)decodeObjectOfClass:(Class)contentClass
                    fromJSONObject:(nullable id)JSONObject
                             error:(NSError * _Nullable * _Nullable)error;

@end

NS_ASSUME_NONNULL_END
