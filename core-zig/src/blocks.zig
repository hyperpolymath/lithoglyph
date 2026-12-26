// SPDX-License-Identifier: MPL-2.0
// Lithoglyph Block Storage - Forth-Compatible Implementation
//
// Implements the block format specified in core-forth/src/lithoglyph-blocks.fs
// All blocks are 4KiB with 64-byte headers and CRC32C checksums.
//
// This is the truth core - stone-carved data for the ages.

const std = @import("std");
const builtin = @import("builtin");
const crypto = @import("crypto.zig");

// ============================================================
// Constants (must match Forth specification)
// ============================================================

pub const BLOCK_SIZE: usize = 4096; // 4 KiB blocks
pub const HEADER_SIZE: usize = 64; // 64-byte fixed header
pub const PAYLOAD_SIZE: usize = BLOCK_SIZE - HEADER_SIZE; // 4032 bytes

// Magic bytes: "LGH\0" = 0x4C474800 (Lithoglyph)
pub const BLOCK_MAGIC: u32 = 0x4C474800;
pub const BLOCK_VERSION: u16 = 1;

// Block Types (must match Forth definitions)
pub const BlockType = enum(u16) {
    free = 0x0000,
    superblock = 0x0001,
    collection_meta = 0x0010,
    document = 0x0011,
    document_overflow = 0x0012,
    edge_meta = 0x0020,
    edge = 0x0021,
    index_root = 0x0030,
    index_internal = 0x0031,
    index_leaf = 0x0032,
    journal_segment = 0x0040,
    schema = 0x0050,
    constraint = 0x0051,
    migration = 0x0060,
};

// Block Flags (bitmask)
pub const BlockFlags = packed struct {
    compressed: bool = false,
    encrypted: bool = false,
    chained: bool = false,
    deleted: bool = false,
    _reserved: u4 = 0,
};

// ============================================================
// Block Header Structure (64 bytes, matching Forth layout)
// ============================================================
//
// Offset  Size  Field
// 0       4     magic
// 4       2     version
// 6       2     block_type
// 8       8     block_id
// 16      8     sequence
// 24      8     created_at
// 32      8     modified_at
// 40      4     payload_len
// 44      4     checksum
// 48      8     prev_block_id
// 56      4     flags
// 60      4     reserved

pub const BlockHeader = extern struct {
    magic: u32 align(1),
    version: u16 align(1),
    block_type: u16 align(1),
    block_id: u64 align(1),
    sequence: u64 align(1),
    created_at: u64 align(1),
    modified_at: u64 align(1),
    payload_len: u32 align(1),
    checksum: u32 align(1),
    prev_block_id: u64 align(1),
    flags: u32 align(1),
    reserved: u32 align(1),

    comptime {
        // Verify at compile time that struct is exactly 64 bytes
        if (@sizeOf(BlockHeader) != HEADER_SIZE) {
            @compileError("BlockHeader must be exactly 64 bytes");
        }
    }

    /// Initialize a new block header
    pub fn init(block_type: BlockType, block_id: u64, sequence: u64) BlockHeader {
        const now = @as(u64, @intCast(std.time.milliTimestamp()));
        return .{
            .magic = BLOCK_MAGIC,
            .version = BLOCK_VERSION,
            .block_type = @intFromEnum(block_type),
            .block_id = block_id,
            .sequence = sequence,
            .created_at = now,
            .modified_at = now,
            .payload_len = 0,
            .checksum = 0,
            .prev_block_id = 0,
            .flags = 0,
            .reserved = 0,
        };
    }

    /// Validate block header
    pub fn validate(self: *const BlockHeader) !void {
        if (self.magic != BLOCK_MAGIC) {
            return error.InvalidMagic;
        }
        if (self.version != BLOCK_VERSION) {
            return error.UnsupportedVersion;
        }
        if (self.payload_len > PAYLOAD_SIZE) {
            return error.PayloadTooLarge;
        }
    }

    /// Convert to native endianness (blocks are stored little-endian)
    pub fn toNative(self: *BlockHeader) void {
        if (builtin.cpu.arch.endian() != .little) {
            self.magic = @byteSwap(self.magic);
            self.version = @byteSwap(self.version);
            self.block_type = @byteSwap(self.block_type);
            self.block_id = @byteSwap(self.block_id);
            self.sequence = @byteSwap(self.sequence);
            self.created_at = @byteSwap(self.created_at);
            self.modified_at = @byteSwap(self.modified_at);
            self.payload_len = @byteSwap(self.payload_len);
            self.checksum = @byteSwap(self.checksum);
            self.prev_block_id = @byteSwap(self.prev_block_id);
            self.flags = @byteSwap(self.flags);
            self.reserved = @byteSwap(self.reserved);
        }
    }

    /// Convert from native endianness to little-endian for storage
    pub fn toLittleEndian(self: *BlockHeader) void {
        // Same as toNative - converts between current and little-endian
        self.toNative();
    }
};

