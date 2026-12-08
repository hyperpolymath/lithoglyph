// SPDX-License-Identifier: MPL-2.0
// BEAM NIF API - Zig bindings for Erlang NIF
//
// Provides Zig-friendly wrappers for the Erlang NIF C API

const otp = @cImport({
    @cInclude("erl_nif.h");
});

pub const env = otp.ErlNifEnv;
pub const term = otp.ERL_NIF_TERM;
pub const binary = otp.ErlNifBinary;

// Encoding constants
const ERL_NIF_LATIN1 = 1;

// External NIF functions (direct C ABI)
extern fn enif_make_atom(env: ?*env, name: [*:0]const u8) callconv(.c) term;
extern fn enif_make_badarg(env: ?*env) callconv(.c) term;
extern fn enif_make_int(env: ?*env, i: c_int) callconv(.c) term;
extern fn enif_get_atom(env: ?*env, t: term, buf: [*]u8, len: c_uint, encoding: c_uint) callconv(.c) c_uint;
extern fn enif_inspect_binary(env: ?*env, term: term, bin: *binary) callconv(.c) c_int;
extern fn enif_alloc_binary(size: usize, bin: *binary) callconv(.c) c_int;
extern fn enif_make_binary(env: ?*env, bin: *const binary) callconv(.c) term;

// C helper functions (from nif_helpers.c - wrappers for inline functions)
extern fn nif_make_tuple2(env: ?*env, t1: term, t2: term) callconv(.c) term;
extern fn nif_make_tuple3(env: ?*env, t1: term, t2: term, t3: term) callconv(.c) term;

// Zig-friendly wrappers
pub fn make_atom(e: ?*env, name: [*:0]const u8) term {
    return enif_make_atom(e, name);
}

pub fn make_badarg(e: ?*env) term {
    return enif_make_badarg(e);
}

pub fn make_int(e: ?*env, i: c_int) term {
    return enif_make_int(e, i);
}

pub fn make_tuple2(e: ?*env, t1: term, t2: term) term {
    return nif_make_tuple2(e, t1, t2);
}

pub fn make_tuple3(e: ?*env, t1: term, t2: term, t3: term) term {
    return nif_make_tuple3(e, t1, t2, t3);
}

pub fn get_atom(e: ?*env, t: term, buf: []u8) usize {
    const len = enif_get_atom(e, t, buf.ptr, @intCast(buf.len), ERL_NIF_LATIN1);
    return if (len > 0) @intCast(len - 1) else 0;
}

pub fn get_binary(e: ?*env, t: term, bin: *binary) c_int {
    return enif_inspect_binary(e, t, bin);
}

pub fn make_binary(e: ?*env, data: []const u8) !term {
    var bin: binary = undefined;
    if (enif_alloc_binary(data.len, &bin) == 0) {
        return error.AllocFailed;
    }
    @memcpy(bin.data[0..data.len], data);
    return enif_make_binary(e, &bin);
}
