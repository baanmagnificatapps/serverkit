#import "SKHTTPClient.h"

#include <dlfcn.h>
#include <stdint.h>

NSString * const SKHTTPClientErrorDomain = @"SKHTTPClientErrorDomain";

// The few libcurl entry points and option numbers used here. They are part of
// libcurl's stable ABI (curl/curl.h), so no headers are needed at build time.
typedef struct curl_slist curl_slist;
typedef int (*sk_curl_global_init_fn)(long);
typedef void *(*sk_curl_easy_init_fn)(void);
typedef int (*sk_curl_easy_setopt_fn)(void *, int, ...);
typedef int (*sk_curl_easy_perform_fn)(void *);
typedef int (*sk_curl_easy_getinfo_fn)(void *, int, ...);
typedef void (*sk_curl_easy_cleanup_fn)(void *);
typedef const char *(*sk_curl_easy_strerror_fn)(int);
typedef curl_slist *(*sk_curl_slist_append_fn)(curl_slist *, const char *);
typedef void (*sk_curl_slist_free_all_fn)(curl_slist *);

enum {
    SK_CURLOPT_WRITEDATA = 10001,
    SK_CURLOPT_URL = 10002,
    SK_CURLOPT_POSTFIELDS = 10015,
    SK_CURLOPT_HTTPHEADER = 10023,
    SK_CURLOPT_HEADERDATA = 10029,
    SK_CURLOPT_CUSTOMREQUEST = 10036,
    SK_CURLOPT_PROTOCOLS_STR = 10318,
    SK_CURLOPT_WRITEFUNCTION = 20011,
    SK_CURLOPT_HEADERFUNCTION = 20079,
    SK_CURLOPT_POSTFIELDSIZE_LARGE = 30120,
    SK_CURLOPT_NOBODY = 44,
    SK_CURLOPT_HTTPGET = 80,
    SK_CURLOPT_HTTP_VERSION = 84,
    SK_CURLOPT_NOSIGNAL = 99,
    SK_CURLOPT_TIMEOUT_MS = 155,
    SK_CURLOPT_CONNECTTIMEOUT_MS = 156,
    SK_CURL_HTTP_VERSION_2TLS = 4,
    SK_CURLINFO_RESPONSE_CODE = 0x200002,
    SK_CURL_GLOBAL_DEFAULT = 3,
    SK_CURLE_WRITE_ERROR = 23
};

typedef struct {
    sk_curl_easy_init_fn easy_init;
    sk_curl_easy_setopt_fn easy_setopt;
    sk_curl_easy_perform_fn easy_perform;
    sk_curl_easy_getinfo_fn easy_getinfo;
    sk_curl_easy_cleanup_fn easy_cleanup;
    sk_curl_easy_strerror_fn easy_strerror;
    sk_curl_slist_append_fn slist_append;
    sk_curl_slist_free_all_fn slist_free_all;
} sk_curl;

static sk_curl SKCurl;
static BOOL SKCurlLoaded;

static BOOL SKLoadCurl(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *paths[] = {
            getenv("SERVERKIT_LIBCURL_PATH"),
#ifdef __APPLE__
            "/usr/lib/libcurl.4.dylib", "/opt/homebrew/opt/curl/lib/libcurl.4.dylib", "libcurl.4.dylib"
#else
            "libcurl.so.4", "libcurl.so"
#endif
        };
        void *handle = NULL;
        for (size_t i = 0; i < sizeof(paths) / sizeof(*paths) && handle == NULL; ++i) {
            if (paths[i] && *paths[i]) handle = dlopen(paths[i], RTLD_NOW | RTLD_LOCAL);
        }
        if (handle == NULL) return;
        sk_curl_global_init_fn global_init = (sk_curl_global_init_fn)dlsym(handle, "curl_global_init");
        SKCurl.easy_init = (sk_curl_easy_init_fn)dlsym(handle, "curl_easy_init");
        SKCurl.easy_setopt = (sk_curl_easy_setopt_fn)dlsym(handle, "curl_easy_setopt");
        SKCurl.easy_perform = (sk_curl_easy_perform_fn)dlsym(handle, "curl_easy_perform");
        SKCurl.easy_getinfo = (sk_curl_easy_getinfo_fn)dlsym(handle, "curl_easy_getinfo");
        SKCurl.easy_cleanup = (sk_curl_easy_cleanup_fn)dlsym(handle, "curl_easy_cleanup");
        SKCurl.easy_strerror = (sk_curl_easy_strerror_fn)dlsym(handle, "curl_easy_strerror");
        SKCurl.slist_append = (sk_curl_slist_append_fn)dlsym(handle, "curl_slist_append");
        SKCurl.slist_free_all = (sk_curl_slist_free_all_fn)dlsym(handle, "curl_slist_free_all");
        if (!global_init || !SKCurl.easy_init || !SKCurl.easy_setopt || !SKCurl.easy_perform ||
            !SKCurl.easy_getinfo || !SKCurl.easy_cleanup || !SKCurl.easy_strerror ||
            !SKCurl.slist_append || !SKCurl.slist_free_all) {
            dlclose(handle);
            return;
        }
        // Not thread-safe in old libcurl, hence inside dispatch_once.
        if (global_init(SK_CURL_GLOBAL_DEFAULT) != 0) return;
        SKCurlLoaded = YES;
    });
    return SKCurlLoaded;
}