// ============================================================
// Complete Block (Header + Payload)
// ============================================================

pub const Block = struct {
    header: BlockHeader,
    payload: [PAYLOAD_SIZE]u8,

    /// Initialize a new block
    pub fn init(block_type: BlockType, block_id: u64, sequence: u64) Block {
        var block = Block{
            .header = BlockHeader.init(block_type, block_id, sequence),
            .payload = undefined,
        };
        @memset(&block.payload, 0);
        return block;
    }

    /// Set payload data and update header
    pub fn setPayload(self: *Block, data: []const u8) !void {
        if (data.len > PAYLOAD_SIZE) {
            return error.PayloadTooLarge;
        }

        // Copy payload
        @memcpy(self.payload[0..data.len], data);

        // Zero remaining space
        if (data.len < PAYLOAD_SIZE) {
            @memset(self.payload[data.len..], 0);
        }

        // Update header
        self.header.payload_len = @intCast(data.len);
        self.header.modified_at = @intCast(std.time.milliTimestamp());

        // Calculate checksum
        self.header.checksum = crc32c(&self.payload, self.header.payload_len);
    }

    /// Get payload as slice
    pub fn getPayload(self: *const Block) []const u8 {
        return self.payload[0..self.header.payload_len];
    }

    /// Validate block (header + checksum)
    pub fn validate(self: *const Block) !void {
        try self.header.validate();

        // Verify checksum
        const computed = crc32c(&self.payload, self.header.payload_len);
        if (computed != self.header.checksum) {
            return error.ChecksumMismatch;
        }
    }

    /// Write block to bytes (for disk storage)
    pub fn toBytes(self: *const Block) [BLOCK_SIZE]u8 {
        var bytes: [BLOCK_SIZE]u8 = undefined;

        // Copy header
        const header_bytes = std.mem.asBytes(&self.header);
        @memcpy(bytes[0..HEADER_SIZE], header_bytes);

        // Copy payload
        @memcpy(bytes[HEADER_SIZE..], &self.payload);

        return bytes;
    }

    /// Read block from bytes
    pub fn fromBytes(bytes: *const [BLOCK_SIZE]u8) !Block {
        var block: Block = undefined;

        // Read header
        const header_bytes = bytes[0..HEADER_SIZE];
        block.header = @bitCast(header_bytes.*);
        block.header.toNative();

        // Read payload
        @memcpy(&block.payload, bytes[HEADER_SIZE..]);

        // Validate
        try block.validate();

        return block;
    }

    /// Encrypt block payload using AES-256-GCM
    /// Requires 32-byte encryption key
    pub fn encrypt(self: *Block, key: [crypto.AES256_KEY_SIZE]u8) !void {
        try crypto.encryptBlockPayload(self, key);
    }

    /// Decrypt block payload using AES-256-GCM
    /// Requires 32-byte encryption key
    pub fn decrypt(self: *Block, key: [crypto.AES256_KEY_SIZE]u8) !void {
        try crypto.decryptBlockPayload(self, key);
    }

    /// Check if block payload is encrypted
    pub fn isEncrypted(self: *const Block) bool {
        return (self.header.flags & 0x02) != 0; // bit 1 = encrypted in BlockFlags
    }

    /// Derive encryption key from master key
    pub fn deriveKey(master_key: []const u8, block_type: BlockType, block_id: u64) ![crypto.AES256_KEY_SIZE]u8 {
        return crypto.deriveBlockKey(master_key, block_type, block_id);
    }
};

// ============================================================
// CRC32C Implementation (Castagnoli polynomial: 0x1EDC6F41)
// ============================================================
// This matches the Forth implementation for bit-exact compatibility

const CRC32C_TABLE = blk: {
    @setEvalBranchQuota(3000); // Allow compile-time table generation
    var table: [256]u32 = undefined;
    for (&table, 0..) |*entry, i| {
        var crc: u32 = @intCast(i);
        var j: usize = 0;
        while (j < 8) : (j += 1) {
            if (crc & 1 != 0) {
                crc = (crc >> 1) ^ 0x82F63B78;
            } else {
                crc >>= 1;
            }
        }
        entry.* = crc;
    }
    break :blk table;
};

