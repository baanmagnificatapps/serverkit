#pragma once
#include <stdbool.h>
#include <stddef.h>

typedef struct pg_conn PGconn;
typedef struct pg_result PGresult;
typedef unsigned int Oid;
typedef enum { SK_PG_SYNC, SK_PG_ASYNC, SK_PG_JOB } sk_pg_mode;
typedef struct {
    void *handle;
    PGconn *(*connectdb)(const char *);
    PGconn *(*connectStart)(const char *);
    int (*connectPoll)(PGconn *);
    int (*status)(const PGconn *);
    char *(*errorMessage)(const PGconn *);
    void (*finish)(PGconn *);
    PGresult *(*exec)(PGconn *, const char *);
    PGresult *(*execParams)(PGconn *, const char *, int, const Oid *, const char *const *, const int *,
                            const int *, int);
    int (*setNonblocking)(PGconn *, int);
    int (*sendQuery)(PGconn *, const char *);
    int (*sendQueryParams)(PGconn *, const char *, int, const Oid *, const char *const *, const int *,
                           const int *, int);
    int (*flush)(PGconn *);
    int (*socket)(const PGconn *);
    int (*consumeInput)(PGconn *);
    int (*isBusy)(PGconn *);
    PGresult *(*getResult)(PGconn *);
    int (*sslInUse)(PGconn *);
    int (*resultStatus)(const PGresult *);
    int (*ntuples)(const PGresult *);
    int (*nfields)(const PGresult *);
    char *(*fname)(const PGresult *, int);
    int (*getisnull)(const PGresult *, int, int);
    char *(*getvalue)(const PGresult *, int, int);
    char *(*cmdTuples)(PGresult *);
    void (*clear)(PGresult *);
    char *(*resultErrorField)(const PGresult *, int);
    int (*transactionStatus)(const PGconn *);
    int (*setSingleRowMode)(PGconn *);
    int (*getlength)(const PGresult *, int, int);
} sk_pq;

bool sk_pq_load(sk_pq *pq, sk_pg_mode mode, bool *missing);
void sk_pq_unload(sk_pq *pq);
PGconn *sk_pq_connect(sk_pq *pq, const char *params, double timeout, bool *timed_out);
bool sk_pq_drain(sk_pq *pq, PGconn *conn, double timeout, PGresult **result, bool *cancelled);

// Nonblocking steps never wait. The application arranges the next socket
// notification, and owns each PGresult returned by SK_PG_RESULT.
typedef enum { SK_PG_ERROR, SK_PG_READ, SK_PG_WRITE, SK_PG_DONE, SK_PG_RESULT, SK_PG_NO_TLS } sk_pg_step;
sk_pg_step sk_pq_handshake(sk_pq *pq, PGconn *conn, bool require_tls);
sk_pg_step sk_pq_flush(sk_pq *pq, PGconn *conn);
sk_pg_step sk_pq_next(sk_pq *pq, PGconn *conn, bool consume, PGresult **result);