typedef struct {
    __unsafe_unretained NSMutableData *data;
    size_t limit;
    BOOL tooLarge;
} SKCurlBody;

static size_t SKCurlWriteBody(char *bytes, size_t size, size_t count, void *context) {
    SKCurlBody *body = context;
    size_t length = size * count;
    if (body->data.length + length > body->limit) {
        body->tooLarge = YES;
        return 0;  // aborts the transfer with CURLE_WRITE_ERROR
    }
    [body->data appendBytes:bytes length:length];
    return length;
}

static size_t SKCurlWriteHeader(char *bytes, size_t size, size_t count, void *context) {
    NSMutableDictionary<NSString *, NSString *> *headers = (__bridge NSMutableDictionary *)context;
    size_t length = size * count;
    NSString *line = [[NSString alloc] initWithBytes:bytes length:length encoding:NSISOLatin1StringEncoding];
    if ([line hasPrefix:@"HTTP/"]) {
        // A new status line (after 100 Continue): keep only the final headers.
        [headers removeAllObjects];
        return length;
    }
    NSRange colon = [line rangeOfString:@":"];
    if (colon.location != NSNotFound && colon.location > 0) {
        NSCharacterSet *space = [NSCharacterSet whitespaceAndNewlineCharacterSet];
        NSString *name = [[line substringToIndex:colon.location] lowercaseString];
        NSString *value = [[line substringFromIndex:NSMaxRange(colon)] stringByTrimmingCharactersInSet:space];
        headers[[name stringByTrimmingCharactersInSet:space]] = value;
    }
    return length;
}

@interface SKHTTPClientResponse ()
- (instancetype)initWithStatusCode:(NSInteger)statusCode headers:(NSDictionary *)headers body:(NSData *)body;
@end

@implementation SKHTTPClientResponse
- (instancetype)initWithStatusCode:(NSInteger)statusCode headers:(NSDictionary *)headers body:(NSData *)body {
    self = [super init];
    if (self) {
        _statusCode = statusCode;
        _headers = [headers copy];
        _body = [body copy];
    }
    return self;
}
- (NSString *)bodyString { return [[NSString alloc] initWithData:self.body encoding:NSUTF8StringEncoding]; }
@end

static BOOL SKFail(NSError **error, SKHTTPClientErrorCode code, NSString *message) {
    if (error) *error = [NSError errorWithDomain:SKHTTPClientErrorDomain code:code
                                        userInfo:@{ NSLocalizedDescriptionKey: message }];
    return NO;
}

static BOOL SKHeaderPartIsSafe(NSString *value) {
    return [value rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"\r\n"]].location == NSNotFound;
}

@implementation SKHTTPClient

- (instancetype)init {
    self = [super init];
    if (self) {
        _timeout = 30;
        _connectTimeout = 10;
        _maximumResponseBytes = 16 * 1024 * 1024;
    }
    return self;
}

