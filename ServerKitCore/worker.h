#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <sys/types.h>

// Returns an errno value. If capture is non-null the caller owns the two
// read ends on success. Child descriptors are remapped contiguously from 3.
int sk_spawn(const char *path, char **argv, char **envp, const int *fds, size_t count, int capture[2],
             pid_t *pid);
bool sk_reap(pid_t pid, int *status);
double sk_backoff(size_t failures, double initial, double maximum, double jitter, double sample);

typedef struct {
    double *times;
    size_t count, capacity, failures;
} sk_restart_history;
typedef struct {
    double healthy, window, initial, maximum, jitter;
    size_t limit;
} sk_restart_config;
bool sk_restart_allowed(int policy, int exit_status);
bool sk_restart_schedule(sk_restart_history *history, sk_restart_config config, double now, double uptime,
                         double sample, double *delay);
void sk_restart_clear(sk_restart_history *history);
