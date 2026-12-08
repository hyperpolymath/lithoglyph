// SPDX-License-Identifier: MPL-2.0
// Erlang NIF helpers - C wrappers for inline functions
//
// These wrappers allow Zig to call Erlang NIF inline functions
// without dealing with C varargs compatibility issues.

#include <erl_nif.h>

// Wrapper for enif_make_tuple2 (inline function in erl_nif.h)
ERL_NIF_TERM nif_make_tuple2(ErlNifEnv* env, ERL_NIF_TERM t1, ERL_NIF_TERM t2) {
    return enif_make_tuple2(env, t1, t2);
}

// Wrapper for enif_make_tuple3 (inline function in erl_nif.h)
ERL_NIF_TERM nif_make_tuple3(ErlNifEnv* env, ERL_NIF_TERM t1, ERL_NIF_TERM t2, ERL_NIF_TERM t3) {
    return enif_make_tuple3(env, t1, t2, t3);
}

/* Resource payloads are owned by OTP. Only the Zig-allocated handles that
 * they reference are passed to the Zig destructors. A live transaction keeps
 * its parent resource alive until the transaction's destructor completes. */
typedef struct DbHandle DbHandle;
typedef struct TxnHandle TxnHandle;
typedef struct { DbHandle *handle; } DbSlot;
typedef struct { TxnHandle *handle; DbSlot *parent; } TxnSlot;
static ErlNifResourceType *db_type;
static ErlNifResourceType *txn_type;
extern void lith_drop_db_handle(DbHandle *);
extern void lith_drop_txn_handle(TxnHandle *);

static void drop_db(ErlNifEnv *env, void *ptr) {
    (void)env;
    DbSlot *slot = ptr;
    lith_drop_db_handle(slot->handle);
}

static void drop_txn(ErlNifEnv *env, void *ptr) {
    (void)env;
    TxnSlot *slot = ptr;
    lith_drop_txn_handle(slot->handle);
    enif_release_resource(slot->parent);
}

static int on_load(ErlNifEnv *env, void **priv, ERL_NIF_TERM info) {
    (void)priv;
    (void)info;
    db_type = enif_open_resource_type(env, NULL, "lith_db_v2", drop_db, ERL_NIF_RT_CREATE, NULL);
    txn_type = enif_open_resource_type(env, NULL, "lith_txn_v2", drop_txn, ERL_NIF_RT_CREATE, NULL);
    return db_type && txn_type ? 0 : 1;
}

int lith_make_db_resource(ErlNifEnv *env, DbHandle *db, ERL_NIF_TERM *out) {
    DbSlot *slot = enif_alloc_resource(db_type, sizeof *slot);
    if (!slot) return 0;
    slot->handle = db;
    *out = enif_make_resource(env, slot);
    enif_release_resource(slot);
    return 1;
}

int lith_make_txn_resource(ErlNifEnv *env, ERL_NIF_TERM parent, TxnHandle *txn, ERL_NIF_TERM *out) {
    void *db = NULL;
    if (!enif_get_resource(env, parent, db_type, &db)) return 0;
    TxnSlot *slot = enif_alloc_resource(txn_type, sizeof *slot);
    if (!slot) return 0;
    enif_keep_resource(db);
    slot->parent = db;
    slot->handle = txn;
    *out = enif_make_resource(env, slot);
    enif_release_resource(slot);
    return 1;
}

DbHandle *lith_get_db_resource(ErlNifEnv *env, ERL_NIF_TERM term) {
    void *ptr = NULL;
    if (!enif_get_resource(env, term, db_type, &ptr)) return NULL;
    DbSlot *slot = ptr;
    return slot->handle;
}

TxnHandle *lith_get_txn_resource(ErlNifEnv *env, ERL_NIF_TERM term) {
    void *ptr = NULL;
    if (!enif_get_resource(env, term, txn_type, &ptr)) return NULL;
    TxnSlot *slot = ptr;
    return slot->handle;
}

extern ERL_NIF_TERM version(ErlNifEnv *, int, const ERL_NIF_TERM[]);
extern ERL_NIF_TERM db_open(ErlNifEnv *, int, const ERL_NIF_TERM[]);
extern ERL_NIF_TERM db_close(ErlNifEnv *, int, const ERL_NIF_TERM[]);
extern ERL_NIF_TERM txn_begin(ErlNifEnv *, int, const ERL_NIF_TERM[]);
extern ERL_NIF_TERM txn_commit(ErlNifEnv *, int, const ERL_NIF_TERM[]);
extern ERL_NIF_TERM txn_abort(ErlNifEnv *, int, const ERL_NIF_TERM[]);
extern ERL_NIF_TERM apply(ErlNifEnv *, int, const ERL_NIF_TERM[]);
extern ERL_NIF_TERM schema(ErlNifEnv *, int, const ERL_NIF_TERM[]);
extern ERL_NIF_TERM journal(ErlNifEnv *, int, const ERL_NIF_TERM[]);

static ErlNifFunc functions[] = {
    {"version", 0, version, 0}, {"db_open", 1, db_open, 0}, {"db_close", 1, db_close, 0},
    {"txn_begin", 2, txn_begin, 0}, {"txn_commit", 1, txn_commit, 0}, {"txn_abort", 1, txn_abort, 0},
    {"apply", 2, apply, 0}, {"schema", 1, schema, 0}, {"journal", 2, journal, 0}
};
ERL_NIF_INIT(lith_nif, functions, on_load, NULL, NULL, NULL)