- (SKHTTPClientResponse *)sendRequestWithMethod:(NSString *)method URL:(NSURL *)URL
                                        headers:(NSDictionary<NSString *, NSString *> *)headers
                                           body:(NSData *)body error:(NSError **)error {
    NSString *scheme = URL.scheme.lowercaseString;
    if (!([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"]) || URL.host.length == 0) {
        SKFail(error, SKHTTPClientErrorInvalidRequest, @"Only http and https URLs are supported.");
        return nil;
    }
    NSString *verb = method.uppercaseString;
    NSCharacterSet *token = [[NSCharacterSet characterSetWithCharactersInString:
        @"ABCDEFGHIJKLMNOPQRSTUVWXYZ"] invertedSet];
    if (verb.length == 0 || [verb rangeOfCharacterFromSet:token].location != NSNotFound) {
        SKFail(error, SKHTTPClientErrorInvalidRequest, @"Invalid HTTP method.");
        return nil;
    }
    if (!SKLoadCurl()) {
        SKFail(error, SKHTTPClientErrorLibCurlUnavailable, @"Could not load libcurl.");
        return nil;
    }

    void *curl = SKCurl.easy_init();
    if (curl == NULL) {
        SKFail(error, SKHTTPClientErrorLibCurlUnavailable, @"curl_easy_init failed.");
        return nil;
    }
    curl_slist *headerList = NULL;
    BOOL hasContentType = NO;
    for (NSString *name in headers) {
        NSString *value = headers[name];
        if (!SKHeaderPartIsSafe(name) || !SKHeaderPartIsSafe(value) || name.length == 0 ||
            [name rangeOfString:@":"].location != NSNotFound) {
            SKCurl.slist_free_all(headerList);
            SKCurl.easy_cleanup(curl);
            SKFail(error, SKHTTPClientErrorInvalidRequest, @"Header names and values must not contain line breaks.");
            return nil;
        }
        if ([name caseInsensitiveCompare:@"Content-Type"] == NSOrderedSame) hasContentType = YES;
        NSString *line = [NSString stringWithFormat:@"%@: %@", name, value];
        headerList = SKCurl.slist_append(headerList, line.UTF8String);
    }
    // libcurl adds these on its own for POST; send what the caller asked for.
    if (!hasContentType && body != nil) headerList = SKCurl.slist_append(headerList, "Content-Type:");
    headerList = SKCurl.slist_append(headerList, "Expect:");

    NSMutableDictionary<NSString *, NSString *> *responseHeaders = [NSMutableDictionary dictionary];
    NSMutableData *data = [NSMutableData data];
    SKCurlBody responseBody = { data, self.maximumResponseBytes, NO };
    NSData *requestBody = body ?: [NSData data];

    SKCurl.easy_setopt(curl, SK_CURLOPT_URL, URL.absoluteString.UTF8String);
    SKCurl.easy_setopt(curl, SK_CURLOPT_PROTOCOLS_STR, "http,https");
    SKCurl.easy_setopt(curl, SK_CURLOPT_NOSIGNAL, 1L);
    SKCurl.easy_setopt(curl, SK_CURLOPT_HTTP_VERSION, (long)SK_CURL_HTTP_VERSION_2TLS);
    SKCurl.easy_setopt(curl, SK_CURLOPT_TIMEOUT_MS, (long)(self.timeout * 1000));
    SKCurl.easy_setopt(curl, SK_CURLOPT_CONNECTTIMEOUT_MS, (long)(self.connectTimeout * 1000));
    SKCurl.easy_setopt(curl, SK_CURLOPT_HTTPHEADER, headerList);
    SKCurl.easy_setopt(curl, SK_CURLOPT_WRITEFUNCTION, SKCurlWriteBody);
    SKCurl.easy_setopt(curl, SK_CURLOPT_WRITEDATA, &responseBody);
    SKCurl.easy_setopt(curl, SK_CURLOPT_HEADERFUNCTION, SKCurlWriteHeader);
    SKCurl.easy_setopt(curl, SK_CURLOPT_HEADERDATA, (__bridge void *)responseHeaders);
    if ([verb isEqualToString:@"GET"]) {
        SKCurl.easy_setopt(curl, SK_CURLOPT_HTTPGET, 1L);
    } else if ([verb isEqualToString:@"HEAD"]) {
        SKCurl.easy_setopt(curl, SK_CURLOPT_NOBODY, 1L);
    } else {
        SKCurl.easy_setopt(curl, SK_CURLOPT_POSTFIELDSIZE_LARGE, (int64_t)requestBody.length);
        SKCurl.easy_setopt(curl, SK_CURLOPT_POSTFIELDS, requestBody.bytes);
        SKCurl.easy_setopt(curl, SK_CURLOPT_CUSTOMREQUEST, verb.UTF8String);
    }
    if (body != nil && ([verb isEqualToString:@"GET"] || [verb isEqualToString:@"HEAD"])) {
        SKCurl.slist_free_all(headerList);
        SKCurl.easy_cleanup(curl);
        SKFail(error, SKHTTPClientErrorInvalidRequest, @"GET and HEAD requests cannot have a body.");
        return nil;
    }

    int code = SKCurl.easy_perform(curl);
    long status = 0;
    SKCurl.easy_getinfo(curl, SK_CURLINFO_RESPONSE_CODE, &status);
    NSString *message = code == 0 ? nil : [NSString stringWithUTF8String:SKCurl.easy_strerror(code)];
    SKCurl.slist_free_all(headerList);
    SKCurl.easy_cleanup(curl);

    if (responseBody.tooLarge) {
        SKFail(error, SKHTTPClientErrorResponseTooLarge, @"The response body is larger than maximumResponseBytes.");
        return nil;
    }
    if (code != 0) {
        SKFail(error, SKHTTPClientErrorTransferFailed, message ?: @"The request failed.");
        return nil;
    }
    return [[SKHTTPClientResponse alloc] initWithStatusCode:status headers:responseHeaders body:data];
}

@end