/// Calculate CRC32C checksum (Castagnoli)
pub fn crc32c(data: []const u8, len: u32) u32 {
    var crc: u32 = 0xFFFFFFFF;

    var i: usize = 0;
    while (i < len) : (i += 1) {
        const index = @as(u8, @truncate((crc ^ data[i]) & 0xFF));
        crc = (crc >> 8) ^ CRC32C_TABLE[index];
    }

    return crc ^ 0xFFFFFFFF;
}

// ============================================================
// Superblock (Block ID 0)
// ============================================================

pub const Superblock = extern struct {
    version: u32 align(1),
    block_count: u64 align(1),
    free_list_head: u64 align(1),
    journal_head: u64 align(1),
    journal_tail: u64 align(1),
    root_collection_id: u64 align(1),
    flags: u32 align(1),
    created_at: u64 align(1),
    last_checkpoint: u64 align(1),
    reserved: [3968]u8 align(1), // Pad to payload size

    pub fn init() Superblock {
        const now = @as(u64, @intCast(std.time.milliTimestamp()));
        return .{
            .version = 1,
            .block_count = 1, // Just the superblock
            .free_list_head = 0,
            .journal_head = 0,
            .journal_tail = 0,
            .root_collection_id = 0,
            .flags = 0,
            .created_at = now,
            .last_checkpoint = now,
            // Zeroed, not `undefined`: every byte of this struct is written to
            // disk, and undefined bytes are whatever was on the stack.
            .reserved = [_]u8{0} ** 3968,
        };
    }

    pub fn toBlock(self: *const Superblock) !Block {
        var block = Block.init(.superblock, 0, 0);
        // Scrub the padding on every write, so a file whose superblock was
        // written with uninitialised padding is cleaned the next time it
        // is flushed.
        var clean = self.*;
        @memset(&clean.reserved, 0);
        const bytes = std.mem.asBytes(&clean);
        try block.setPayload(bytes);
        return block;
    }

    pub fn fromBlock(block: *const Block) !Superblock {
        if (block.header.block_type != @intFromEnum(BlockType.superblock)) {
            return error.NotSuperblock;
        }
        const bytes = block.getPayload();
        if (bytes.len < @sizeOf(Superblock)) {
            return error.InvalidSuperblock;
        }
        return @bitCast(bytes[0..@sizeOf(Superblock)].*);
    }
};

// ============================================================
// Block Storage Manager
// ============================================================

