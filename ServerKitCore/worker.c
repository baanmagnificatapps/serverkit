#include <stdint.h>
#include "worker.h"
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <spawn.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <unistd.h>

int sk_spawn(const char *path, char **argv, char **envp, const int *fds, size_t count, int capture[2],
             pid_t *pid) {
    if (count > INT_MAX - 3 || (count && !fds) || !path || !argv || !envp) return EINVAL;
    int *temporaries = calloc(count + 1, sizeof(int));
    if (!temporaries) return ENOMEM;
    size_t copied = 0;
    int outputPipes[2][2] = {{-1, -1}, {-1, -1}};
    int rc = 0, devnull = -1;
    // Copy above the destination range before remapping overlapping descriptors.
    for (; copied < count; copied++) {
        temporaries[copied] = fcntl(fds[copied], F_DUPFD_CLOEXEC, (int)count + 3);
        if (temporaries[copied] < 0) {
            rc = errno;
            goto done;
        }
    }
    if (capture) {
        for (int i = 0; i < 2; i++) {
            if (pipe(outputPipes[i]) || fcntl(outputPipes[i][0], F_SETFD, FD_CLOEXEC) ||
                fcntl(outputPipes[i][1], F_SETFD, FD_CLOEXEC)) {
                rc = errno;
                goto done;
            }
        }
    }
    devnull = open("/dev/null", O_RDONLY | O_CLOEXEC);
    if (devnull < 0) {
        rc = errno;
        goto done;
    }
    {
        posix_spawn_file_actions_t actions;
        int setupError = posix_spawn_file_actions_init(&actions);
        bool actionsInitialized = setupError == 0;
        if (!setupError) setupError = posix_spawn_file_actions_adddup2(&actions, devnull, STDIN_FILENO);
        if (capture) {
            if (!setupError)
                setupError = posix_spawn_file_actions_adddup2(&actions, outputPipes[0][1], STDOUT_FILENO);
            if (!setupError)
                setupError = posix_spawn_file_actions_adddup2(&actions, outputPipes[1][1], STDERR_FILENO);
        } else {
#ifdef __APPLE__
            if (!setupError) setupError = posix_spawn_file_actions_addinherit_np(&actions, STDOUT_FILENO);
            if (!setupError) setupError = posix_spawn_file_actions_addinherit_np(&actions, STDERR_FILENO);
#endif
        }
        for (size_t index = 0; !setupError && index < count; index++)
            setupError = posix_spawn_file_actions_adddup2(&actions, temporaries[index], (int)(3 + index));
#ifdef __linux__
        // Run after the remaps so only stdin/out/err and explicit worker fds remain.
        if (!setupError) setupError = posix_spawn_file_actions_addclosefrom_np(&actions, (int)(3 + count));
#endif
        posix_spawnattr_t attributes;
        int attrError = posix_spawnattr_init(&attributes);
        if (!setupError) setupError = attrError;
        // Only the descriptors set up above survive into the child. The child
        // stays in this process group so a service manager's group signal
        // reaches it, and starts with default dispositions for the signals a
        // supervisor commonly ignores (ignored dispositions survive exec).
        short flags = POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK;
#ifdef __APPLE__
        flags |= POSIX_SPAWN_CLOEXEC_DEFAULT;
#endif
        if (!setupError) setupError = posix_spawnattr_setflags(&attributes, flags);
        sigset_t empty, defaults;
        sigemptyset(&empty);
        sigemptyset(&defaults);
        sigaddset(&defaults, SIGINT);
        sigaddset(&defaults, SIGTERM);
        sigaddset(&defaults, SIGHUP);
        sigaddset(&defaults, SIGPIPE);
        if (!setupError) setupError = posix_spawnattr_setsigmask(&attributes, &empty);
        if (!setupError) setupError = posix_spawnattr_setsigdefault(&attributes, &defaults);

        rc = setupError ? setupError : posix_spawn(pid, path, &actions, &attributes, argv, envp);
        if (actionsInitialized) posix_spawn_file_actions_destroy(&actions);
        if (!attrError) posix_spawnattr_destroy(&attributes);
    }
done:
    while (copied)
        close(temporaries[--copied]);
    free(temporaries);
    if (devnull >= 0) close(devnull);
    for (int i = 0; i < 2; i++) {
        if (outputPipes[i][1] >= 0) close(outputPipes[i][1]);
        if (rc && outputPipes[i][0] >= 0) close(outputPipes[i][0]);
        if (!rc && capture) capture[i] = outputPipes[i][0];
    }
    return rc;
}

bool sk_reap(pid_t pid, int *status) {
    int raw;
    pid_t rc;
    if (pid <= 0) return false;
    do {
        rc = waitpid(pid, &raw, WNOHANG);
    } while (rc < 0 && errno == EINTR);
    if (!rc) return false;
    *status = rc < 0 ? 1 : WIFEXITED(raw) ? WEXITSTATUS(raw) : WIFSIGNALED(raw) ? WTERMSIG(raw) : 1;
    return true;
}

double sk_backoff(size_t failures, double initial, double maximum, double jitter, double sample) {
    size_t exponent = failures > 20 ? 20 : failures ? failures - 1 : 0;
    double delay = initial * (1u << exponent);
    if (delay > maximum) delay = maximum;
    return delay * (1 + (2 * sample - 1) * jitter);
}

bool sk_restart_allowed(int policy, int exit_status) {
    return policy == 2 || (policy == 1 && exit_status != 0);
}

void sk_restart_clear(sk_restart_history *h) {
    free(h->times);
    *h = (sk_restart_history){0};
}

bool sk_restart_schedule(sk_restart_history *h, sk_restart_config c, double now, double uptime, double sample,
                         double *delay) {
    if (uptime >= c.healthy) h->count = h->failures = 0;
    size_t remaining = 0;
    for (size_t i = 0; i < h->count; i++)
        if (h->times[i] >= now - c.window) h->times[remaining++] = h->times[i];
    h->count = remaining;
    if (h->count >= c.limit) return false;
    if (h->count == h->capacity) {
        if (h->capacity > SIZE_MAX / 2 / sizeof(double)) return false;
        size_t capacity = h->capacity ? 2 * h->capacity : 4;
        double *times = realloc(h->times, capacity * sizeof(double));
        if (!times) return false;
        h->times = times;
        h->capacity = capacity;
    }
    h->times[h->count++] = now;
    *delay = sk_backoff(++h->failures, c.initial, c.maximum, c.jitter, sample);
    return true;
}
