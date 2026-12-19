#import "SKCookie.h"

static BOOL SKCookieNameIsValid(NSString *name);
static BOOL SKCookieValueIsValid(NSString *value);
static BOOL SKCookieDomainIsValid(NSString *domain);
static NSString *SKCookieHTTPDate(NSDate *date);

@implementation SKCookie

- (instancetype)initWithName:(NSString *)name value:(NSString *)value {
    self = [super init];
    if (self) {
        if (!SKCookieNameIsValid(name) || !SKCookieValueIsValid(value)) {
            [NSException raise:NSInvalidArgumentException
                        format:@"Cookie names and values must use safe RFC 6265 characters."];
        }
        _name = [name copy];
        _value = [value copy];
        _secure = YES;
        _HTTPOnly = YES;
        _sameSitePolicy = SKCookieSameSitePolicyStrict;
        _path = @"/";
    }
    return self;
}

+ (instancetype)cookieWithName:(NSString *)name value:(NSString *)value {
    return [[self alloc] initWithName:name value:value];
}

+ (instancetype)deletionCookieWithName:(NSString *)name {
    SKCookie *cookie = [[self alloc] initWithName:name value:@""];
    cookie.maximumAge = @0;
    cookie.expires = [NSDate dateWithTimeIntervalSince1970:0];
    return cookie;
}

- (id)copyWithZone:(NSZone *)zone {
    SKCookie *copy = [[[self class] allocWithZone:zone] initWithName:self.name value:self.value];
    copy.secure = self.secure;
    copy.HTTPOnly = self.HTTPOnly;
    copy.sameSitePolicy = self.sameSitePolicy;
    copy.path = self.path;
    copy.domain = self.domain;
    copy.expires = self.expires;
    copy.maximumAge = self.maximumAge;
    return copy;
}

- (NSString *)serializedHeaderValue {
    if (!SKCookieNameIsValid(self.name) || !SKCookieValueIsValid(self.value) ||
        (self.path.length > 0 && !SKCookieValueIsValid(self.path)) ||
        (self.domain != nil && !SKCookieDomainIsValid(self.domain)) ||
        (self.maximumAge != nil && self.maximumAge.longLongValue < 0) ||
        self.sameSitePolicy < SKCookieSameSitePolicyStrict ||
        self.sameSitePolicy > SKCookieSameSitePolicyNone ||
        (self.sameSitePolicy == SKCookieSameSitePolicyNone && !self.secure)) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Cookie contains an unsafe or inconsistent attribute."];
    }

    if ([self.name hasPrefix:@"__Host-"] &&
        (!self.secure || ![self.path isEqualToString:@"/"] || self.domain != nil)) {
        [NSException raise:NSInvalidArgumentException
                    format:@"__Host- cookies require Secure, Path=/, and no Domain."];
    }
    if ([self.name hasPrefix:@"__Secure-"] && !self.secure) {
        [NSException raise:NSInvalidArgumentException
                    format:@"__Secure- cookies require Secure."];
    }

    NSMutableString *header = [NSMutableString stringWithFormat:@"%@=%@", self.name, self.value];
    if (self.path.length > 0) {
        [header appendFormat:@"; Path=%@", self.path];
    }
    if (self.domain.length > 0) {
        [header appendFormat:@"; Domain=%@", self.domain];
    }
    if (self.maximumAge != nil) {
        [header appendFormat:@"; Max-Age=%lld", self.maximumAge.longLongValue];
    }
    if (self.expires != nil) {
        [header appendFormat:@"; Expires=%@", SKCookieHTTPDate(self.expires)];
    }
    if (self.secure) {
        [header appendString:@"; Secure"];
    }
    if (self.HTTPOnly) {
        [header appendString:@"; HttpOnly"];
    }
    switch (self.sameSitePolicy) {
        case SKCookieSameSitePolicyStrict:
            [header appendString:@"; SameSite=Strict"];
            break;
        case SKCookieSameSitePolicyLax:
            [header appendString:@"; SameSite=Lax"];
            break;
        case SKCookieSameSitePolicyNone:
            [header appendString:@"; SameSite=None"];
            break;
    }
    return [header copy];
}

@end

static BOOL SKCookieNameIsValid(NSString *name) {
    if (name.length == 0 || ![name canBeConvertedToEncoding:NSASCIIStringEncoding]) {
        return NO;
    }
    NSCharacterSet *tokens = [NSCharacterSet characterSetWithCharactersInString:
        @"!#$%&'*+-.^_`|~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"];
    return [name rangeOfCharacterFromSet:[tokens invertedSet]].location == NSNotFound;
}

static BOOL SKCookieValueIsValid(NSString *value) {
    if (value == nil || ![value canBeConvertedToEncoding:NSASCIIStringEncoding]) {
        return NO;
    }
    for (NSUInteger index = 0; index < value.length; index += 1) {
        unichar character = [value characterAtIndex:index];
        BOOL valid = character == 0x21 ||
                     (character >= 0x23 && character <= 0x2b) ||
                     (character >= 0x2d && character <= 0x3a) ||
                     (character >= 0x3c && character <= 0x5b) ||
                     (character >= 0x5d && character <= 0x7e);
        if (!valid) {
            return NO;
        }
    }
    return YES;
}

static BOOL SKCookieDomainIsValid(NSString *domain) {
    if (domain.length == 0 || domain.length > 253 ||
        ![domain canBeConvertedToEncoding:NSASCIIStringEncoding]) {
        return NO;
    }
    NSString *candidate = [domain hasPrefix:@"."] ? [domain substringFromIndex:1] : domain;
    if (candidate.length == 0 || [candidate hasPrefix:@"."] || [candidate hasSuffix:@"."]) {
        return NO;
    }
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
        @"-0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz."];
    return [candidate rangeOfCharacterFromSet:[allowed invertedSet]].location == NSNotFound &&
           [candidate rangeOfString:@".."].location == NSNotFound;
}

static NSString *SKCookieHTTPDate(NSDate *date) {
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.calendar = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
    formatter.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
    formatter.dateFormat = @"EEE, dd MMM yyyy HH:mm:ss 'GMT'";
    return [formatter stringFromDate:date];
}