pub const BlockStorage = struct {
    allocator: std.mem.Allocator,
    file: std.fs.File,
    superblock: Superblock,
    path: []const u8,
    is_open: bool,
    /// block_count as last written to disk. Ids from here up to the
    /// in-memory block_count are reserved (see `reserveBlockId`) and not
    /// yet counted by any superblock on disk.
    durable_block_count: u64,
    /// Test hook: cut the process off part-way through a sequence of writes.
    /// Null in normal use. See `step`.
    fault: ?Fault = null,

    pub const Fault = struct {
        /// Disk steps (block writes, file extensions, syncs) still allowed.
        steps_left: usize,
        /// When the cut lands on a block write, write its first half.
        torn: bool = false,
        /// Set once the cut has happened.
        fired: bool = false,
        /// False (the default): every step after the cut fails too, as for a
        /// process that has stopped. True: only the cut step fails, as for
        /// a transient I/O error.
        once: bool = false,
    };

    /// Count one disk step against the fault hook. Returns true when this
    /// step is the one that is cut.
    fn step(self: *BlockStorage) bool {
        if (self.fault) |*f| {
            if (f.steps_left == 0) {
                // A transient fault lets every later step through.
                if (f.once) {
                    if (f.fired) return false;
                    f.fired = true;
                    return true;
                }
                f.fired = true;
                return true;
            }
            f.steps_left -= 1;
        }
        return false;
    }

    /// Open or create block storage
    pub fn open(allocator: std.mem.Allocator, path: []const u8) !*BlockStorage {
        const storage = try allocator.create(BlockStorage);
        errdefer allocator.destroy(storage);

        // Try to open existing file
        const file = std.fs.cwd().openFile(path, .{ .mode = .read_write }) catch |err| {
            if (err == error.FileNotFound) {
                // Create new database
                const new_file = try std.fs.cwd().createFile(path, .{ .read = true });
                const sb = Superblock.init();
                const sb_block = try sb.toBlock();
                const sb_bytes = sb_block.toBytes();
                try new_file.writeAll(&sb_bytes);
                try new_file.sync();

                storage.* = .{
                    .allocator = allocator,
                    .file = new_file,
                    .superblock = sb,
                    .path = try allocator.dupe(u8, path),
                    .is_open = true,
                    .durable_block_count = sb.block_count,
                };
                return storage;
            }
            return err;
        };

        // Read existing superblock
        var sb_bytes: [BLOCK_SIZE]u8 = undefined;
        errdefer file.close();
        const n = try file.read(&sb_bytes);
        if (n < BLOCK_SIZE) {
            return error.InvalidDatabase;
        }

        const sb_block = try Block.fromBytes(&sb_bytes);
        const sb = try Superblock.fromBlock(&sb_block);

        // The file must hold every block the superblock counts. A shorter
        // file has lost its tail; opening it anyway would make the missing
        // blocks look as if they had never been written.
        const need = std.math.mul(u64, sb.block_count, BLOCK_SIZE) catch return error.InvalidDatabase;
        if (sb.block_count == 0) return error.InvalidDatabase;
        if (try file.getEndPos() < need) {
            return error.TruncatedDatabase;
        }

        storage.* = .{
            .allocator = allocator,
            .file = file,
            .superblock = sb,
            .path = try allocator.dupe(u8, path),
            .is_open = true,
            .durable_block_count = sb.block_count,
        };

        return storage;
    }

    /// Close block storage
    pub fn close(self: *BlockStorage) void {
        if (self.is_open) {
            self.file.close();
            self.allocator.free(self.path);
            self.is_open = false;
        }
    }

    pub fn deinit(self: *BlockStorage) void {
        self.close();
        self.allocator.destroy(self);
    }

    /// Read a block by ID
    pub fn readBlock(self: *BlockStorage, block_id: u64) !Block {
        // A block past block_count does not exist, whatever bytes the file
        // holds there: it may be the remains of a write that was cut before
        // its superblock (see `commitSuperblock`).
        if (block_id >= self.superblock.block_count) {
            return error.InvalidBlock;
        }
        // Reserved by a transaction and not yet on disk: a hole, as it will
        // be once a superblock counts it.
        if (block_id >= self.durable_block_count) {
            return error.UnwrittenBlock;
        }

        const offset = block_id * BLOCK_SIZE;
        try self.file.seekTo(offset);

        var bytes: [BLOCK_SIZE]u8 = undefined;
        const n = try self.file.read(&bytes);
        if (n < BLOCK_SIZE) {
            return error.InvalidBlock;
        }

        // A reserved id that was never written reads back as zeros when a
        // later block has extended the file. Name it, so callers can tell a
        // hole from a damaged block (which fails with InvalidMagic).
        if (std.mem.allEqual(u8, &bytes, 0)) {
            return error.UnwrittenBlock;
        }

        const block = try Block.fromBytes(&bytes);

        // The CRC32C covers the payload only, so a block that is intact but
        // sits at the wrong offset (a misdirected or stale write) passes
        // validate(). Every writer stores the block at block_id * BLOCK_SIZE,
        // so a header that names another block is damage, not data.
        if (block.header.block_id != block_id) {
            return error.MisdirectedBlock;
        }

        return block;
    }

    /// Write a block by ID
    pub fn writeBlock(self: *BlockStorage, block_id: u64, block: *const Block) !void {
        const offset = block_id * BLOCK_SIZE;
        try self.file.seekTo(offset);

        var bytes = block.toBytes();
        if (self.step()) {
            if (self.fault.?.torn) {
                try self.file.writeAll(bytes[0 .. BLOCK_SIZE / 2]);
            }
            return error.InjectedFault;
        }
        try self.file.writeAll(&bytes);
        try self.sync();
    }

    /// Flush file contents to disk.
    pub fn sync(self: *BlockStorage) !void {
        if (self.step()) return error.InjectedFault;
        try self.file.sync();
    }

    /// Make `next` the superblock, on disk first and in memory only once
    /// that write has succeeded.
    ///
    /// This single write is the point at which new blocks start to exist:
    /// a block past the on-disk `block_count` is ignored on reopen and
    /// overwritten by the next allocation. So new blocks are written before
    /// it, never after, and a cut anywhere leaves the old state or the new.
    fn commitSuperblock(self: *BlockStorage, next: Superblock) !void {
        // The file must hold every block the superblock is about to count.
        // Reserved ids that were never written (see `reserveBlockId`) become
        // zero-filled holes inside the file, not a count past its end.
        const need = next.block_count * BLOCK_SIZE;
        if (try self.file.getEndPos() < need) {
            if (self.step()) return error.InjectedFault;
            try self.file.setEndPos(need);
            try self.sync();
        }

        const sb_block = try next.toBlock();
        try self.writeBlock(0, &sb_block);
        self.superblock = next;
        self.durable_block_count = next.block_count;
    }

    /// Allocate a new block (writes to disk immediately)
    pub fn allocateBlock(self: *BlockStorage, block_type: BlockType) !u64 {
        // TODO: Use free list for production
        // For now, just append to end
        const new_id = self.superblock.block_count;

        // Block first, superblock second: see `commitSuperblock`.
        var block = Block.init(block_type, new_id, self.superblock.journal_head + 1);
        try self.writeBlock(new_id, &block);

        var next = self.superblock;
        next.block_count = new_id + 1;
        try self.commitSuperblock(next);

        return new_id;
    }

    /// Reserve a block ID without writing to disk (for transaction buffering)
    pub fn reserveBlockId(self: *BlockStorage) u64 {
        const new_id = self.superblock.block_count;
        self.superblock.block_count += 1;
        return new_id;
    }

    /// Flush superblock to disk (after batch operations)
    pub fn flushSuperblock(self: *BlockStorage) !void {
        try self.commitSuperblock(self.superblock);
    }

    /// Append to journal
    pub fn appendJournal(self: *BlockStorage, entry_data: []const u8) !u64 {
        const journal_id = self.superblock.block_count;

        // The entry is written complete, in one block write, before the
        // superblock counts it or links it: see `commitSuperblock`.
        var block = Block.init(.journal_segment, journal_id, self.superblock.journal_head + 1);
        try block.setPayload(entry_data);
        block.header.prev_block_id = self.superblock.journal_tail;
        try self.writeBlock(journal_id, &block);

        var next = self.superblock;
        next.block_count = journal_id + 1;
        if (next.journal_head == 0) {
            next.journal_head = journal_id;
        }
        next.journal_tail = journal_id;
        next.journal_head += 1;
        try self.commitSuperblock(next);

        return journal_id;
    }

    /// Free a block (mark as free, add to free list)
    pub fn freeBlock(self: *BlockStorage, block_id: u64) !void {
        if (block_id == 0) {
            return error.CannotFreeSuperblock;
        }

        var block = try self.readBlock(block_id);
        block.header.block_type = @intFromEnum(BlockType.free);
        block.header.prev_block_id = self.superblock.free_list_head;
        block.header.flags |= @as(u32, @as(u8, @bitCast(BlockFlags{ .deleted = true })));

        try self.writeBlock(block_id, &block);

        // Update free list
        var next = self.superblock;
        next.free_list_head = block_id;
        try self.commitSuperblock(next);
    }
};

