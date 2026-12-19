#include "transport.h"
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>

static bool hidden(const char *path) {
    while (*path) {
        if (path[0] == '.') return true;
        path += strcspn(path, "/");
        if (*path) path++;
    }
    return false;
}

static const char *content_type(const char *path) {
    static const struct {
        const char *extension, *type;
    } types[] = {{"css", "text/css; charset=utf-8"},
                 {"gif", "image/gif"},
                 {"htm", "text/html; charset=utf-8"},
                 {"html", "text/html; charset=utf-8"},
                 {"ico", "image/x-icon"},
                 {"jpeg", "image/jpeg"},
                 {"jpg", "image/jpeg"},
                 {"js", "application/javascript; charset=utf-8"},
                 {"json", "application/json; charset=utf-8"},
                 {"png", "image/png"},
                 {"svg", "image/svg+xml"},
                 {"txt", "text/plain; charset=utf-8"},
                 {"webp", "image/webp"}};
    const char *dot = strrchr(path, '.');
    if (dot) {
        for (size_t i = 0; i < sizeof(types) / sizeof(*types); i++)
            if (!strcasecmp(dot + 1, types[i].extension)) return types[i].type;
    }
    return "application/octet-stream";
}

int sk_static_file(const char *root, const char *relative, size_t limit, sk_buffer *out, const char **mime) {
    if (!root || !*root || !relative || *relative == '/' || hidden(relative)) return 404;
    char candidate[PATH_MAX], resolved[PATH_MAX];
    int n = snprintf(candidate, sizeof(candidate), "%s/%s", root, relative);
    if (n < 0 || (size_t)n >= sizeof(candidate)) return 404;
    struct stat info;
    if (stat(candidate, &info)) return 404;
    if (S_ISDIR(info.st_mode)) {
        if ((size_t)n + sizeof("/index.html") > sizeof(candidate)) return 404;
        memcpy(candidate + n, "/index.html", sizeof("/index.html"));
    }
    // Allow links inside the configured root, then reopen every resolved
    // component relative to the root descriptor with O_NOFOLLOW.
    if (!realpath(candidate, resolved)) return 404;
    size_t prefix = strlen(root);
    if (strncmp(resolved, root, prefix)) return 404;
    if (root[prefix - 1] != '/' && resolved[prefix++] != '/') return 404;
    const char *child = resolved + prefix;
    if (!*child || hidden(child)) return 404;
    *mime = content_type(child);
    return sk_read_file(root, child, limit, out);
}
