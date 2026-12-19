// Small coverage-guided mutation fuzzer for LLVMFuzzerTestOneInput targets.
//
// When libFuzzer is unavailable this driver lets the same
// targets run with plain clang (or gcc) plus AddressSanitizer/UBSan. When the
// target is compiled with -fsanitize-coverage=trace-pc-guard (clang) or
// -fsanitize-coverage=trace-pc (gcc), inputs that reach new edges or new
// hit-count buckets are kept and mutated further; otherwise it falls back to
// plain random mutation. When a libFuzzer-capable clang is available,
// scripts/fuzz-transport.sh uses libFuzzer instead.
//
// Usage: driver [-max_total_time=SECONDS] [-runs=N] [-seed=N]
//               [-artifact_prefix=PATH] [OUTPUT_CORPUS_DIR] CORPUS_DIR...
// Every corpus file is executed once first (regression), then mutations run
// until the time or run limit. With two or more directories, the first one
// receives newly discovered inputs (as with libFuzzer); a single directory is
// only read.

#include <dirent.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size);
void __sanitizer_set_death_callback(void (*callback)(void)) __attribute__((weak));

enum { MaxInputBytes = 64 * 1024, MaxCorpusEntries = 4096 };

typedef struct {
    uint8_t *bytes;
    size_t length;
} Entry;

static Entry corpus[MaxCorpusEntries];
static size_t corpusCount = 0;
static uint8_t current[MaxInputBytes];
static size_t currentLength = 0;
static char artifactPath[4096] = "crash-input";
static char outputDirectory[4096] = "";

// SanitizerCoverage callbacks. Only the target is instrumented; this file is
// compiled without coverage flags.
enum { CoverageSlots = 1 << 16 };
static uint8_t coverage[CoverageSlots];
static uint8_t seenBuckets[CoverageSlots];
static int coverageInstrumented = 0;
static size_t coveredFeatures = 0;

void __sanitizer_cov_trace_pc_guard_init(uint32_t *start, uint32_t *stop) {
    static uint32_t next = 0;
    if (start == stop || *start) return;
    coverageInstrumented = 1;
    for (uint32_t *guard = start; guard < stop; guard++) *guard = ++next;
}

void __sanitizer_cov_trace_pc_guard(uint32_t *guard) {
    uint32_t index = *guard & (CoverageSlots - 1);
    if (coverage[index] < 255) coverage[index]++;
}

void __sanitizer_cov_trace_pc(void) {
    uintptr_t pc = (uintptr_t)__builtin_return_address(0);
    uint32_t index = (uint32_t)((pc ^ (pc >> 16)) & (CoverageSlots - 1));
    coverageInstrumented = 1;
    if (coverage[index] < 255) coverage[index]++;
}

static uint8_t bucketFor(uint8_t hits) {
    if (hits >= 128) return 1u << 7;
    if (hits >= 32) return 1u << 6;
    if (hits >= 16) return 1u << 5;
    if (hits >= 8) return 1u << 4;
    if (hits >= 4) return 1u << 3;
    return (uint8_t)(1u << (hits - 1));
}

/// Folds this run's coverage into the global map and reports new features.
static int collectNewCoverage(void) {
    int found = 0;
    for (size_t index = 0; index < CoverageSlots; index++) {
        uint8_t hits = coverage[index];
        if (!hits) continue;
        coverage[index] = 0;
        uint8_t bucket = bucketFor(hits);
        if (!(seenBuckets[index] & bucket)) {
            seenBuckets[index] |= bucket;
            coveredFeatures++;
            found = 1;
        }
    }
    return found;
}
static uint64_t rngState = 0x9E3779B97F4A7C15ULL;

static uint64_t nextRandom(void) {
    rngState ^= rngState << 13;
    rngState ^= rngState >> 7;
    rngState ^= rngState << 17;
    return rngState;
}

static size_t randomBelow(size_t bound) {
    return bound == 0 ? 0 : (size_t)(nextRandom() % bound);
}

static void saveCurrentInput(void) {
    int fd = open(artifactPath, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) return;
    size_t written = 0;
    while (written < currentLength) {
        ssize_t count = write(fd, current + written, currentLength - written);
        if (count <= 0) break;
        written += (size_t)count;
    }
    close(fd);
    static const char message[] = "\nFuzzDriver: crashing input saved\n";
    (void)!write(STDERR_FILENO, message, sizeof(message) - 1);
}

static void onFatalSignal(int signalNumber) {
    saveCurrentInput();
    signal(signalNumber, SIG_DFL);
    raise(signalNumber);
}