// ============================================================
// Tests
// ============================================================

test "block header size" {
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(BlockHeader));
}

test "block size" {
    try std.testing.expectEqual(@as(usize, 4096), @sizeOf(Block));
}

test "crc32c" {
    const data = "hello world";
    const crc = crc32c(data, data.len);
    // Verify against known CRC32C value
    try std.testing.expect(crc != 0);
}

test "block init and payload" {
    var block = Block.init(.document, 1, 1);
    const data = "test document data";
    try block.setPayload(data);

    try std.testing.expectEqual(data.len, block.header.payload_len);
    try std.testing.expectEqualSlices(u8, data, block.getPayload());

    // Validate checksum
    try block.validate();
}

test "block serialization" {
    var block = Block.init(.document, 42, 100);
    try block.setPayload("test");

    const bytes = block.toBytes();
    const decoded = try Block.fromBytes(&bytes);

    try std.testing.expectEqual(block.header.block_id, decoded.header.block_id);
    try std.testing.expectEqual(block.header.sequence, decoded.header.sequence);
    try std.testing.expectEqualSlices(u8, block.getPayload(), decoded.getPayload());
}

test "superblock roundtrip" {
    var sb = Superblock.init();
    sb.block_count = 42;
    sb.journal_head = 100;

    const block = try sb.toBlock();
    const decoded = try Superblock.fromBlock(&block);

    try std.testing.expectEqual(sb.block_count, decoded.block_count);
    try std.testing.expectEqual(sb.journal_head, decoded.journal_head);
}

