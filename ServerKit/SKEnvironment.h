#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString * const SKEnvironmentNameDevelopment;
FOUNDATION_EXPORT NSString * const SKEnvironmentNameTest;
FOUNDATION_EXPORT NSString * const SKEnvironmentNameProduction;
FOUNDATION_EXPORT NSString * const SKEnvironmentErrorDomain;

typedef NS_ENUM(NSInteger, SKEnvironmentErrorCode) {
    SKEnvironmentErrorMissingRequiredVariable = 1
};

/// Runtime environment selected from SERVERKIT_ENV.
///
/// ServerKit currently supports three built-in environments: development, test,
/// and production. If SERVERKIT_ENV is unset or empty, development is used.
@interface SKEnvironment : NSObject <NSCopying>

@property (nonatomic, copy, readonly) NSString *name;
@property (nonatomic, copy, readonly) NSDictionary<NSString *, NSString *> *variables;
@property (nonatomic, assign, readonly, getter=isDevelopment) BOOL development;
@property (nonatomic, assign, readonly, getter=isTest) BOOL test;
@property (nonatomic, assign, readonly, getter=isProduction) BOOL production;

+ (instancetype)currentEnvironment;
+ (instancetype)environmentWithName:(NSString *)name;
+ (instancetype)environmentWithName:(NSString *)name
                          variables:(NSDictionary<NSString *, NSString *> *)variables;
+ (BOOL)isKnownEnvironmentName:(NSString *)name;

- (instancetype)initWithName:(NSString *)name
                   variables:(NSDictionary<NSString *, NSString *> *)variables;

- (nullable NSString *)variableForName:(NSString *)name;
- (nullable NSString *)requiredVariableForName:(NSString *)name
                                         error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