static void addEntry(const uint8_t *bytes, size_t length) {
    if (corpusCount >= MaxCorpusEntries) return;
    if (length > MaxInputBytes) length = MaxInputBytes;
    uint8_t *copy = malloc(length ? length : 1);
    if (!copy) return;
    memcpy(copy, bytes, length);
    corpus[corpusCount].bytes = copy;
    corpus[corpusCount].length = length;
    corpusCount++;
}

static void loadFile(const char *file) {
    FILE *handle = fopen(file, "rb");
    if (!handle) {
        fprintf(stderr, "FuzzDriver: cannot open %s\n", file);
        return;
    }
    static uint8_t buffer[MaxInputBytes];
    size_t length = fread(buffer, 1, sizeof(buffer), handle);
    fclose(handle);
    addEntry(buffer, length);
}

/// Loads every regular file in a directory, or a single file (for example a
/// saved crashing input to reproduce).
static void loadDirectory(const char *path) {
    struct stat pathInfo;
    if (stat(path, &pathInfo) == 0 && S_ISREG(pathInfo.st_mode)) {
        loadFile(path);
        return;
    }
    DIR *directory = opendir(path);
    if (!directory) {
        fprintf(stderr, "FuzzDriver: cannot open corpus directory %s\n", path);
        return;
    }
    struct dirent *item;
    while ((item = readdir(directory)) != NULL) {
        if (item->d_name[0] == '.') continue;
        char file[4096];
        snprintf(file, sizeof(file), "%s/%s", path, item->d_name);
        struct stat info;
        if (stat(file, &info) != 0 || !S_ISREG(info.st_mode)) continue;
        loadFile(file);
    }
    closedir(directory);
}

static int runCurrent(void) {
    LLVMFuzzerTestOneInput(current, currentLength);
    return collectNewCoverage();
}

static void writeDiscovery(void) {
    if (!outputDirectory[0]) return;
    uint64_t hash = 1469598103934665603ULL;
    for (size_t index = 0; index < currentLength; index++) hash = (hash ^ current[index]) * 1099511628211ULL;
    char path[4096 + 32];
    snprintf(path, sizeof(path), "%s/%016llx", outputDirectory, (unsigned long long)hash);
    FILE *handle = fopen(path, "wb");
    if (!handle) return;
    fwrite(current, 1, currentLength, handle);
    fclose(handle);
}

static const char *const tokens[] = {
    "\r\n", "\r\n\r\n", "\n", "\r", ": ", ":", " ", "\t", "%", "%2e", "%2f", "%00", "%25",
    "/", "//", "/../", "?", "#", "*", "HTTP/1.1", "HTTP/1.0", "HTTP/2.0", "GET ", "POST ",
    "OPTIONS ", "CONNECT ", "Host: ", "Content-Length: ", "Transfer-Encoding: chunked",
    "Expect: 100-continue", "Connection: Upgrade", "Upgrade: websocket",
    "Sec-WebSocket-Version: 13", "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==",
    "Sec-WebSocket-Protocol: chat", "[::1]", "0", "4294967296", "18446744073709551616"
};

static void mutate(void) {
    size_t operations = 1 + randomBelow(4);
    for (size_t step = 0; step < operations; step++) {
        switch (randomBelow(9)) {
            case 0: // Flip a bit.
                if (currentLength) current[randomBelow(currentLength)] ^= (uint8_t)(1u << randomBelow(8));
                break;
            case 1: { // Interesting byte.
                static const uint8_t values[] = { 0x00, 0x01, 0x7d, 0x7e, 0x7f, 0x80, 0x81, 0x88, 0x89,
                                                  0x8a, 0xc0, 0xed, 0xef, 0xf4, 0xf5, 0xff, '\r', '\n' };
                if (currentLength) current[randomBelow(currentLength)] = values[randomBelow(sizeof(values))];
                break;
            }
            case 2: // Random byte.
                if (currentLength) current[randomBelow(currentLength)] = (uint8_t)nextRandom();
                break;
            case 3: { // Delete a range.
                if (!currentLength) break;
                size_t start = randomBelow(currentLength);
                size_t length = 1 + randomBelow(currentLength - start);
                memmove(current + start, current + start + length, currentLength - start - length);
                currentLength -= length;
                break;
            }
            case 4: { // Insert random bytes.
                size_t length = 1 + randomBelow(16);
                if (currentLength + length > MaxInputBytes) break;
                size_t at = randomBelow(currentLength + 1);
                memmove(current + at + length, current + at, currentLength - at);
                for (size_t index = 0; index < length; index++) current[at + index] = (uint8_t)nextRandom();
                currentLength += length;
                break;
            }
            case 5: { // Duplicate a range.
                if (!currentLength) break;
                size_t start = randomBelow(currentLength);
                size_t length = 1 + randomBelow(currentLength - start);
                if (currentLength + length > MaxInputBytes) break;
                size_t at = randomBelow(currentLength + 1);
                uint8_t copy[MaxInputBytes];
                memcpy(copy, current + start, length);
                memmove(current + at + length, current + at, currentLength - at);
                memcpy(current + at, copy, length);
                currentLength += length;
                break;
            }
            case 6: { // Insert a protocol token.
                const char *token = tokens[randomBelow(sizeof(tokens) / sizeof(tokens[0]))];
                size_t length = strlen(token);
                if (currentLength + length > MaxInputBytes) break;
                size_t at = randomBelow(currentLength + 1);
                memmove(current + at + length, current + at, currentLength - at);
                memcpy(current + at, token, length);
                currentLength += length;
                break;
            }
            case 7: { // Splice with another corpus entry.
                if (!corpusCount) break;
                const Entry *other = &corpus[randomBelow(corpusCount)];
                if (!other->length) break;
                size_t keep = randomBelow(currentLength + 1);
                size_t from = randomBelow(other->length);
                size_t length = other->length - from;
                if (keep + length > MaxInputBytes) length = MaxInputBytes - keep;
                memcpy(current + keep, other->bytes + from, length);
                currentLength = keep + length;
                break;
            }
            case 8: // Truncate.
                if (currentLength) currentLength = randomBelow(currentLength + 1);
                break;
        }
    }
}