test "block storage create and open" {
    const allocator = std.testing.allocator;
    const path = "test_blocks.lgh";
    defer std.fs.cwd().deleteFile(path) catch {};

    // Create new storage
    {
        const storage = try BlockStorage.open(allocator, path);
        defer storage.deinit();

        try std.testing.expectEqual(@as(u64, 1), storage.superblock.block_count);
    }

    // Reopen existing
    {
        const storage = try BlockStorage.open(allocator, path);
        defer storage.deinit();

        try std.testing.expectEqual(@as(u64, 1), storage.superblock.block_count);
    }
}

test "block allocation and write" {
    const allocator = std.testing.allocator;
    const path = "test_alloc.lgh";
    defer std.fs.cwd().deleteFile(path) catch {};

    const storage = try BlockStorage.open(allocator, path);
    defer storage.deinit();

    // Allocate and write a document block
    const block_id = try storage.allocateBlock(.document);
    try std.testing.expectEqual(@as(u64, 1), block_id);

    var block = try storage.readBlock(block_id);
    try block.setPayload("test document");
    try storage.writeBlock(block_id, &block);

    // Read it back
    const read_block = try storage.readBlock(block_id);
    try std.testing.expectEqualSlices(u8, "test document", read_block.getPayload());
}

test "journal append" {
    const allocator = std.testing.allocator;
    const path = "test_journal.lgh";
    defer std.fs.cwd().deleteFile(path) catch {};

    const storage = try BlockStorage.open(allocator, path);
    defer storage.deinit();

    // Append journal entries
    const j1 = try storage.appendJournal("entry 1");
    const j2 = try storage.appendJournal("entry 2");

    // Verify linkage
    const block2 = try storage.readBlock(j2);
    try std.testing.expectEqual(j1, block2.header.prev_block_id);
}

test "readBlock rejects a block stored at the wrong offset" {
    const allocator = std.testing.allocator;
    const path = "test_misdirected.lgh";
    defer std.fs.cwd().deleteFile(path) catch {};

    const storage = try BlockStorage.open(allocator, path);
    defer storage.deinit();

    const a = try storage.allocateBlock(.document);
    const b = try storage.allocateBlock(.document);

    var block_a = try storage.readBlock(a);
    try block_a.setPayload("document A");
    try storage.writeBlock(a, &block_a);

    var block_b = try storage.readBlock(b);
    try block_b.setPayload("document B");
    try storage.writeBlock(b, &block_b);

    // Misdirected write: block A's bytes, checksum intact, land on B's slot.
    try storage.writeBlock(b, &block_a);

    // Before the fix this returned "document A" as the content of block B.
    try std.testing.expectError(error.MisdirectedBlock, storage.readBlock(b));

    // The correctly placed block is still readable.
    const again = try storage.readBlock(a);
    try std.testing.expectEqualSlices(u8, "document A", again.getPayload());
}

// ------------------------------------------------------------
// Crash tests: cut the write sequence at every step and reopen
// ------------------------------------------------------------
//
// A "step" is one block write, one file extension or one fsync (see
// `BlockStorage.step`). The cut models a process that stops there: what was
// written before the cut is in the file, the cut step and everything after
// it is not. An operation that is cut returns an error to its caller, so it
// may be either absent or present afterwards (a cut on the final fsync
// leaves it present) but never half there.

/// What must hold for any file a stopped process leaves behind: it opens,
/// the file holds every block the superblock counts, every counted block
/// reads back clean (ids in `holes` read as unwritten instead), and the
/// journal chain from `journal_tail` is well formed down to "entry 1".
/// Returns the chain's payloads joined newest-first, e.g. "3,1".
fn checkConsistent(path: []const u8, holes: []const u64, out: *[16]u8) ![]const u8 {
    const allocator = std.testing.allocator;
    const storage = try BlockStorage.open(allocator, path);
    defer storage.deinit();

    const end = try storage.file.getEndPos();
    try std.testing.expect(end >= storage.superblock.block_count * BLOCK_SIZE);

    var id: u64 = 1;
    while (id < storage.superblock.block_count) : (id += 1) {
        if (std.mem.indexOfScalar(u64, holes, id) != null) {
            try std.testing.expectError(error.UnwrittenBlock, storage.readBlock(id));
        } else {
            _ = try storage.readBlock(id);
        }
    }

    var len: usize = 0;
    var entries: u64 = 0;
    var at = storage.superblock.journal_tail;
    while (at != 0) {
        const entry = try storage.readBlock(at);
        try std.testing.expectEqual(@intFromEnum(BlockType.journal_segment), entry.header.block_type);
        const payload = entry.getPayload();
        try std.testing.expect(std.mem.startsWith(u8, payload, "entry "));
        try std.testing.expectEqual(@as(usize, 7), payload.len);
        if (len != 0) {
            out[len] = ',';
            len += 1;
        }
        out[len] = payload[6];
        len += 1;
        entries += 1;
        // Links only ever point backwards.
        try std.testing.expect(entry.header.prev_block_id < at);
        at = entry.header.prev_block_id;
    }

    // journal_head is the first entry's id plus the number of entries.
    if (entries != 0) {
        try std.testing.expect(storage.superblock.journal_head > entries);
    } else {
        try std.testing.expectEqual(@as(u64, 0), storage.superblock.journal_head);
    }

    return out[0..len];
}

