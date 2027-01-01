// SPDX-License-Identifier: MPL-2.0
// Lith.Bridge - C ABI Layer
//
// Provides stable C-compatible API for runtimes to interact with Lithoglyph.
// All blob arguments and return values use CBOR encoding.
//
// Part of Lithoglyph: Stone-carved data for the ages.
// Lg* = Lithoglyph types (abbreviated for C compatibility)

const std = @import("std");
const blocks = @import("blocks.zig");

// Simplified types for C ABI (no external dependencies)
pub const LgBlob = extern struct {
    ptr: ?[*]const u8,
    len: usize,

    pub fn empty() LgBlob {
        return .{ .ptr = null, .len = 0 };
    }

    pub fn fromSlice(slice: []const u8) LgBlob {
        return .{ .ptr = slice.ptr, .len = slice.len };
    }

    pub fn toSlice(self: LgBlob) ?[]const u8 {
        if (self.ptr) |ptr| {
            return ptr[0..self.len];
        }
        return null;
    }
};

pub const LgStatus = enum(c_int) {
    ok = 0,
    err_internal = 1,
    err_not_found = 2,
    err_invalid_argument = 3,
    err_out_of_memory = 4,
    err_not_implemented = 5,
    err_txn_not_active = 6,
    err_txn_already_committed = 7,
};

pub const LgResult = extern struct {
    data: LgBlob,
    provenance: LgBlob,
    status: LgStatus,
    error_blob: LgBlob,

    pub fn ok(data_blob: LgBlob) LgResult {
        return .{
            .data = data_blob,
            .provenance = LgBlob.empty(),
            .status = .ok,
            .error_blob = LgBlob.empty(),
        };
    }

    pub fn okWithProvenance(data_blob: LgBlob, prov_blob: LgBlob) LgResult {
        return .{
            .data = data_blob,
            .provenance = prov_blob,
            .status = .ok,
            .error_blob = LgBlob.empty(),
        };
    }

    pub fn err(status: LgStatus, error_blob: LgBlob) LgResult {
        return .{
            .data = LgBlob.empty(),
            .provenance = LgBlob.empty(),
            .status = status,
            .error_blob = error_blob,
        };
    }
};

pub const LgTxnMode = enum(c_int) {
    read_only = 0,
    read_write = 1,
};

pub const LgRenderOpts = extern struct {
    format: c_int,
    include_metadata: bool,
};

// ============================================================
// Opaque Handles
// ============================================================

// Clients receive only a pointer to this private identity byte.
pub const LgDb = extern struct { token: u8 = 0 };
// Clients receive only a pointer to this private identity byte.
pub const LgTxn = extern struct { token: u8 = 0 };

// Internal state structures
const DbState = struct {
    handle: LgDb = .{},
    allocator: std.mem.Allocator,
    storage: *blocks.BlockStorage,
};

/// A pending write operation buffered within a transaction
const PendingWrite = struct {
    block_id: u64,
    data: []u8, // owned copy of payload
    journal_msg: []u8, // owned journal entry text
    is_new: bool, // true=insert, false=update
};

const TxnState = struct {
    handle: LgTxn = .{},
    db: *DbState,
    mode: LgTxnMode,
    is_active: bool,
    /// Set when a commit failed part-way. A failed transaction can only be
    /// aborted: see `failCommit`.
    failed: bool = false,
    sequence: u64,
    pending_writes: std.ArrayList(PendingWrite),
    pending_deletes: std.ArrayList(u64), // block IDs to delete

    fn deinitPending(self: *TxnState) void {
        for (self.pending_writes.items) |pw| {
            global_allocator.free(pw.data);
            global_allocator.free(pw.journal_msg);
        }
        self.pending_writes.deinit(global_allocator);
        self.pending_deletes.deinit(global_allocator);
    }
};

// Global allocator for C ABI (can't pass allocator through C)
var gpa = std.heap.GeneralPurposeAllocator(.{}){};
const global_allocator = gpa.allocator();

// Active handles registry
// Protect the registries and their state for the entire duration of each handle operation.
var handle_mutex: std.Thread.Mutex = .{};
var db_registry = std.AutoHashMap(*LgDb, *DbState).init(global_allocator);
var txn_registry = std.AutoHashMap(*LgTxn, *TxnState).init(global_allocator);

// ============================================================
// Error Blob Creation
// ============================================================

fn createErrorBlob(status: LgStatus, message: []const u8) LgBlob {
    // Format error as simple JSON
    var buf: [512]u8 = undefined;
    const err_str = std.fmt.bufPrint(&buf,
        \\{{"status":{d},"error":"{s}"}}
    , .{ @intFromEnum(status), message }) catch return LgBlob.empty();

    const err_data = global_allocator.dupe(u8, err_str) catch return LgBlob.empty();
    return LgBlob.fromSlice(err_data);
}

// ============================================================
// Database Lifecycle - C ABI Exports
// ============================================================

/// Open a Lith database
///
/// @param path_ptr Path to database file
/// @param path_len Length of path
/// @param opts_ptr CBOR-encoded options (nullable)
/// @param opts_len Length of options
/// @param out_db Output parameter for database handle
/// @param out_err Output parameter for error blob
/// @return Status code
pub export fn lith_db_open(
    path_ptr: [*]const u8,
    path_len: usize,
    opts_ptr: ?[*]const u8,
    opts_len: usize,
    out_db: *?*LgDb,
    out_err: *LgBlob,
) LgStatus {
    handle_mutex.lock();
    defer handle_mutex.unlock();
    _ = opts_ptr;
    _ = opts_len;

    const path = path_ptr[0..path_len];

    // Open or create block storage
    const storage = blocks.BlockStorage.open(global_allocator, path) catch |err| {
        const msg = switch (err) {
            error.OutOfMemory => "Out of memory",
            error.FileNotFound => "Database not found",
            error.InvalidDatabase => "Invalid database format",
            error.TruncatedDatabase => "Database file is shorter than its superblock says",
            else => "Failed to open database",
        };
        out_err.* = createErrorBlob(.err_internal, msg);
        return .err_internal;
    };

    // Create database state
    const db = global_allocator.create(DbState) catch {
        storage.deinit();
        out_err.* = createErrorBlob(.err_out_of_memory, "Failed to allocate database state");
        return .err_out_of_memory;
    };

    db.* = .{
        .allocator = global_allocator,
        .storage = storage,
    };

    // Register handle
    db_registry.put(&db.handle, db) catch {
        storage.deinit();
        global_allocator.destroy(db);
        out_err.* = createErrorBlob(.err_internal, "Failed to register database handle");
        return .err_internal;
    };

    out_db.* = &db.handle;
    out_err.* = LgBlob.empty();
    return .ok;
}

/// Close a Lith database
///
/// @param db Database handle
/// @return Status code
pub export fn lith_db_close(db: ?*LgDb) LgStatus {
    handle_mutex.lock();
    defer handle_mutex.unlock();
    const handle = db orelse return .err_invalid_argument;
    const state = db_registry.get(handle) orelse {
        return .err_invalid_argument;
    };

    // Clean up any active transactions
    while (true) {
        var iter = txn_registry.valueIterator();
        const pending = while (iter.next()) |entry| {
            if (entry.*.db == state) break entry.*;
        } else break;
        _ = txn_registry.remove(&pending.handle);
        pending.deinitPending();
        global_allocator.destroy(pending);
    }

    // Close block storage
    state.storage.deinit();

    // Clean up database state
    _ = db_registry.remove(&state.handle);
    global_allocator.destroy(state);

    return .ok;
}

// ============================================================
// Transaction Management - C ABI Exports
// ============================================================

