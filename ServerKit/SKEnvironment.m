#import "SKEnvironment.h"

#import "../Platform/SKPlatform.h"

NSString * const SKEnvironmentNameDevelopment = @"development";
NSString * const SKEnvironmentNameTest = @"test";
NSString * const SKEnvironmentNameProduction = @"production";
NSString * const SKEnvironmentErrorDomain = @"ServerKit.Environment";

static NSString *SKNormalizedEnvironmentName(NSString *name) {
    NSString *trimmed =
        [name stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return trimmed.lowercaseString;
}

@implementation SKEnvironment

+ (instancetype)currentEnvironment {
    NSDictionary<NSString *, NSString *> *variables = SKProcessEnvironment();
    NSString *name = variables[@"SERVERKIT_ENV"];
    if (name.length == 0) {
        name = SKEnvironmentNameDevelopment;
    }
    return [[self alloc] initWithName:name variables:variables];
}

+ (instancetype)environmentWithName:(NSString *)name {
    return [self environmentWithName:name variables:SKProcessEnvironment()];
}

+ (instancetype)environmentWithName:(NSString *)name
                          variables:(NSDictionary<NSString *,NSString *> *)variables {
    return [[self alloc] initWithName:name variables:variables];
}

+ (BOOL)isKnownEnvironmentName:(NSString *)name {
    NSString *normalizedName = SKNormalizedEnvironmentName(name);
    return [normalizedName isEqualToString:SKEnvironmentNameDevelopment] ||
           [normalizedName isEqualToString:SKEnvironmentNameTest] ||
           [normalizedName isEqualToString:SKEnvironmentNameProduction];
}

- (instancetype)initWithName:(NSString *)name
                   variables:(NSDictionary<NSString *,NSString *> *)variables {
    NSString *normalizedName = SKNormalizedEnvironmentName(name);
    if (![[self class] isKnownEnvironmentName:normalizedName]) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Unknown ServerKit environment: %@", name];
    }

    self = [super init];
    if (self) {
        _name = [normalizedName copy];
        _variables = [variables copy] ?: @{};
    }
    return self;
}

- (BOOL)isDevelopment {
    return [self.name isEqualToString:SKEnvironmentNameDevelopment];
}

- (BOOL)isTest {
    return [self.name isEqualToString:SKEnvironmentNameTest];
}

- (BOOL)isProduction {
    return [self.name isEqualToString:SKEnvironmentNameProduction];
}

- (NSString *)variableForName:(NSString *)name {
    return name.length == 0 ? nil : self.variables[name];
}

- (NSString *)requiredVariableForName:(NSString *)name
                                error:(NSError **)error {
    NSString *value = [self variableForName:name];
    if (value.length > 0) {
        return value;
    }

    if (error != NULL) {
        NSString *description =
            [NSString stringWithFormat:@"Required environment variable is missing: %@", name ?: @""];
        *error = [NSError errorWithDomain:SKEnvironmentErrorDomain
                                     code:SKEnvironmentErrorMissingRequiredVariable
                                 userInfo:@{NSLocalizedDescriptionKey: description}];
    }
    return nil;
}

- (id)copyWithZone:(NSZone *)zone {
    return self;
}

@end