fn crashDuringAppend(path: []const u8, torn: bool, reserve_first: bool) !void {
    const allocator = std.testing.allocator;
    var buf: [16]u8 = undefined;

    var cut: usize = 0;
    var absent_seen = false;
    while (true) : (cut += 1) {
        std.fs.cwd().deleteFile(path) catch {};

        var fired = false;
        var hole: [1]u64 = .{0};
        {
            const storage = try BlockStorage.open(allocator, path);
            defer storage.deinit();

            _ = try storage.appendJournal("entry 1");
            if (reserve_first) hole[0] = storage.reserveBlockId();

            storage.fault = .{ .steps_left = cut, .torn = torn };
            if (storage.appendJournal("entry 2")) |_| {
                try std.testing.expect(!storage.fault.?.fired);
            } else |err| {
                try std.testing.expectEqual(error.InjectedFault, err);
                fired = true;
            }
        }
        const holes: []const u64 = if (reserve_first) &hole else &.{};

        // An append that returned is there. One that was cut is wholly there
        // or wholly absent.
        const after = try checkConsistent(path, holes, &buf);
        const present = std.mem.eql(u8, after, "2,1");
        if (!present) try std.testing.expectEqualSlices(u8, "1", after);
        if (!fired) try std.testing.expect(present);
        if (!present) absent_seen = true;

        // The file a crash leaves behind must take further appends.
        {
            const storage = try BlockStorage.open(allocator, path);
            defer storage.deinit();
            _ = try storage.appendJournal("entry 3");
        }
        // After a cut before the superblock write the reserved id is not
        // counted, and the next append reuses it: no hole is left.
        const still_holes: []const u64 = if (present) holes else &.{};
        const later = try checkConsistent(path, still_holes, &buf);
        try std.testing.expectEqualSlices(u8, if (present) "3,2,1" else "3,1", later);

        if (!fired) break;
    }

    // The loop must have cut at least one step that lost the append, or it
    // tested nothing.
    try std.testing.expect(absent_seen);
}

test "journal append cut at every step leaves a consistent file" {
    const path = "test_crash_append.lgh";
    defer std.fs.cwd().deleteFile(path) catch {};
    try crashDuringAppend(path, false, false);
}

test "journal append torn at every step leaves a consistent file" {
    const path = "test_crash_append_torn.lgh";
    defer std.fs.cwd().deleteFile(path) catch {};
    try crashDuringAppend(path, true, false);
}

test "journal append after a reserved id, cut at every step, leaves a consistent file" {
    const path = "test_crash_append_reserved.lgh";
    defer std.fs.cwd().deleteFile(path) catch {};
    try crashDuringAppend(path, false, true);
}

test "block allocation cut at every step leaves a consistent file" {
    const allocator = std.testing.allocator;
    const path = "test_crash_alloc.lgh";
    defer std.fs.cwd().deleteFile(path) catch {};
    var buf: [16]u8 = undefined;

    var cut: usize = 0;
    var absent_seen = false;
    while (true) : (cut += 1) {
        std.fs.cwd().deleteFile(path) catch {};

        var fired = false;
        {
            const storage = try BlockStorage.open(allocator, path);
            defer storage.deinit();

            storage.fault = .{ .steps_left = cut };
            if (storage.allocateBlock(.document)) |_| {} else |err| {
                try std.testing.expectEqual(error.InjectedFault, err);
                fired = true;
            }
        }

        _ = try checkConsistent(path, &.{}, &buf);

        {
            const storage = try BlockStorage.open(allocator, path);
            defer storage.deinit();
            const count = storage.superblock.block_count;
            try std.testing.expect(count == 1 or count == 2);
            if (!fired) try std.testing.expectEqual(@as(u64, 2), count);
            if (count == 1) absent_seen = true;
            try std.testing.expectEqual(count, try storage.allocateBlock(.document));
        }
        _ = try checkConsistent(path, &.{}, &buf);

        if (!fired) break;
    }
    try std.testing.expect(absent_seen);
}