int main(int argc, char **argv) {
    long maxSeconds = 60;
    long long maxRuns = -1;
    uint64_t seed = (uint64_t)time(NULL) ^ ((uint64_t)getpid() << 32);
    const char *directories[64];
    int directoryCount = 0;
    for (int index = 1; index < argc; index++) {
        const char *argument = argv[index];
        if (strncmp(argument, "-max_total_time=", 16) == 0) maxSeconds = atol(argument + 16);
        else if (strncmp(argument, "-runs=", 6) == 0) maxRuns = atoll(argument + 6);
        else if (strncmp(argument, "-seed=", 6) == 0) seed = strtoull(argument + 6, NULL, 10);
        else if (strncmp(argument, "-artifact_prefix=", 17) == 0)
            snprintf(artifactPath, sizeof(artifactPath), "%scrash-input", argument + 17);
        else if (argument[0] == '-') fprintf(stderr, "FuzzDriver: ignoring option %s\n", argument);
        else directories[directoryCount++] = argument;
        if (directoryCount == sizeof(directories) / sizeof(directories[0])) break;
    }
    if (directoryCount >= 2) snprintf(outputDirectory, sizeof(outputDirectory), "%s", directories[0]);
    for (int index = 0; index < directoryCount; index++) loadDirectory(directories[index]);
    if (seed == 0) seed = 1;
    rngState = seed;
    if (__sanitizer_set_death_callback) __sanitizer_set_death_callback(saveCurrentInput);
    signal(SIGABRT, onFatalSignal);
    signal(SIGSEGV, onFatalSignal);
    signal(SIGBUS, onFatalSignal);
    signal(SIGILL, onFatalSignal);
    signal(SIGTRAP, onFatalSignal);
    signal(SIGFPE, onFatalSignal);

    if (corpusCount == 0) addEntry((const uint8_t *)"", 0);
    for (size_t index = 0; index < corpusCount; index++) {
        memcpy(current, corpus[index].bytes, corpus[index].length);
        currentLength = corpus[index].length;
        runCurrent();
    }
    fprintf(stderr, "FuzzDriver: %zu corpus inputs passed; seed=%llu; coverage guidance %s\n", corpusCount,
            (unsigned long long)seed, coverageInstrumented ? "on" : "off (target not instrumented)");

    time_t started = time(NULL);
    long long runs = 0;
    while ((maxRuns < 0 || runs < maxRuns) && (maxSeconds <= 0 || time(NULL) - started < maxSeconds)) {
        const Entry *base = &corpus[randomBelow(corpusCount)];
        memcpy(current, base->bytes, base->length);
        currentLength = base->length;
        mutate();
        if (runCurrent() && corpusCount < MaxCorpusEntries) {
            addEntry(current, currentLength);
            writeDiscovery();
        }
        runs++;
        if ((runs & 0xFFFF) == 0)
            fprintf(stderr, "FuzzDriver: %lld runs, %ld s, corpus %zu, features %zu\n", runs,
                    (long)(time(NULL) - started), corpusCount, coveredFeatures);
    }
    fprintf(stderr, "FuzzDriver: done, %lld mutated runs in %ld s, corpus %zu, features %zu, no crashes\n", runs,
            (long)(time(NULL) - started), corpusCount, coveredFeatures);
    return 0;
}
