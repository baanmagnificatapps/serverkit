#include "postgres.h"
#include "transport.h"
#include <dlfcn.h>
#include <errno.h>
#include <limits.h>
#include <poll.h>
#include <stdlib.h>

void sk_pq_unload(sk_pq *pq) {
    if (pq->handle) dlclose(pq->handle);
    *pq = (sk_pq){0};
}

bool sk_pq_load(sk_pq *pq, sk_pg_mode mode, bool *missing) {
    const char *paths[] = {getenv("SERVERKIT_LIBPQ_PATH"),
                           mode == SK_PG_JOB ? NULL : getenv("POSTGRESKIT_LIBPQ_PATH"),
#ifdef __APPLE__
                           "/opt/homebrew/opt/libpq/lib/libpq.5.dylib",
                           "/opt/homebrew/lib/libpq.5.dylib",
                           "/usr/local/opt/libpq/lib/libpq.5.dylib",
                           "/usr/local/lib/libpq.5.dylib",
                           "/Applications/Postgres.app/Contents/Versions/latest/lib/libpq.5.dylib",
                           "libpq.5.dylib",
                           "libpq.dylib"
#else
                           "libpq.so.5", "libpq.so"
#endif
    };
    *missing = false;
    for (size_t i = 0; i < sizeof(paths) / sizeof(*paths); ++i) {
        if (paths[i] && *paths[i] && (pq->handle = dlopen(paths[i], RTLD_NOW | RTLD_LOCAL))) break;
    }
    if (!pq->handle) return false;
#define LOAD(field, symbol)                                                                                  \
    if (!(pq->field = dlsym(pq->handle, symbol))) goto failed
    if (mode == SK_PG_SYNC) {
        LOAD(connectdb, "PQconnectdb");
        LOAD(resultErrorField, "PQresultErrorField");
        LOAD(transactionStatus, "PQtransactionStatus");
    }
    LOAD(connectStart, "PQconnectStart");
    LOAD(connectPoll, "PQconnectPoll");
    LOAD(status, "PQstatus");
    LOAD(errorMessage, "PQerrorMessage");
    LOAD(finish, "PQfinish");
    LOAD(setNonblocking, "PQsetnonblocking");
    LOAD(sendQuery, "PQsendQuery");
    LOAD(sendQueryParams, "PQsendQueryParams");
    LOAD(flush, "PQflush");
    LOAD(socket, "PQsocket");
    LOAD(consumeInput, "PQconsumeInput");
    LOAD(isBusy, "PQisBusy");
    LOAD(getResult, "PQgetResult");
    LOAD(sslInUse, "PQsslInUse");
    LOAD(resultStatus, "PQresultStatus");
    LOAD(ntuples, "PQntuples");
    LOAD(getvalue, "PQgetvalue");
    LOAD(clear, "PQclear");
    if (mode == SK_PG_SYNC || mode == SK_PG_JOB) {
        LOAD(exec, "PQexec");
        LOAD(execParams, "PQexecParams");
    }
    if (mode == SK_PG_SYNC || mode == SK_PG_ASYNC) {
        LOAD(nfields, "PQnfields");
        LOAD(fname, "PQfname");
        LOAD(getisnull, "PQgetisnull");
        LOAD(cmdTuples, "PQcmdTuples");
    }
    if (mode == SK_PG_ASYNC) {
        LOAD(setSingleRowMode, "PQsetSingleRowMode");
        LOAD(getlength, "PQgetlength");
    }
#undef LOAD
    return true;
failed:
    sk_pq_unload(pq);
    *missing = true;
    return false;
}

static bool ready(int fd, short events, double end) {
    struct pollfd desc = {.fd = fd, .events = events};
    while (fd >= 0) {
        double ms = (end - sk_now()) * 1000;
        if (!(ms > 0)) return false;
        int rc = poll(&desc, 1, ms >= INT_MAX ? INT_MAX : (int)ms + 1);
        if (rc >= 0) return rc > 0;
        if (errno != EINTR) break;
    }
    return false;
}

PGconn *sk_pq_connect(sk_pq *pq, const char *params, double timeout, bool *timed_out) {
    double end = sk_now() + timeout;
    *timed_out = false;
    PGconn *conn = pq->connectStart(params);
    if (!conn) return NULL;
    for (;;) {
        int state = pq->connectPoll(conn);
        if (state == 0 || state == 3) return conn;
        if (!ready(pq->socket(conn), state == 2 ? POLLOUT : POLLIN, end)) {
            *timed_out = true;
            return conn; // caller disposes the incomplete connection
        }
    }
}

bool sk_pq_drain(sk_pq *pq, PGconn *conn, double timeout, PGresult **result, bool *cancelled) {
    double end = sk_now() + timeout;
    *cancelled = false;
    *result = NULL;
    int pending;
    while ((pending = pq->flush(conn)) != 0) {
        if (pending < 0 || !ready(pq->socket(conn), POLLOUT, end)) goto failed;
    }
    while (pq->consumeInput(conn) == 1) {
        while (!pq->isBusy(conn)) {
            PGresult *next = pq->getResult(conn);
            if (!next) return true;
            if (*result) pq->clear(*result);
            *result = next;
        }
        if (!ready(pq->socket(conn), POLLIN, end)) break;
    }
failed:
    if (*result) pq->clear(*result);
    *result = NULL;
    *cancelled = sk_now() >= end;
    return false;
}

sk_pg_step sk_pq_handshake(sk_pq *pq, PGconn *conn, bool require_tls) {
    switch (pq->connectPoll(conn)) {
    case 1:
        return SK_PG_READ;
    case 2:
        return SK_PG_WRITE;
    case 3:
        if (pq->status(conn) != 0 || pq->setNonblocking(conn, 1)) return SK_PG_ERROR;
        return require_tls && pq->sslInUse(conn) != 1 ? SK_PG_NO_TLS : SK_PG_DONE;
    default:
        return SK_PG_ERROR;
    }
}

sk_pg_step sk_pq_flush(sk_pq *pq, PGconn *conn) {
    int pending = pq->flush(conn);
    return pending < 0 ? SK_PG_ERROR : pending ? SK_PG_WRITE : SK_PG_DONE;
}

sk_pg_step sk_pq_next(sk_pq *pq, PGconn *conn, bool consume, PGresult **result) {
    *result = NULL;
    if (consume && pq->consumeInput(conn) != 1) return SK_PG_ERROR;
    if (pq->isBusy(conn)) return SK_PG_READ;
    *result = pq->getResult(conn);
    return *result ? SK_PG_RESULT : SK_PG_DONE;
}