/// Begin a new transaction
///
/// @param db Database handle
/// @param mode Transaction mode (read-only or read-write)
/// @param out_txn Output parameter for transaction handle
/// @param out_err Output parameter for error blob
/// @return Status code
pub export fn lith_txn_begin(
    db: ?*LgDb,
    mode: LgTxnMode,
    out_txn: *?*LgTxn,
    out_err: *LgBlob,
) LgStatus {
    handle_mutex.lock();
    defer handle_mutex.unlock();
    const handle = db orelse {
        out_err.* = createErrorBlob(.err_invalid_argument, "Invalid database handle");
        return .err_invalid_argument;
    };
    const state = db_registry.get(handle) orelse {
        out_err.* = createErrorBlob(.err_invalid_argument, "Database handle not registered");
        return .err_invalid_argument;
    };

    // Create transaction state
    const txn = global_allocator.create(TxnState) catch {
        out_err.* = createErrorBlob(.err_out_of_memory, "Failed to allocate transaction");
        return .err_out_of_memory;
    };

    txn.* = .{
        .db = state,
        .mode = mode,
        .is_active = true,
        .sequence = state.storage.superblock.journal_head + 1,
        .pending_writes = .{},
        .pending_deletes = .{},
    };

    txn_registry.put(&txn.handle, txn) catch {
        global_allocator.destroy(txn);
        out_err.* = createErrorBlob(.err_internal, "Failed to register transaction");
        return .err_internal;
    };

    out_txn.* = &txn.handle;
    out_err.* = LgBlob.empty();
    return .ok;
}

/// Fail a commit: report the error and make the transaction unusable. The
/// handle stays registered so the caller can still abort it.
fn failCommit(state: *TxnState, out_err: *LgBlob, status: LgStatus, message: []const u8) LgStatus {
    state.failed = true;
    state.is_active = false;
    out_err.* = createErrorBlob(status, message);
    return status;
}

/// True when `block_id` names a document this transaction may update or
/// delete: one it has itself inserted and not yet committed, or one on disk
/// that reads back clean, is a document and is not deleted.
///
/// Nothing else is a legal target. In particular block 0 is the superblock
/// and journal blocks are the audit trail; an update aimed at either would
/// overwrite it with a document block.
fn isLiveDocument(state: *TxnState, block_id: u64) bool {
    for (state.pending_writes.items) |pw| {
        if (pw.is_new and pw.block_id == block_id) return true;
    }
    const block = state.db.storage.readBlock(block_id) catch return false;
    if (block.header.block_type != @intFromEnum(blocks.BlockType.document)) return false;
    if (block.header.flags & 0x08 != 0) return false; // FLAG_DELETED
    return true;
}

/// Commit a transaction
///
/// @param txn Transaction handle
/// @param out_err Output parameter for error blob
/// @return Status code
pub export fn lith_txn_commit(txn: ?*LgTxn, out_err: *LgBlob) LgStatus {
    handle_mutex.lock();
    defer handle_mutex.unlock();
    const handle = txn orelse {
        out_err.* = createErrorBlob(.err_invalid_argument, "Invalid transaction handle");
        return .err_invalid_argument;
    };
    const state = txn_registry.get(handle) orelse {
        out_err.* = createErrorBlob(.err_invalid_argument, "Transaction handle not registered");
        return .err_invalid_argument;
    };

    if (state.failed) {
        out_err.* = createErrorBlob(.err_txn_not_active, "Transaction failed during commit; abort it");
        return .err_txn_not_active;
    }

    if (!state.is_active) {
        out_err.* = createErrorBlob(.err_txn_already_committed, "Transaction already committed");
        return .err_txn_already_committed;
    }

    // Check every update and delete target again before anything is written:
    // another transaction may have deleted it since the operation was
    // buffered. Failing here leaves the file untouched.
    for (state.pending_writes.items) |pw| {
        if (!pw.is_new and !isLiveDocument(state, pw.block_id)) {
            return failCommit(state, out_err, .err_not_found, "Block to update is not a live document");
        }
    }
    for (state.pending_deletes.items) |block_id| {
        if (!isLiveDocument(state, block_id)) {
            return failCommit(state, out_err, .err_not_found, "Block to delete is not a live document");
        }
    }

    // From here on a failure may leave journal entries or blocks behind, so
    // the transaction is marked failed: committing it again would append its
    // journal entries a second time. Every step that fails fails the commit;
    // none is skipped.

    // Phase 1: Write all journal entries
    for (state.pending_writes.items) |pw| {
        _ = state.db.storage.appendJournal(pw.journal_msg) catch {
            return failCommit(state, out_err, .err_internal, "Journal write failed during commit");
        };
    }
    for (state.pending_deletes.items) |block_id| {
        var del_buf: [80]u8 = undefined;
        const del_msg = std.fmt.bufPrint(&del_buf, "DELETE block_id={d}", .{block_id}) catch {
            return failCommit(state, out_err, .err_internal, "Failed to format journal during commit");
        };
        _ = state.db.storage.appendJournal(del_msg) catch {
            return failCommit(state, out_err, .err_internal, "Journal write failed during commit");
        };
    }

    // Phase 2: Sync journal to disk
    state.db.storage.sync() catch {
        return failCommit(state, out_err, .err_internal, "Journal sync failed during commit");
    };

    // Phase 3: Write all data blocks
    for (state.pending_writes.items) |pw| {
        var block = blocks.Block.init(.document, pw.block_id, state.sequence);
        block.setPayload(pw.data) catch {
            return failCommit(state, out_err, .err_internal, "Payload too large during commit");
        };
        state.db.storage.writeBlock(pw.block_id, &block) catch {
            return failCommit(state, out_err, .err_internal, "Block write failed during commit");
        };
    }

    // Phase 4: Process deletions
    for (state.pending_deletes.items) |block_id| {
        state.db.storage.freeBlock(block_id) catch {
            return failCommit(state, out_err, .err_internal, "Block delete failed during commit");
        };
    }

    // Phase 5: Flush superblock (reflects all allocations)
    // A commit whose superblock did not reach the disk is not a commit: the
    // blocks it wrote are past the durable block_count and vanish on reopen.
    state.db.storage.flushSuperblock() catch {
        return failCommit(state, out_err, .err_internal, "Superblock write failed during commit");
    };

    // Phase 6: Final sync (all data durable)
    state.db.storage.sync() catch {
        return failCommit(state, out_err, .err_internal, "Final sync failed during commit");
    };

    // Clean up transaction
    state.deinitPending();
    state.is_active = false;
    _ = txn_registry.remove(&state.handle);
    global_allocator.destroy(state);

    out_err.* = LgBlob.empty();
    return .ok;
}

/// Abort a transaction
///
/// @param txn Transaction handle
/// @return Status code
pub export fn lith_txn_abort(txn: ?*LgTxn) LgStatus {
    handle_mutex.lock();
    defer handle_mutex.unlock();
    const handle = txn orelse return .err_invalid_argument;
    const state = txn_registry.get(handle) orelse {
        return .err_invalid_argument;
    };

    // Discard all buffered operations (nothing was written to disk)
    state.deinitPending();
    state.is_active = false;

    // Clean up transaction
    _ = txn_registry.remove(&state.handle);
    global_allocator.destroy(state);

    return .ok;
}

// ============================================================
// Operations - C ABI Exports
// ============================================================