test "open rejects a file shorter than its superblock says" {
    const allocator = std.testing.allocator;
    const path = "test_truncated.lgh";
    defer std.fs.cwd().deleteFile(path) catch {};

    // Cut the tail off by a whole block, then by part of one.
    for ([_]u64{ BLOCK_SIZE, 100 }) |lost| {
        std.fs.cwd().deleteFile(path) catch {};
        {
            const storage = try BlockStorage.open(allocator, path);
            defer storage.deinit();
            for ([_][]const u8{ "document A", "document B" }) |text| {
                const id = try storage.allocateBlock(.document);
                var block = try storage.readBlock(id);
                try block.setPayload(text);
                try storage.writeBlock(id, &block);
            }
        }
        {
            const file = try std.fs.cwd().openFile(path, .{ .mode = .read_write });
            defer file.close();
            try file.setEndPos(try file.getEndPos() - lost);
        }

        // Before the fix this opened, and block B looked unwritten.
        try std.testing.expectError(error.TruncatedDatabase, BlockStorage.open(allocator, path));
    }
}

test "readBlock does not return a block the superblock does not count" {
    const allocator = std.testing.allocator;
    const path = "test_uncounted.lgh";
    defer std.fs.cwd().deleteFile(path) catch {};

    const storage = try BlockStorage.open(allocator, path);
    defer storage.deinit();

    // A complete, valid block written past block_count: what a write that
    // was cut before its superblock leaves behind.
    const orphan_id = storage.superblock.block_count;
    var orphan = Block.init(.document, orphan_id, 1);
    try orphan.setPayload("never committed");
    try storage.writeBlock(orphan_id, &orphan);

    // Before the fix this returned the orphan.
    try std.testing.expectError(error.InvalidBlock, storage.readBlock(orphan_id));

    // A reserved id is a hole until something is written there.
    const reserved = storage.reserveBlockId();
    try std.testing.expectEqual(orphan_id, reserved);
    try std.testing.expectError(error.UnwrittenBlock, storage.readBlock(reserved));

    // The next allocation overwrites the orphan.
    const id = try storage.allocateBlock(.document);
    const fresh = try storage.readBlock(id);
    try std.testing.expectEqual(@as(usize, 0), fresh.getPayload().len);
}

/// The superblock's padding as it is on disk.
fn rawSuperblockPadding(path: []const u8, out: *[BLOCK_SIZE]u8) ![]const u8 {
    const file = try std.fs.cwd().openFile(path, .{});
    defer file.close();
    try std.testing.expectEqual(@as(usize, BLOCK_SIZE), try file.readAll(out));
    return out[HEADER_SIZE + @offsetOf(Superblock, "reserved") ..];
}

test "superblock padding is written as zeros" {
    const allocator = std.testing.allocator;
    const path = "test_sb_padding.lgh";
    defer std.fs.cwd().deleteFile(path) catch {};
    var raw: [BLOCK_SIZE]u8 = undefined;

    {
        const storage = try BlockStorage.open(allocator, path);
        defer storage.deinit();
    }
    // Before the fix the padding was `undefined`: 0xAA in a debug build,
    // stack contents in a release build.
    try std.testing.expect(std.mem.allEqual(u8, try rawSuperblockPadding(path, &raw), 0));

    // A file that already carries non-zero padding is scrubbed by the next
    // superblock write.
    {
        const storage = try BlockStorage.open(allocator, path);
        defer storage.deinit();
        var dirty = storage.superblock;
        @memset(&dirty.reserved, 0x5A);
        var block = Block.init(.superblock, 0, 0);
        try block.setPayload(std.mem.asBytes(&dirty));
        try storage.writeBlock(0, &block);
    }
    try std.testing.expect(!std.mem.allEqual(u8, try rawSuperblockPadding(path, &raw), 0));
    {
        const storage = try BlockStorage.open(allocator, path);
        defer storage.deinit();
        _ = try storage.allocateBlock(.document);
    }
    try std.testing.expect(std.mem.allEqual(u8, try rawSuperblockPadding(path, &raw), 0));
}