/// Apply an operation within a transaction
///
/// @param txn Transaction handle
/// @param op_ptr Raw data to store
/// @param op_len Length of data
/// @return Result containing block ID and status
/// Apply an operation within a transaction (buffered — not written until commit)
pub export fn lith_apply(
    txn: ?*LgTxn,
    op_ptr: [*]const u8,
    op_len: usize,
) LgResult {
    handle_mutex.lock();
    defer handle_mutex.unlock();
    const handle = txn orelse {
        return LgResult.err(.err_invalid_argument, createErrorBlob(.err_invalid_argument, "Invalid transaction"));
    };
    const state = txn_registry.get(handle) orelse {
        return LgResult.err(.err_invalid_argument, createErrorBlob(.err_invalid_argument, "Transaction not registered"));
    };

    if (!state.is_active) {
        return LgResult.err(.err_txn_not_active, createErrorBlob(.err_txn_not_active, "Transaction not active"));
    }

    if (state.mode != .read_write) {
        return LgResult.err(.err_invalid_argument, createErrorBlob(.err_invalid_argument, "Read-only transaction"));
    }

    const op_data = op_ptr[0..op_len];

    // Validate payload fits in a block
    if (op_len > blocks.PAYLOAD_SIZE) {
        return LgResult.err(.err_invalid_argument, createErrorBlob(.err_invalid_argument, "Payload too large for single block"));
    }

    // Reserve a block ID (memory only — no disk write yet)
    const block_id = state.db.storage.reserveBlockId();

    // Copy payload data (owned by transaction until commit/abort)
    const data_copy = global_allocator.dupe(u8, op_data) catch {
        return LgResult.err(.err_out_of_memory, LgBlob.empty());
    };

    // Format journal entry
    var journal_buf: [100]u8 = undefined;
    const journal_str = std.fmt.bufPrint(&journal_buf, "INSERT block_id={d} size={d}", .{ block_id, op_len }) catch {
        global_allocator.free(data_copy);
        return LgResult.err(.err_internal, createErrorBlob(.err_internal, "Failed to format journal"));
    };

    const journal_copy = global_allocator.dupe(u8, journal_str) catch {
        global_allocator.free(data_copy);
        return LgResult.err(.err_out_of_memory, LgBlob.empty());
    };

    // Buffer the write (deferred until commit)
    state.pending_writes.append(global_allocator, .{
        .block_id = block_id,
        .data = data_copy,
        .journal_msg = journal_copy,
        .is_new = true,
    }) catch {
        global_allocator.free(data_copy);
        global_allocator.free(journal_copy);
        return LgResult.err(.err_out_of_memory, LgBlob.empty());
    };

    // Return block ID as result (operation is pending, not yet durable)
    var result_buf: [80]u8 = undefined;
    const result_str = std.fmt.bufPrint(&result_buf,
        \\{{"block_id":{d},"status":"pending"}}
    , .{block_id}) catch {
        return LgResult.err(.err_internal, createErrorBlob(.err_internal, "Failed to format result"));
    };

    const result_data = global_allocator.dupe(u8, result_str) catch {
        return LgResult.err(.err_out_of_memory, LgBlob.empty());
    };

    return LgResult.ok(LgBlob.fromSlice(result_data));
}

/// Update an existing block within a transaction (buffered)
pub export fn lith_update_block(
    txn: ?*LgTxn,
    block_id: u64,
    data_ptr: [*]const u8,
    data_len: usize,
    out_err: *LgBlob,
) LgStatus {
    handle_mutex.lock();
    defer handle_mutex.unlock();
    const handle = txn orelse {
        out_err.* = createErrorBlob(.err_invalid_argument, "Invalid transaction");
        return .err_invalid_argument;
    };
    const state = txn_registry.get(handle) orelse {
        out_err.* = createErrorBlob(.err_invalid_argument, "Invalid transaction");
        return .err_invalid_argument;
    };

    if (!state.is_active or state.mode != .read_write) {
        out_err.* = createErrorBlob(.err_txn_not_active, "Transaction not active or read-only");
        return .err_txn_not_active;
    }

    if (data_len > blocks.PAYLOAD_SIZE) {
        out_err.* = createErrorBlob(.err_invalid_argument, "Payload too large");
        return .err_invalid_argument;
    }

    if (!isLiveDocument(state, block_id)) {
        out_err.* = createErrorBlob(.err_not_found, "Block to update is not a live document");
        return .err_not_found;
    }

    const data_copy = global_allocator.dupe(u8, data_ptr[0..data_len]) catch {
        out_err.* = createErrorBlob(.err_out_of_memory, "Out of memory");
        return .err_out_of_memory;
    };

    var journal_buf: [100]u8 = undefined;
    const journal_str = std.fmt.bufPrint(&journal_buf, "UPDATE block_id={d} size={d}", .{ block_id, data_len }) catch {
        global_allocator.free(data_copy);
        out_err.* = createErrorBlob(.err_internal, "Failed to format journal");
        return .err_internal;
    };

    const journal_copy = global_allocator.dupe(u8, journal_str) catch {
        global_allocator.free(data_copy);
        out_err.* = createErrorBlob(.err_out_of_memory, "Out of memory");
        return .err_out_of_memory;
    };

    state.pending_writes.append(global_allocator, .{
        .block_id = block_id,
        .data = data_copy,
        .journal_msg = journal_copy,
        .is_new = false,
    }) catch {
        global_allocator.free(data_copy);
        global_allocator.free(journal_copy);
        out_err.* = createErrorBlob(.err_out_of_memory, "Out of memory");
        return .err_out_of_memory;
    };

    out_err.* = LgBlob.empty();
    return .ok;
}

/// Delete a block within a transaction (buffered)
pub export fn lith_delete_block(
    txn: ?*LgTxn,
    block_id: u64,
    out_err: *LgBlob,
) LgStatus {
    handle_mutex.lock();
    defer handle_mutex.unlock();
    const handle = txn orelse {
        out_err.* = createErrorBlob(.err_invalid_argument, "Invalid transaction");
        return .err_invalid_argument;
    };
    const state = txn_registry.get(handle) orelse {
        out_err.* = createErrorBlob(.err_invalid_argument, "Invalid transaction");
        return .err_invalid_argument;
    };

    if (!state.is_active or state.mode != .read_write) {
        out_err.* = createErrorBlob(.err_txn_not_active, "Transaction not active or read-only");
        return .err_txn_not_active;
    }

    // Refuse now what the commit could not do: the caller learns at once,
    // and a commit is never asked to delete something that is not there.
    if (!isLiveDocument(state, block_id)) {
        out_err.* = createErrorBlob(.err_not_found, "Block to delete is not a live document");
        return .err_not_found;
    }
    // Freeing a block twice would link the free list to itself.
    if (std.mem.indexOfScalar(u64, state.pending_deletes.items, block_id) != null) {
        out_err.* = createErrorBlob(.err_invalid_argument, "Block already deleted in this transaction");
        return .err_invalid_argument;
    }

    state.pending_deletes.append(global_allocator, block_id) catch {
        out_err.* = createErrorBlob(.err_out_of_memory, "Out of memory");
        return .err_out_of_memory;
    };

    out_err.* = LgBlob.empty();
    return .ok;
}

/// Where and why a scan stopped, for the error message.
const ScanFailure = struct {
    block_id: u64 = 0,
    cause: anyerror = error.Unexpected,
};

/// Build the JSON array `lith_read_blocks` returns: every live block of
/// `block_type`, as `{"block_id":N,"size":S,"data":"..."}`.
///
/// Returns the whole array or an error, never part of one. An unreadable
/// block is `error.UnreadableBlock` with the details in `failure`; a failed
/// allocation is `error.OutOfMemory`. The caller owns the returned slice.
fn scanBlocksJson(
    allocator: std.mem.Allocator,
    storage: *blocks.BlockStorage,
    block_type: u16,
    failure: *ScanFailure,
) error{ OutOfMemory, UnreadableBlock }![]u8 {
    var result: std.ArrayList(u8) = .{};
    errdefer result.deinit(allocator);

    try result.appendSlice(allocator, "[");

    var first = true;
    var block_id: u64 = 1;
    while (block_id < storage.superblock.block_count) : (block_id += 1) {
        const block = storage.readBlock(block_id) catch |err| switch (err) {
            // A reserved id that was never written (aborted or uncommitted
            // transaction) is a hole, not data: it reads back as all zeros.
            // The file always holds every counted block, so a short read
            // (InvalidBlock) here means the file lost its tail while open.
            error.UnwrittenBlock => continue,
            // Anything else is a written block that cannot be read. Skipping
            // it would hand back a result that looks complete and is not.
            else => {
                failure.* = .{ .block_id = block_id, .cause = err };
                return error.UnreadableBlock;
            },
        };

        // Filter by type and skip deleted blocks
        if (block.header.block_type != block_type) continue;
        if (block.header.flags & 0x08 != 0) continue; // FLAG_DELETED

        if (!first) {
            try result.appendSlice(allocator, ",");
        }
        first = false;

        // Start JSON object. 80 bytes hold the fixed text and two u64s.
        var header_buf: [80]u8 = undefined;
        const header_str = std.fmt.bufPrint(&header_buf,
            \\{{"block_id":{d},"size":{d},"data":
        , .{ block.header.block_id, block.header.payload_len }) catch unreachable;
        try result.appendSlice(allocator, header_str);

        // Include payload as JSON-escaped string
        try result.appendSlice(allocator, "\"");
        for (block.getPayload()) |byte| {
            switch (byte) {
                '"' => try result.appendSlice(allocator, "\\\""),
                '\\' => try result.appendSlice(allocator, "\\\\"),
                '\n' => try result.appendSlice(allocator, "\\n"),
                '\r' => try result.appendSlice(allocator, "\\r"),
                '\t' => try result.appendSlice(allocator, "\\t"),
                else => {
                    if (byte >= 0x20 and byte < 0x7F) {
                        try result.append(allocator, byte);
                    } else {
                        var hex_buf: [6]u8 = undefined;
                        const hex_str = std.fmt.bufPrint(&hex_buf, "\\u{x:0>4}", .{byte}) catch unreachable;
                        try result.appendSlice(allocator, hex_str);
                    }
                },
            }
        }
        try result.appendSlice(allocator, "\"}");
    }

    try result.appendSlice(allocator, "]");
    return result.toOwnedSlice(allocator);
}

/// Read all blocks of a given type (full scan for PoC)
/// Returns JSON array of objects with block_id and data fields.
pub export fn lith_read_blocks(
    db: ?*LgDb,
    block_type: u16,
    out_data: *LgBlob,
    out_err: *LgBlob,
) LgStatus {
    handle_mutex.lock();
    defer handle_mutex.unlock();
    const handle = db orelse {
        out_err.* = createErrorBlob(.err_invalid_argument, "Invalid database handle");
        return .err_invalid_argument;
    };
    const state = db_registry.get(handle) orelse {
        out_err.* = createErrorBlob(.err_invalid_argument, "Database handle not registered");
        return .err_invalid_argument;
    };

    var failure: ScanFailure = .{};
    const result_data = scanBlocksJson(global_allocator, state.storage, block_type, &failure) catch |err| {
        out_data.* = LgBlob.empty();
        switch (err) {
            error.OutOfMemory => {
                out_err.* = createErrorBlob(.err_out_of_memory, "Out of memory");
                return .err_out_of_memory;
            },
            error.UnreadableBlock => {
                var msg_buf: [96]u8 = undefined;
                const msg = std.fmt.bufPrint(&msg_buf, "Scan incomplete: block {d} unreadable ({s})", .{ failure.block_id, @errorName(failure.cause) }) catch "Scan incomplete: unreadable block";
                out_err.* = createErrorBlob(.err_internal, msg);
                return .err_internal;
            },
        }
    };

    out_data.* = LgBlob.fromSlice(result_data);
    out_err.* = LgBlob.empty();
    return .ok;
}

// ============================================================
// Introspection - C ABI Exports
// ============================================================

/// Render a block as canonical text
///
/// @param db Database handle
/// @param block_id Block ID to render
/// @param opts Render options
/// @param out_text Output parameter for text blob
/// @param out_err Output parameter for error blob
/// @return Status code
pub export fn lith_render_block(
    db: ?*LgDb,
    block_id: u64,
    opts: LgRenderOpts,
    out_text: *LgBlob,
    out_err: *LgBlob,
) LgStatus {
    handle_mutex.lock();
    defer handle_mutex.unlock();
    _ = opts;

    const handle = db orelse {
        out_err.* = createErrorBlob(.err_invalid_argument, "Invalid database handle");
        return .err_invalid_argument;
    };
    const state = db_registry.get(handle) orelse {
        out_err.* = createErrorBlob(.err_invalid_argument, "Database handle not registered");
        return .err_invalid_argument;
    };

    // Read block from storage
    const block = state.storage.readBlock(block_id) catch |err| {
        const msg = switch (err) {
            error.InvalidBlock => "Block not found or invalid",
            error.ChecksumMismatch => "Block checksum mismatch",
            error.MisdirectedBlock => "Block stored at the wrong offset",
            error.UnwrittenBlock => "Block was never written",
            else => "Failed to read block",
        };
        out_err.* = createErrorBlob(.err_internal, msg);
        return .err_internal;
    };

    // Format block as JSON (show payload size only, not content)
    _ = block.getPayload(); // Validate payload exists
    var buf: [8192]u8 = undefined;
    const text = std.fmt.bufPrint(&buf,
        \\{{"block_id":{d},"type":"{s}","sequence":{d},"size":{d},"payload":"[{d} bytes]"}}
    , .{
        block.header.block_id,
        @tagName(@as(blocks.BlockType, @enumFromInt(block.header.block_type))),
        block.header.sequence,
        block.header.payload_len,
        block.header.payload_len,
    }) catch {
        out_err.* = createErrorBlob(.err_internal, "Failed to format block");
        return .err_internal;
    };

    const text_data = global_allocator.dupe(u8, text) catch {
        out_err.* = createErrorBlob(.err_out_of_memory, "Failed to allocate result");
        return .err_out_of_memory;
    };

    out_text.* = LgBlob.fromSlice(text_data);
    out_err.* = LgBlob.empty();
    return .ok;
}

/// Render journal entries since a sequence number
///
/// @param db Database handle
/// @param since Sequence number to start from
/// @param opts Render options
/// @param out_text Output parameter for text blob
/// @param out_err Output parameter for error blob
/// @return Status code
pub export fn lith_render_journal(
    db: ?*LgDb,
    since: u64,
    opts: LgRenderOpts,
    out_text: *LgBlob,
    out_err: *LgBlob,
) LgStatus {
    handle_mutex.lock();
    defer handle_mutex.unlock();
    _ = opts;

    const handle = db orelse {
        out_err.* = createErrorBlob(.err_invalid_argument, "Invalid database handle");
        return .err_invalid_argument;
    };
    const state = db_registry.get(handle) orelse {
        out_err.* = createErrorBlob(.err_invalid_argument, "Database handle not registered");
        return .err_invalid_argument;
    };

    // Format journal info as JSON
    var buf: [512]u8 = undefined;
    const text = std.fmt.bufPrint(&buf,
        \\{{"since":{d},"head":{d},"tail":{d},"entries":[]}}
    , .{
        since,
        state.storage.superblock.journal_head,
        state.storage.superblock.journal_tail,
    }) catch {
        out_err.* = createErrorBlob(.err_internal, "Failed to format journal");
        return .err_internal;
    };

    const text_data = global_allocator.dupe(u8, text) catch {
        out_err.* = createErrorBlob(.err_out_of_memory, "Failed to allocate result");
        return .err_out_of_memory;
    };

    out_text.* = LgBlob.fromSlice(text_data);
    out_err.* = LgBlob.empty();
    return .ok;
}

/// Get database schema information
///
/// @param db Database handle
/// @param out_schema Output parameter for schema blob
/// @param out_err Output parameter for error blob
/// @return Status code
pub export fn lith_introspect_schema(
    db: ?*LgDb,
    out_schema: *LgBlob,
    out_err: *LgBlob,
) LgStatus {
    handle_mutex.lock();
    defer handle_mutex.unlock();
    const handle = db orelse {
        out_err.* = createErrorBlob(.err_invalid_argument, "Invalid database handle");
        return .err_invalid_argument;
    };
    const state = db_registry.get(handle) orelse {
        out_err.* = createErrorBlob(.err_invalid_argument, "Database handle not registered");
        return .err_invalid_argument;
    };

    // Format schema as JSON
    var buf: [512]u8 = undefined;
    const schema_str = std.fmt.bufPrint(&buf,
        \\{{"version":{d},"block_count":{d},"collections":[]}}
    , .{
        state.storage.superblock.version,
        state.storage.superblock.block_count,
    }) catch {
        out_err.* = createErrorBlob(.err_internal, "Failed to format schema");
        return .err_internal;
    };

    const schema_data = global_allocator.dupe(u8, schema_str) catch {
        out_err.* = createErrorBlob(.err_out_of_memory, "Failed to allocate result");
        return .err_out_of_memory;
    };

    out_schema.* = LgBlob.fromSlice(schema_data);
    out_err.* = LgBlob.empty();
    return .ok;
}

/// Get constraint information
///
/// @param db Database handle
/// @param out_constraints Output parameter for constraints blob
/// @param out_err Output parameter for error blob
/// @return Status code
pub export fn lith_introspect_constraints(
    db: ?*LgDb,
    out_constraints: *LgBlob,
    out_err: *LgBlob,
) LgStatus {
    handle_mutex.lock();
    defer handle_mutex.unlock();
    const handle = db orelse {
        out_err.* = createErrorBlob(.err_invalid_argument, "Invalid database handle");
        return .err_invalid_argument;
    };
    _ = db_registry.get(handle) orelse {
        out_err.* = createErrorBlob(.err_invalid_argument, "Database handle not registered");
        return .err_invalid_argument;
    };

    // Generate constraint introspection (placeholder - no constraints yet)
    const constraint_json = "{\"constraints\":[],\"functional_dependencies\":[]}";
    const constraint_data = global_allocator.dupe(u8, constraint_json) catch {
        out_err.* = createErrorBlob(.err_out_of_memory, "Failed to allocate result");
        return .err_out_of_memory;
    };

    out_constraints.* = LgBlob.fromSlice(constraint_data);
    out_err.* = LgBlob.empty();
    return .ok;
}

// ============================================================
// Proof Verification (per D-NORM-004)
// ============================================================

/// Proof verifier callback type
pub const LgProofVerifier = *const fn (
    proof_ptr: [*]const u8,
    proof_len: usize,
    context_ptr: ?*anyopaque,
) callconv(.c) LgStatus;

/// Proof verifier registration entry
const VerifierEntry = struct {
    verifier_type: []const u8,
    callback: LgProofVerifier,
    context: ?*anyopaque,
};

// Registry of proof verifiers
var verifier_registry = std.StringHashMap(VerifierEntry).init(global_allocator);

/// Register a proof verifier for a specific proof type
///
/// @param type_ptr Proof type identifier (e.g., "normalization", "fd-holds")
/// @param type_len Length of type identifier
/// @param callback Verification function
/// @param context Optional context passed to callback
/// @return Status code
pub export fn lith_proof_register_verifier(
    type_ptr: [*]const u8,
    type_len: usize,
    callback: LgProofVerifier,
    context: ?*anyopaque,
) LgStatus {
    const verifier_type = type_ptr[0..type_len];

    const type_copy = global_allocator.dupe(u8, verifier_type) catch {
        return .err_out_of_memory;
    };

    const entry = VerifierEntry{
        .verifier_type = type_copy,
        .callback = callback,
        .context = context,
    };

    verifier_registry.put(type_copy, entry) catch {
        global_allocator.free(type_copy);
        return .err_internal;
    };

    return .ok;
}

/// Unregister a proof verifier
///
/// @param type_ptr Proof type identifier
/// @param type_len Length of type identifier
/// @return Status code
pub export fn lith_proof_unregister_verifier(
    type_ptr: [*]const u8,
    type_len: usize,
) LgStatus {
    const verifier_type = type_ptr[0..type_len];

    if (verifier_registry.fetchRemove(verifier_type)) |entry| {
        global_allocator.free(@constCast(entry.value.verifier_type));
        return .ok;
    }

    return .err_not_found;
}

/// Verify a proof using registered verifiers
///
/// @param proof_ptr JSON envelope {"type": string, "data": string}
/// @param proof_len Length of proof
/// @param out_valid Output: true if proof is valid
/// @param out_err Output parameter for error blob
/// @return Status code
pub export fn lith_proof_verify(
    proof_ptr: [*]const u8,
    proof_len: usize,
    out_valid: *bool,
    out_err: *LgBlob,
) LgStatus {
    // A reused output must never retain a successful verdict on an error path.
    out_valid.* = false;
    out_err.* = LgBlob.empty();
    const proof_data = proof_ptr[0..proof_len];

    // Parse JSON proof to extract type and data
    // Expected format: {"type":"proof_type","data":"base64_data"}
    const parsed = std.json.parseFromSlice(
        std.json.Value,
        global_allocator,
        proof_data,
        .{},
    ) catch {
        out_err.* = createErrorBlob(.err_invalid_argument, "Invalid JSON proof format");
        return .err_invalid_argument;
    };
    defer parsed.deinit();

    const root = parsed.value;
    if (root != .object) {
        out_err.* = createErrorBlob(.err_invalid_argument, "Proof must be JSON object");
        return .err_invalid_argument;
    }

    const type_value = root.object.get("type") orelse {
        out_err.* = createErrorBlob(.err_invalid_argument, "Proof missing 'type' field");
        return .err_invalid_argument;
    };

    if (type_value != .string) {
        out_err.* = createErrorBlob(.err_invalid_argument, "Proof 'type' must be string");
        return .err_invalid_argument;
    }

    const ptype = type_value.string;

    const entry = verifier_registry.get(ptype) orelse {
        out_err.* = createErrorBlob(.err_not_found, "No verifier registered for proof type");
        return .err_not_found;
    };

    // Extract proof data (as string for now)
    const data_value = root.object.get("data") orelse {
        out_err.* = createErrorBlob(.err_invalid_argument, "Proof missing 'data' field");
        return .err_invalid_argument;
    };

    if (data_value != .string) {
        out_err.* = createErrorBlob(.err_invalid_argument, "Proof 'data' must be string");
        return .err_invalid_argument;
    }

    const verify_data = data_value.string;
    const status = entry.callback(verify_data.ptr, verify_data.len, entry.context);

    if (status != .ok) {
        out_err.* = createErrorBlob(status, "Registered proof verifier rejected the proof or could not verify it");
        return status;
    }
    out_valid.* = true;
    return .ok;
}

/// Built-in mathematical verifiers are not implemented. Keep the ABI symbol,
/// report that fact, and leave registered verifiers untouched. Consumers must
/// explicitly install a real verifier with lith_proof_register_verifier.
pub export fn lith_proof_init_builtins() LgStatus {
    return .err_not_implemented;
}

// ============================================================
// Utility Functions - C ABI Exports
// ============================================================

/// Free a blob allocated by the bridge
///
/// @param blob Blob to free
pub export fn lith_blob_free(blob: *LgBlob) void {
    if (blob.toSlice()) |slice| {
        global_allocator.free(@constCast(slice));
    }
    blob.* = LgBlob.empty();
}

/// Get Lith version
///
/// @return Version as encoded integer (major * 10000 + minor * 100 + patch)
pub export fn lith_version() u32 {
    return 0 * 10000 + 1 * 100 + 0; // 0.1.0
}

// ============================================================
// Tests
// ============================================================

test "database lifecycle" {
    var db: ?*LgDb = null;
    var err_blob: LgBlob = undefined;

    const path = "test.lgh";
    // These tests wrote a database into the build directory and left it there.
    // Harmless-looking, but it makes the suite depend on the state of the tree
    // it runs in, and CI caching can carry the file between runs.
    defer std.fs.cwd().deleteFile(path) catch {};
    const status = lith_db_open(path.ptr, path.len, null, 0, &db, &err_blob);

    try std.testing.expectEqual(LgStatus.ok, status);
    try std.testing.expect(db != null);

    const close_status = lith_db_close(db);
    try std.testing.expectEqual(LgStatus.ok, close_status);
}

test "transaction lifecycle" {
    var db: ?*LgDb = null;
    var err_blob: LgBlob = undefined;

    const path = "test_txn.lgh";
    _ = lith_db_open(path.ptr, path.len, null, 0, &db, &err_blob);
    defer std.fs.cwd().deleteFile(path) catch {};
    defer _ = lith_db_close(db);

    var txn: ?*LgTxn = null;
    var txn_err: LgBlob = undefined;

    const begin_status = lith_txn_begin(db, .read_write, &txn, &txn_err);
    try std.testing.expectEqual(LgStatus.ok, begin_status);
    try std.testing.expect(txn != null);

    var commit_err: LgBlob = undefined;
    const commit_status = lith_txn_commit(txn, &commit_err);
    try std.testing.expectEqual(LgStatus.ok, commit_status);
}

test "version" {
    const version = lith_version();
    try std.testing.expectEqual(@as(u32, 100), version); // 0.1.0
}

test "unimplemented builtins cannot certify a proof" {
    try std.testing.expectEqual(LgStatus.err_not_implemented, lith_proof_init_builtins());
    const proofs = [_][]const u8{
        "{\"type\":\"fd-holds\",\"data\":\"not a proof\"}",
        "{\"type\":\"normalization\",\"data\":\"not a proof\"}",
        "{\"type\":\"denormalization\",\"data\":\"not a proof\"}",
    };
    for (proofs) |proof| {
        var valid = true;
        var err = LgBlob.empty();
        const status = lith_proof_verify(proof.ptr, proof.len, &valid, &err);
        defer lith_blob_free(&err);
        try std.testing.expectEqual(LgStatus.err_not_found, status);
        try std.testing.expect(!valid);
    }
}

test "malformed proof clears a previous successful verdict" {
    const proof = "not JSON";
    var valid = true;
    var err = LgBlob.empty();
    defer lith_blob_free(&err);
    try std.testing.expectEqual(LgStatus.err_invalid_argument, lith_proof_verify(proof.ptr, proof.len, &valid, &err));
    try std.testing.expect(!valid);
}

test "registered verifier controls the verdict and failures propagate" {
    // A test protocol, not a mathematical proof verifier. This positive control
    // shows that denying unavailable builtins does not disable registration.
    const TestVerifier = struct {
        fn check(ptr: [*]const u8, len: usize, _: ?*anyopaque) callconv(.c) LgStatus {
            return if (std.mem.eql(u8, ptr[0..len], "accepted-witness")) .ok else .err_invalid_argument;
        }
    };
    const kind = "test-protocol";
    try std.testing.expectEqual(LgStatus.ok, lith_proof_register_verifier(kind.ptr, kind.len, TestVerifier.check, null));
    defer _ = lith_proof_unregister_verifier(kind.ptr, kind.len);
    const good = "{\"type\":\"test-protocol\",\"data\":\"accepted-witness\"}";
    const bad = "{\"type\":\"test-protocol\",\"data\":\"forged-witness\"}";
    var valid = false;
    var err = LgBlob.empty();
    defer lith_blob_free(&err);
    try std.testing.expectEqual(LgStatus.ok, lith_proof_verify(good.ptr, good.len, &valid, &err));
    try std.testing.expect(valid);
    try std.testing.expectEqual(LgStatus.err_invalid_argument, lith_proof_verify(bad.ptr, bad.len, &valid, &err));
    try std.testing.expect(!valid);
    try std.testing.expect(err.len > 0);
}

test "lith_read_blocks reports a damaged block instead of skipping it" {
    const path = "test_scan_damaged.lgh";
    defer std.fs.cwd().deleteFile(path) catch {};

    var db: ?*LgDb = null;
    var err_blob: LgBlob = LgBlob.empty();
    try std.testing.expectEqual(LgStatus.ok, lith_db_open(path.ptr, path.len, null, 0, &db, &err_blob));
    defer _ = lith_db_close(db);

    const storage = db_registry.get(db.?).?.storage;
    const doc_type = @intFromEnum(blocks.BlockType.document);

    const a = try storage.allocateBlock(.document);
    var block_a = try storage.readBlock(a);
    try block_a.setPayload("document A");
    try storage.writeBlock(a, &block_a);

    // A reserved id that is never written leaves a hole; that is not damage.
    _ = storage.reserveBlockId();

    const b = try storage.allocateBlock(.document);
    var block_b = try storage.readBlock(b);
    try block_b.setPayload("document B");
    try storage.writeBlock(b, &block_b);

    var data: LgBlob = LgBlob.empty();
    var err: LgBlob = LgBlob.empty();
    try std.testing.expectEqual(LgStatus.ok, lith_read_blocks(db, doc_type, &data, &err));
    lith_blob_free(&data);
    lith_blob_free(&err);

    // Flip one payload byte of block A on disk: its checksum no longer matches.
    try storage.file.seekTo(a * blocks.BLOCK_SIZE + blocks.HEADER_SIZE);
    try storage.file.writeAll("X");

    // Before the fix this returned .ok with only document B in the array.
    var data2: LgBlob = LgBlob.empty();
    var err2: LgBlob = LgBlob.empty();
    defer lith_blob_free(&err2);
    try std.testing.expectEqual(LgStatus.err_internal, lith_read_blocks(db, doc_type, &data2, &err2));
}

test "lith_txn_commit reports every failed write or sync" {
    const path = "test_commit_fault.lgh";
    defer std.fs.cwd().deleteFile(path) catch {};
    const doc = "{\"name\":\"Dana\"}";
    const doc_type = @intFromEnum(blocks.BlockType.document);

    // Cut the commit at each disk step in turn. A commit that did not
    // complete must never return ok.
    var cut: usize = 0;
    var failures: usize = 0;
    while (true) : (cut += 1) {
        std.fs.cwd().deleteFile(path) catch {};

        var db: ?*LgDb = null;
        var err_blob: LgBlob = LgBlob.empty();
        try std.testing.expectEqual(LgStatus.ok, lith_db_open(path.ptr, path.len, null, 0, &db, &err_blob));

        var txn: ?*LgTxn = null;
        var txn_err: LgBlob = LgBlob.empty();
        try std.testing.expectEqual(LgStatus.ok, lith_txn_begin(db, .read_write, &txn, &txn_err));

        var applied = lith_apply(txn, doc.ptr, doc.len);
        try std.testing.expectEqual(LgStatus.ok, applied.status);
        lith_blob_free(&applied.data);
        lith_blob_free(&applied.error_blob);
        lith_blob_free(&applied.provenance);

        const storage = db_registry.get(db.?).?.storage;
        storage.fault = .{ .steps_left = cut };

        var commit_err: LgBlob = LgBlob.empty();
        const status = lith_txn_commit(txn, &commit_err);
        const fired = storage.fault.?.fired;
        storage.fault = null;

        if (fired) {
            // Before the fix a cut on the superblock flush or on either
            // sync still returned ok here.
            try std.testing.expect(status != .ok);
            try std.testing.expect(commit_err.len > 0);
            failures += 1;
            _ = lith_txn_abort(txn);
        } else {
            try std.testing.expectEqual(LgStatus.ok, status);
        }
        lith_blob_free(&commit_err);
        _ = lith_db_close(db);

        // Whatever the cut left behind opens and scans without error, and a
        // commit that returned ok is readable.
        var db2: ?*LgDb = null;
        try std.testing.expectEqual(LgStatus.ok, lith_db_open(path.ptr, path.len, null, 0, &db2, &err_blob));
        var data: LgBlob = LgBlob.empty();
        var scan_err: LgBlob = LgBlob.empty();
        try std.testing.expectEqual(LgStatus.ok, lith_read_blocks(db2, doc_type, &data, &scan_err));
        if (!fired) {
            try std.testing.expect(std.mem.indexOf(u8, data.ptr.?[0..data.len], "Dana") != null);
        }
        lith_blob_free(&data);
        lith_blob_free(&scan_err);
        _ = lith_db_close(db2);

        if (!fired) break;
    }
    try std.testing.expect(failures > 0);
}

test "lith_read_blocks reports a file that lost its tail while open" {
    const path = "test_scan_truncated.lgh";
    defer std.fs.cwd().deleteFile(path) catch {};
    const doc_type = @intFromEnum(blocks.BlockType.document);

    var db: ?*LgDb = null;
    var err_blob: LgBlob = LgBlob.empty();
    try std.testing.expectEqual(LgStatus.ok, lith_db_open(path.ptr, path.len, null, 0, &db, &err_blob));
    defer _ = lith_db_close(db);

    const storage = db_registry.get(db.?).?.storage;
    for ([_][]const u8{ "document A", "document B" }) |text| {
        const id = try storage.allocateBlock(.document);
        var block = try storage.readBlock(id);
        try block.setPayload(text);
        try storage.writeBlock(id, &block);
    }

    // An open transaction with a pending insert holds a reserved id that is
    // not on disk yet. That is not damage and must not fail the scan.
    var txn: ?*LgTxn = null;
    var txn_err: LgBlob = LgBlob.empty();
    try std.testing.expectEqual(LgStatus.ok, lith_txn_begin(db, .read_write, &txn, &txn_err));
    const doc = "pending";
    var applied = lith_apply(txn, doc.ptr, doc.len);
    try std.testing.expectEqual(LgStatus.ok, applied.status);
    lith_blob_free(&applied.data);
    lith_blob_free(&applied.error_blob);
    lith_blob_free(&applied.provenance);

    var data: LgBlob = LgBlob.empty();
    var err: LgBlob = LgBlob.empty();
    try std.testing.expectEqual(LgStatus.ok, lith_read_blocks(db, doc_type, &data, &err));
    try std.testing.expect(std.mem.indexOf(u8, data.ptr.?[0..data.len], "document B") != null);
    lith_blob_free(&data);
    lith_blob_free(&err);
    _ = lith_txn_abort(txn);

    // Drop the last block from the file behind the open handle.
    try storage.file.setEndPos(try storage.file.getEndPos() - blocks.BLOCK_SIZE);

    // Before the fix this returned ok with only document A.
    var data2: LgBlob = LgBlob.empty();
    var err2: LgBlob = LgBlob.empty();
    defer lith_blob_free(&err2);
    try std.testing.expectEqual(LgStatus.err_internal, lith_read_blocks(db, doc_type, &data2, &err2));
}

// ------------------------------------------------------------
// Commit failure tests
// ------------------------------------------------------------

/// Open `path` fresh and commit one document through the C API. Returns the
/// database handle and the document's block id.
fn openWithOneDocument(path: []const u8, db: *?*LgDb) !u64 {
    std.fs.cwd().deleteFile(path) catch {};
    var err_blob: LgBlob = LgBlob.empty();
    try std.testing.expectEqual(LgStatus.ok, lith_db_open(path.ptr, path.len, null, 0, db, &err_blob));

    var txn: ?*LgTxn = null;
    try std.testing.expectEqual(LgStatus.ok, lith_txn_begin(db.*, .read_write, &txn, &err_blob));
    const doc = "{\"name\":\"Erin\"}";
    var applied = lith_apply(txn, doc.ptr, doc.len);
    try std.testing.expectEqual(LgStatus.ok, applied.status);
    lith_blob_free(&applied.data);
    lith_blob_free(&applied.error_blob);
    lith_blob_free(&applied.provenance);
    try std.testing.expectEqual(LgStatus.ok, lith_txn_commit(txn, &err_blob));

    // The insert reserved the first id after the superblock.
    return 1;
}

test "delete and update refuse a block that is not a live document" {
    const path = "test_bad_target.lgh";
    defer std.fs.cwd().deleteFile(path) catch {};

    var db: ?*LgDb = null;
    const doc_id = try openWithOneDocument(path, &db);
    defer _ = lith_db_close(db);
    const storage = db_registry.get(db.?).?.storage;
    const journal_id = storage.superblock.journal_tail;
    try std.testing.expect(journal_id != 0 and journal_id != doc_id);

    var txn: ?*LgTxn = null;
    var err: LgBlob = LgBlob.empty();
    try std.testing.expectEqual(LgStatus.ok, lith_txn_begin(db, .read_write, &txn, &err));
    defer _ = lith_txn_abort(txn);

    const data = "overwritten";
    // The superblock, a journal entry, and an id that was never allocated.
    // Before the fix all of these were buffered with status ok; committing
    // the updates wrote a document block over the superblock and over the
    // journal entry, and the delete of a missing block was skipped silently.
    for ([_]u64{ 0, journal_id, 9999 }) |target| {
        try std.testing.expectEqual(LgStatus.err_not_found, lith_delete_block(txn, target, &err));
        lith_blob_free(&err);
        try std.testing.expectEqual(LgStatus.err_not_found, lith_update_block(txn, target, data.ptr, data.len, &err));
        lith_blob_free(&err);
    }

    // A live document can be deleted once, not twice.
    try std.testing.expectEqual(LgStatus.ok, lith_delete_block(txn, doc_id, &err));
    try std.testing.expectEqual(LgStatus.err_invalid_argument, lith_delete_block(txn, doc_id, &err));
    lith_blob_free(&err);
}

test "a delete that fails during commit fails the commit" {
    const path = "test_delete_fault.lgh";
    defer std.fs.cwd().deleteFile(path) catch {};

    var cut: usize = 0;
    var failures: usize = 0;
    while (true) : (cut += 1) {
        var db: ?*LgDb = null;
        const doc_id = try openWithOneDocument(path, &db);
        const storage = db_registry.get(db.?).?.storage;

        var txn: ?*LgTxn = null;
        var err: LgBlob = LgBlob.empty();
        try std.testing.expectEqual(LgStatus.ok, lith_txn_begin(db, .read_write, &txn, &err));
        try std.testing.expectEqual(LgStatus.ok, lith_delete_block(txn, doc_id, &err));

        // A transient fault: only the cut step fails. A fault that persisted
        // would also fail the superblock flush, which already fails the commit.
        storage.fault = .{ .steps_left = cut, .once = true };
        const status = lith_txn_commit(txn, &err);
        const fired = storage.fault.?.fired;
        storage.fault = null;

        if (fired) {
            // Before the fix a cut inside freeBlock was skipped with
            // `catch continue` and the commit returned ok.
            try std.testing.expect(status != .ok);
            failures += 1;
            _ = lith_txn_abort(txn);
        } else {
            try std.testing.expectEqual(LgStatus.ok, status);
            // A delete that was acknowledged has happened.
            try std.testing.expectEqual(@intFromEnum(blocks.BlockType.free), (try storage.readBlock(doc_id)).header.block_type);
        }
        lith_blob_free(&err);
        _ = lith_db_close(db);

        if (!fired) break;
    }
    try std.testing.expect(failures > 0);
}

test "a failed commit cannot be committed again" {
    const path = "test_commit_retry.lgh";
    defer std.fs.cwd().deleteFile(path) catch {};
    std.fs.cwd().deleteFile(path) catch {};

    var db: ?*LgDb = null;
    var err: LgBlob = LgBlob.empty();
    try std.testing.expectEqual(LgStatus.ok, lith_db_open(path.ptr, path.len, null, 0, &db, &err));
    defer _ = lith_db_close(db);
    const storage = db_registry.get(db.?).?.storage;

    var txn: ?*LgTxn = null;
    try std.testing.expectEqual(LgStatus.ok, lith_txn_begin(db, .read_write, &txn, &err));
    const doc = "{\"name\":\"Farid\"}";
    var applied = lith_apply(txn, doc.ptr, doc.len);
    try std.testing.expectEqual(LgStatus.ok, applied.status);
    lith_blob_free(&applied.data);
    lith_blob_free(&applied.error_blob);
    lith_blob_free(&applied.provenance);

    // Let the journal entry through (block write, sync, superblock write,
    // sync), then cut.
    storage.fault = .{ .steps_left = 4 };
    try std.testing.expect(lith_txn_commit(txn, &err) != .ok);
    lith_blob_free(&err);
    try std.testing.expect(storage.fault.?.fired);
    storage.fault = null;

    const journal_after_failure = storage.superblock.journal_tail;
    try std.testing.expect(journal_after_failure != 0);

    // Before the fix this second commit succeeded and appended the same
    // journal entry again.
    try std.testing.expectEqual(LgStatus.err_txn_not_active, lith_txn_commit(txn, &err));
    lith_blob_free(&err);
    try std.testing.expectEqual(journal_after_failure, storage.superblock.journal_tail);

    // Nothing more can be buffered on it either; it can only be aborted.
    var again = lith_apply(txn, doc.ptr, doc.len);
    try std.testing.expect(again.status != .ok);
    lith_blob_free(&again.data);
    lith_blob_free(&again.error_blob);
    lith_blob_free(&again.provenance);
    try std.testing.expectEqual(LgStatus.ok, lith_txn_abort(txn));
}

// A scan can fail for unrelated reasons. Sample this counter around each
// scan to establish that its capped allocator actually denied a request.
threadlocal var capped_request_refusals: usize = 0;

/// Model memory that is short rather than gone. Each callback enforces a
/// compile-time cap while the backing allocator handles smaller requests.
fn allocatorWithCap(comptime cap: usize) std.mem.Allocator {
    const backing = std.testing.allocator;
    const capped = struct {
        fn rejects(len: usize) bool {
            if (len <= cap) return false;
            capped_request_refusals += 1;
            return true;
        }

        fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            if (rejects(len)) return null;
            return backing.rawAlloc(len, alignment, ret_addr);
        }

        fn resize(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            if (rejects(new_len)) return false;
            return backing.rawResize(memory, alignment, new_len, ret_addr);
        }

        fn remap(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            if (rejects(new_len)) return null;
            return backing.rawRemap(memory, alignment, new_len, ret_addr);
        }
    };
    return .{
        .ptr = backing.ptr,
        .vtable = &.{
            .alloc = capped.alloc,
            .resize = capped.resize,
            .remap = capped.remap,
            .free = backing.vtable.free,
        },
    };
}

test "the scan returns the whole array or out-of-memory, never part of one" {
    const path = "test_scan_oom.lgh";
    defer std.fs.cwd().deleteFile(path) catch {};
    std.fs.cwd().deleteFile(path) catch {};
    const doc_type = @intFromEnum(blocks.BlockType.document);

    const storage = try blocks.BlockStorage.open(std.testing.allocator, path);
    defer storage.deinit();

    // Enough documents, with characters that need escaping, for the array to
    // grow through several allocations.
    var n: usize = 0;
    while (n < 12) : (n += 1) {
        const id = try storage.allocateBlock(.document);
        var block = try storage.readBlock(id);
        var text: [200]u8 = undefined;
        @memset(&text, 'x');
        text[0] = '"';
        text[1] = '\n';
        text[2] = 0x01;
        text[3] = @intCast('a' + n);
        try block.setPayload(&text);
        try storage.writeBlock(id, &block);
    }

    var failure: ScanFailure = .{};
    const whole = try scanBlocksJson(std.testing.allocator, storage, doc_type, &failure);
    defer std.testing.allocator.free(whole);
    try std.testing.expect(whole.len > 12 * 200);

    // Memory that runs out for good: fail from each allocation onward.
    var fail_at: usize = 0;
    var refused: usize = 0;
    while (true) : (fail_at += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_at });
        if (scanBlocksJson(failing.allocator(), storage, doc_type, &failure)) |got| {
            defer failing.allocator().free(got);
            try std.testing.expectEqualSlices(u8, whole, got);
            if (!failing.has_induced_failure) break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            refused += 1;
        }
    }
    try std.testing.expect(refused > 0);

    // Memory that is short: a growth of the array is refused while smaller
    // requests still succeed. Before the fix a refused append was skipped
    // with `catch continue`; when the array had one byte to spare, the
    // two-byte appends failed, the closing "]" fitted, the final copy
    // succeeded, and a cut-off array came back as success.
    //
    // One block of quote characters, each escaped to two bytes, at every
    // length and every cap, so that every amount of spare room occurs. It has
    // its own block type so the scan returns it alone.
    const max_quote_len = 120;
    const json_overhead = std.fmt.comptimePrint(
        "[{{\"block_id\":{d},\"size\":{d},\"data\":\"\"}}]",
        .{ std.math.maxInt(u64), max_quote_len },
    ).len;
    // A quote expands to two bytes. Bound the table by twice the longest
    // possible single-record result and assert that the sweep fits below.
    const max_cap = 2 * (json_overhead + 2 * max_quote_len);
    const capped_allocators = comptime blk: {
        @setEvalBranchQuota(4 * max_cap);
        var allocators: [max_cap]std.mem.Allocator = undefined;
        for (&allocators, 1..) |*allocator, cap| allocator.* = allocatorWithCap(cap);
        break :blk allocators;
    };
    for (capped_allocators, 1..) |allocator, cap| {
        try std.testing.expectError(error.OutOfMemory, allocator.alloc(u8, cap + 1));
        const small = try allocator.alloc(u8, cap);
        allocator.free(small);
    }

    const quotes_id = try storage.allocateBlock(.schema);
    const quotes_type = @intFromEnum(blocks.BlockType.schema);
    var short: usize = 0;
    var len: usize = 1;
    while (len <= max_quote_len) : (len += 1) {
        var quotes: [max_quote_len]u8 = undefined;
        @memset(&quotes, '"');
        var block = try storage.readBlock(quotes_id);
        try block.setPayload(quotes[0..len]);
        try storage.writeBlock(quotes_id, &block);

        const want = try scanBlocksJson(std.testing.allocator, storage, quotes_type, &failure);
        defer std.testing.allocator.free(want);

        const last_cap = want.len * 2;
        try std.testing.expect(last_cap <= capped_allocators.len);
        for (capped_allocators[0..last_cap]) |allocator| {
            const refusals_before_scan = capped_request_refusals;
            if (scanBlocksJson(allocator, storage, quotes_type, &failure)) |got| {
                defer allocator.free(got);
                try std.testing.expectEqualSlices(u8, want, got);
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                try std.testing.expect(capped_request_refusals > refusals_before_scan);
                short += 1;
            }
        }
    }
    try std.testing.expect(short > 0);
}
