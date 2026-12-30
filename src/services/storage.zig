// Copyright (C) 2025  Ondřej Sabela
//
// SPDX-License-Identifier: LicenseRef-MITNC-1.1
// Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE
//
// This file is part of Deshader and is licensed under the
// MIT + No Capture License (MITNC-1.1). See LICENSE.md for details.

// zlinter-disable must-return-ref -- TODO disable per line

//! # Deshader virtual storage
//! All detected shaders are stored here with their tags or refs.
//! This isn't an ordinary filesystem structure because a shader can have more tags.
//! Also tags can point to shaders which already have a different tag,
//! so there is both M:N relationship between [Tag]-[Tag] and between [Tag]-[Stored].
//! This can lead to orphans, cycles or many other difficulties but this is not a real filesystem so we ignore the downsides for now.

const std = @import("std");

fn milliTimestamp() i64 {
    return std.Io.Clock.real.now(common.io).toMilliseconds();
}
const decls = @import("../declarations/shaders.zig");

const common = @import("common");
const log = common.log;

const String = []const u8;
const CString = [*:0]const u8;
const ZString = [:0]const u8;

const root_name: String = "";
const StorageModule = @This();

///
/// `Stored` type must be void or have these fields:
/// ```zig
///     pub const Ref = enum { _ }; // or `usize` or ...
///     tags: StringArrayHashMapUnmanaged(*Tag(Stored)) // will use this storage's allocator
///     stat: Stat
/// ```
/// When `Container != void`, `Container` must have an `parts` field, which must behave as `std.ArrayList(Stored)`.
/// `Nested` type is optional (can be void) and it is used for storing directories as the Stored objects (like in the case of programs)
/// Both the types must have property
/// ```zig
///     pub const Ref = enum { _ }; // or `usize` or ...
///     ref: Ref
/// ```
// zlinter-disable field_naming - the types are renamed inside the function
pub fn Storage(comptime config: struct { stored: type, nested: type, container: type }) type {
    // zlinter-disable declaration_naming - false positive
    const Stored = config.stored;
    const Nested = config.nested;
    const Container = config.container;
    // zlinter-enable declaration_naming
    // zlinter-enable field_naming
    return struct {
        /// References the instantiated storage struct type (`@This()`) for internal use.
        pub const Self = @This();
        /// Configuration options governing recursive traversal, physical file sync, metadata inclusion, and nested suffixes during listing.
        pub const ListOptions = struct {
            recursive: bool = false,
            physical: bool = false,
            meta: bool = false,
            nested_postfix: ?String = null,
        };
        /// Options controlling path creation behavior, such as whether to create missing directories,
        /// overwrite existing entries, or force directory creation.
        pub const MakePathOptions = struct {
            create_new: bool = false,
            overwrite: bool = false,
            create_as_dir: bool = false,
        };
        /// Compile-time boolean flag indicating whether the storage container holds multiple parted shader items per reference.
        pub const is_parted = Container != void;
        /// Type alias for a virtual directory containing `Stored` items.
        pub const StoredDir = Dir(Stored);
        /// Type alias for a tag pointing to a `Stored` item.
        pub const StoredTag = Tag(Stored);
        /// Stores a list of untagged shader parts
        pub const stored_or_container = if (is_parted) Container else Stored;
        /// Unmanaged hash map mapping shader/resource references (`Ref`) to their corresponding container or stored items.
        pub const RefMap = std.AutoHashMapUnmanaged(stored_or_container.Ref, *stored_or_container);
        // zlinter-disable-next-line declaration_naming - false positive
        /// Path and resource locator struct, specialized for either flat storage or nested resource hierarchies.
        pub const Locator = if (Nested == void) StorageModule.Locator(Stored) else StorageModule.Locator(Stored).Nesting(Nested);
        /// programs / source parts mapped by tag
        tagged_root: StoredDir,
        /// Maps `Ref` to programs / list of source parts corresponding to the same shader
        all: RefMap = .empty,
        allocator: std.mem.Allocator,
        pool: if (Stored == void) void else std.heap.MemoryPool(stored_or_container), // for storing all the Stored objects
        bus: common.EventDispatcher(StoredTag.Event, false),
        nested_bus: if (Nested != void) *common.EventDispatcher(Tag(Nested).Event, false) else void,

        /// Initializes the storage engine with the provided memory allocator and event dispatchers for nested tag notifications.
        pub fn init(alloc: std.mem.Allocator, nested_bus: if (Nested == void) void else *common.EventDispatcher(Tag(Nested).Event, false)) @This() {
            return @This(){
                .allocator = alloc,
                .bus = common.EventDispatcher(StoredTag.Event, false).init(alloc),
                .nested_bus = nested_bus,
                .tagged_root = StoredDir{
                    .allocator = alloc,
                    .name = root_name,
                    .parent = null,
                    .stat = Stat.now(),
                },
                .pool = if (Stored == void) {
                    // no pool needed when Stored is void
                } else std.heap.MemoryPool(stored_or_container).empty,
            };
        }

        const parted = struct {
            const AppendUntaggedResult = struct {
                container: *Container,
                stored: *Stored,
                index: usize,
                /// Is the container newly created
                new: bool,
            };

            /// Append to an existing parted []Stored with same ref or create a new Stored (parts list) with that ref.
            /// The returned result has `undefined` content.
            /// - `ref`: Reference key identifying the stored shader/parts.
            /// Errors:
            /// - `std.mem.Allocator.Error`: Returned when memory allocation for the pool entry or parts list fails.
            pub fn appendUntagged(self: *Self, ref: Stored.Ref) !AppendUntaggedResult {
                if (Stored == void) {
                    @compileError("This storage stores void");
                }
                const maybe_ptr = try self.all.getOrPut(self.allocator, ref);
                if (!maybe_ptr.found_existing) {
                    const new = try self.pool.create(self.allocator);
                    new.* = Container{
                        .allocator = self.allocator,
                    };
                    maybe_ptr.value_ptr.* = new;
                }
                // zlinter-disable-next-line no_unsafe_undefined - meant to be initialiazed by the caller
                try maybe_ptr.value_ptr.*.parts.append(self.allocator, undefined);
                const new_index = maybe_ptr.value_ptr.*.parts.items.len - 1;
                return AppendUntaggedResult{
                    .container = maybe_ptr.value_ptr.*,
                    .stored = &maybe_ptr.value_ptr.*.parts.items[new_index],
                    .index = new_index,
                    .new = !maybe_ptr.found_existing,
                };
            }
        };

        /// Appends an untagged shader part or container if parted storage is enabled.
        pub const append_untagged = if (is_parted) parted.appendUntagged;

        const not_nested = struct {
            /// Retrieves a list of zero-terminated path strings (`[]CString`) matching the specified locator and list options in
            /// a non-nested storage layout.
            /// - `allocator`: Allocator used for creating the resulting path strings and array.
            /// - `locator`: Locator structure addressing the target directory or resource.
            /// - `options`: List options governing recursive traversal, physical syncing, and metadata.
            /// Errors:
            /// - `std.mem.Allocator.Error`: Returned when allocating memory for path strings or list collections fails.
            /// - `Error`: Returned when directory traversal or path resolution fails.
            pub fn list(
                self: *const Self,
                allocator: std.mem.Allocator,
                locator: Self.Locator,
                options: ListOptions,
            ) ![]CString {
                return self.listLocator(allocator, locator, options);
            }
        };

        const nested = struct {
            /// Resolves and returns a pointer to the nested resource (`*Nested`) identified by the parent stored item name and the
            /// nested resource name.
            /// - `locator`: Name locator identifying the parent stored item.
            /// - `n`: Name locator identifying the nested resource.
            /// Errors:
            /// - `std.mem.Allocator.Error`: Returned when allocating memory during path resolution fails.
            /// - `Error.DirExists`: Returned if the resolved content is not a valid nested resource container.
            /// - `Error.TargetNotFound`: Returned if the parent stored target does not exist.
            /// - `Error.InvalidPath`: Returned if the path traversal or root lookup is invalid.
            pub fn getNestedByLocator(
                self: *Self,
                locator: StorageModule.Locator(Stored).Name,
                n: StorageModule.Locator(Nested).Name,
            ) (std.mem.Allocator.Error || Error)!*Nested {
                switch (try self.get_by_locator(locator, n)) {
                    .nested => |ne| return ne.nested orelse Error.DirExists,
                    else => return Error.DirExists,
                }
            }

            /// Resolves a directory, tag, or nested resource content union based on the provided locator names.
            /// - `locator`: Name locator identifying the parent stored item.
            /// - `n`: Optional name locator identifying the nested resource.
            /// Errors:
            /// - `std.mem.Allocator.Error`: Returned when allocating memory during path resolution fails.
            /// - `Error.TargetNotFound`: Returned if the requested untagged reference cannot be found in storage.
            /// - `Error.InvalidPath`: Returned if a root locator is passed where a nested resource is expected.
            pub fn getByLocator(
                self: *Self,
                locator: StorageModule.Locator(Stored).Name,
                n: ?StorageModule.Locator(Nested).Name,
            ) (std.mem.Allocator.Error || Error)!DirOrStored.Content {
                if (Stored == void) {
                    @compileError("This storage stores void");
                }
                switch (locator) {
                    .untagged => |combined| {
                        const var_or_list = self.all.get(combined.ref) orelse return Error.TargetNotFound;
                        const u = if (is_parted) &var_or_list.items[combined.part] else var_or_list;
                        if (n) |ne| if (ne.isRoot()) {
                            return Error.InvalidPath;
                        } else {
                            return try u.getNested(ne);
                        } else return DirOrStored.Content{
                            .nested = .{
                                .parent = var_or_list,
                            },
                        };
                    },
                    .tagged => |tagged| {
                        return (try self.makePathRecursive(tagged, .{})).content;
                    },
                }
            }

            /// Joins and returns the zero-terminated path string for the untagged virtual root directory.
            /// - `allocator`: Allocator used for allocating the joined path string.
            /// - `path`: Base path string to join with the untagged prefix.
            /// Errors:
            /// - `std.mem.Allocator.Error`: Returned when allocating memory for the joined path string fails.
            pub fn untaggedRoot(allocator: std.mem.Allocator, path: String) !CString {
                return try std.Io.Dir.path.joinZ(allocator, &.{ path, untagged_path[1..] ++ "/" });
            }

            /// Retrieves a list of zero-terminated path strings (`[]CString`) matching the specified locator and list options in
            /// a nested storage layout.
            /// - `allocator`: Allocator used for creating the resulting path strings and array.
            /// - `locator`: Locator structure addressing the target directory or resource.
            /// - `options`: List options governing recursive traversal, physical syncing, and metadata.
            /// Errors:
            /// - `std.mem.Allocator.Error`: Returned when allocating memory for path strings or list collections fails.
            /// - `Error`: Returned when directory traversal or path resolution fails.
            pub fn list(
                self: *const Self,
                allocator: std.mem.Allocator,
                locator: Self.Locator,
                options: ListOptions,
            ) ![]CString {
                return self.listLocator(allocator, locator, options);
            }
        };

        /// Conditional alias for `nested.getNestedByLocator` when nested storage is enabled.
        pub const get_nested_by_locator = if (Nested != void) nested.getNestedByLocator;
        /// Conditional alias for `nested.getByLocator` when nested storage is enabled.
        pub const get_by_locator = if (Nested != void) nested.getByLocator;
        /// Conditional alias for `nested.untaggedRoot` when nested storage is enabled.
        pub const untagged = if (Nested != void) nested.untaggedRoot;
        /// Conditional alias dispatching listing requests between non-nested and nested implementations.
        pub const list = if (Nested == void) not_nested.list else nested.list;

        fn getInnerType(t: type) type {
            var result = t;
            while (@as(?std.lang.Type.Pointer, switch (@typeInfo(result)) {
                .pointer => |ptr| ptr,
                else => null,
            })) |ptr| {
                result = ptr.child;
            }
            return result;
        }

        /// Deinitializes the storage engine, freeing all resources, events, maps, and stored items.
        /// - `args`: Extra arguments passed to the underlying `Stored.deinit` function.
        pub fn deinit(self: *@This(), args: anytype) void {
            self.bus.deinit();
            self.tagged_root.deinit();
            {
                var it = self.all.valueIterator();
                while (it.next()) |val_or_list| {
                    if (is_parted) {
                        for (val_or_list.*.parts.items) |*val| {
                            const deinit_fn = getInnerType(Stored).deinit;
                            const args_with_this = .{val} ++ args;
                            if (@typeInfo(@TypeOf(deinit_fn)).@"fn".return_type == void) {
                                @call(.auto, deinit_fn, args_with_this);
                            } else {
                                @call(.auto, deinit_fn, args_with_this) catch {};
                            }
                        }
                        val_or_list.*.deinit();
                    } else {
                        const deinit_fn = getInnerType(Stored).deinit;
                        const args_with_this = .{val_or_list.*} ++ args;
                        if (@typeInfo(@TypeOf(deinit_fn)).@"fn".return_type == void) {
                            @call(.auto, deinit_fn, args_with_this);
                        } else {
                            @call(.auto, deinit_fn, args_with_this) catch {};
                        }
                    }
                }
                self.all.deinit(self.allocator);
            }
            if (Stored != void) {
                self.pool.deinit(self.allocator);
            }
        }

        /// Lists existing tags and directories relative to the specified path.
        /// - `allocator`: Allocator used to construct result lists and path strings.
        /// - `path`: Virtual path from which to list contents.
        /// - `options`: Options governing recursion, physical directory merging, and metadata inclusion.
        /// Errors:
        /// - `std.mem.Allocator.Error`: Returned when memory allocation for stack or result arrays fails.
        /// - `Error.DirectoryNotFound`: Returned if listing is requested on a file resource instead of a directory.
        pub fn listDir(
            self: *const @This(),
            allocator: std.mem.Allocator,
            path: String,
            options: ListOptions,
        ) !std.ArrayList(CString) {
            log.debug("Listing path {s} recursive:{}", .{ path, options.recursive });

            // print tagged
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            var fix_allocator = std.heap.FixedBufferAllocator.init(&buffer);
            // growing and shrinking path prefix for current directory
            const fix_gpa = fix_allocator.allocator();
            var current_path: std.ArrayList(u8) = .empty;
            defer current_path.deinit(fix_gpa);

            const DirStackItem = struct {
                content: DirOrStored.Content,
                prev_len: usize, // parent directory path length
            };
            var stack = std.ArrayList(DirStackItem).empty;
            defer stack.deinit(allocator);

            // when no overwrite and create flags are set, we can safely assume that `self` won't be modified
            const root = try @constCast(self).makePathRecursive(path, .{ .create_as_dir = true });
            //DFS print of directory tree
            try stack.append(allocator, .{ .content = root.content, .prev_len = 0 });

            var result = std.ArrayList(CString).empty;
            errdefer result.deinit(allocator);
            while (stack.pop()) |current| {
                if (Nested != void and current.content == .nested) {
                    const n = current.content.nested;
                    if (n.nested) |_| {
                        return Error.DirectoryNotFound;
                    } else {
                        // list the untagged root
                        _ = try n.parent.listNested(allocator, current_path.items, options.nested_postfix, true, options.meta, &result);
                    }
                } else if (current.content == .dir) {
                    const dir = current.content.dir;
                    if (dir.name.len > 0) {
                        current_path.shrinkRetainingCapacity(current.prev_len);
                    }

                    if (stack.items.len > 1) {
                        try current_path.appendSlice(fix_gpa, dir.name); // add current directory, but not the requested root
                    }
                    try current_path.append(fix_gpa, '/');

                    var files = dir.files.iterator();
                    while (files.next()) |file| {
                        // List Stored files
                        try result.append(allocator, try std.mem.concatWithSentinel(
                            allocator,
                            u8,
                            &.{ current_path.items, file.value_ptr.name, if (Nested == void) "" else "/" },
                            0,
                        ));
                        if (options.meta and Nested == void) {
                            for (std.meta.tags(MetaFile)) |m| {
                                try result.append(allocator, try std.mem.concatWithSentinel(
                                    allocator,
                                    u8,
                                    &.{ current_path.items, file.value_ptr.name, ".", @tagName(m) },
                                    0,
                                ));
                            }
                        }
                        if (Nested != void and options.recursive) {
                            try stack.append(allocator, .{ .content = .{ .tag = file.value_ptr }, .prev_len = current_path.items.len });
                        }
                    }

                    var subdirs = dir.dirs.iterator();
                    while (subdirs.next()) |subdir| {
                        if (options.recursive) {
                            try stack.append(allocator, .{ .content = .{ .dir = subdir.value_ptr }, .prev_len = current_path.items.len });
                        } else {
                            // just print the directory
                            const entry = try allocator.printSentinel(
                                "{s}{s}/",
                                .{ current_path.items, subdir.key_ptr.* },
                                0,
                            );
                            try result.append(allocator, entry);
                        }
                    }

                    if (options.physical) {
                        try dir.listPhysical(allocator, &result, current_path.items, options.recursive);
                    }
                } else if (current.content == .tag) {
                    const tag = current.content.tag;
                    if (Nested == void) {
                        return Error.DirectoryNotFound;
                    }
                    try current_path.appendSlice(fix_gpa, tag.name);
                    try current_path.append(fix_gpa, '/');
                    const has_untagged = try tag.target.listNested(
                        allocator,
                        current_path.items,
                        options.nested_postfix,
                        if (options.recursive) null else false,
                        options.meta,
                        &result,
                    );
                    if (has_untagged) {
                        // add untagged root
                        try result.append(allocator, try nested.untaggedRoot(allocator, current_path.items));
                    }
                }
            }

            return result;
        }

        fn listLocator(
            self: *const Self,
            allocator: std.mem.Allocator,
            locator: Self.Locator,
            options: ListOptions,
        ) ![]CString {
            switch (locator.name) {
                .tagged => |path| {
                    if (Nested != void and !locator.nested.isRoot()) {
                        return Error.DirectoryNotFound;
                    }
                    var result = try self.listDir(
                        allocator,
                        if (Nested == void) path else locator.full_path,
                        options,
                    );
                    if (path.len == 0 or std.mem.eql(u8, path, "/")) {
                        // add the virtual /untagged/ directory
                        try result.append(allocator, try common.allocator.dupeSentinel(u8, StorageModule.untagged_path ++ "/", 0));
                    }
                    return try result.toOwnedSlice(allocator);
                },
                .untagged => |ref| {
                    return self.listUntagged(
                        allocator,
                        ref.ref,
                        options.meta,
                        options.nested_postfix,
                        if (Nested == void) false else locator.nested.isUntagged(),
                    );
                },
            }
        }

        fn isRoot(ref_or_root: Stored.Ref) bool {
            return (@hasField(Stored.Ref, "root") and ref_or_root == .root) or @backingInt(ref_or_root) == 0;
        }

        fn getRef(stored: *const Stored) Stored.Ref {
            if (@hasField(Stored, "ref")) {
                return stored.ref;
            }
            return stored.ref();
        }

        fn listUntaggedItem(
            allocator: std.mem.Allocator,
            result: *std.ArrayList(CString),
            item: *const Stored,
            index: usize,
            meta: bool,
        ) !void {
            const locator = StorageModule.Locator(Stored).PartRef{ .ref = getRef(item), .part = index };
            try result.append(allocator, try if (Nested == void) // Directories have trailing slash
                allocator.printSentinel("{}{s}", .{ locator, item.toExtension() }, 0)
            else
                allocator.printSentinel("{}/", .{locator}, 0));
            if (meta and Nested == void) {
                inline for (@typeInfo(MetaFile).@"enum".field_names) |m| {
                    try result.append(allocator, try allocator.printSentinel("{}{s}." ++ m, .{ locator, item.toExtension() }, 0));
                }
            }
        }

        /// If `ref_or_root == 0` this function lists all untagged objects.
        /// Otherwise it lists nested objects under this untagged resource.
        /// - `allocator`: Allocator used to create path strings and output slice.
        /// - `ref_or_root`: Reference key or root identifier for untagged items.
        /// - `meta`: Whether to include meta file variants.
        /// - `nested_postfix`: Optional postfix for nested items.
        /// - `nested_untagged`: Optional boolean indicating whether to list untagged nested items.
        /// Errors:
        /// - `std.mem.Allocator.Error`: Returned when memory allocation for strings or output array fails.
        /// - `Error.TargetNotFound`: Returned if the requested untagged reference does not exist.
        pub fn listUntagged(
            self: *const @This(),
            allocator: std.mem.Allocator,
            ref_or_root: Stored.Ref,
            meta: bool,
            nested_postfix: ?String,
            nested_untagged: ?bool,
        ) ![]CString {
            var result = try std.ArrayList(CString).initCapacity(allocator, self.all.count());
            if (isRoot(ref_or_root)) {
                var iter = self.all.iterator();
                while (iter.next()) |items| {
                    if (is_parted) {
                        for (items.value_ptr.*.parts.items, 0..) |*item, index| {
                            if (item.tag != null) { // skip tagged ones
                                continue;
                            }
                            try listUntaggedItem(allocator, &result, item, index, meta);
                        }
                    } else {
                        const item = items.value_ptr.*;
                        if (item.tag != null) { // skip tagged ones
                            continue;
                        }
                        try listUntaggedItem(allocator, &result, item, 0, meta);
                    }
                }
            } // 0 can be also a valid ref, so also list its sources

            if (Nested != void) { //Specialization
                const stored_parts = self.all.get(ref_or_root) orelse return if (isRoot(ref_or_root))
                    result.toOwnedSlice(allocator)
                else
                    Error.TargetNotFound;

                if (!is_parted or stored_parts.items.len > 0) {
                    const stored = if (is_parted) stored_parts.items[0] else stored_parts;
                    const has_untagged = try stored.listNested(
                        allocator,
                        "",
                        nested_postfix,
                        nested_untagged,
                        meta,
                        &result,
                    );
                    if (has_untagged and nested_untagged != null and !nested_untagged.?) {
                        try result.append(allocator, try nested.untaggedRoot(allocator, ""));
                    }
                }
            }

            return result.toOwnedSlice(allocator);
        }

        /// Renames a storage entry addressed by locator.
        /// - `locator`: Locator identifying the tag or untagged item to rename.
        /// - `to`: New name or path for the target resource.
        /// Errors:
        /// - `std.mem.Allocator.Error`: Returned when memory allocation fails during path operations.
        /// - `Error`: Returned when renaming or path creation fails.
        pub fn renameByLocator(self: *Self, locator: StorageModule.Locator(Stored).Name, to: String) !DirOrStored.Content {
            return switch (locator) {
                .tagged => |path| try self.renamePath(path, to),
                .untagged => |ref| .{ .tag = try self.assignTag(ref.ref, ref.part, to, .@"error") },
            };
        }

        fn protectedError(path: String) void {
            log.err("InvalidPath: Cannot rename {s}. It is protected.", .{path});
        }

        /// Rename a directory or a tagged file.
        /// - `from`: Current path of the directory or tagged file.
        /// - `to`: Target path to rename or move the item to.
        /// Errors:
        /// - `std.mem.Allocator.Error`: Returned when allocating memory for path duplication fails.
        /// - `Error.InvalidPath`: Returned if the rename operation violates path constraints (e.g. moving across non-base levels for nested items).
        /// - `Error.TagExists` / `Error.DirExists`: Returned if the destination target conflicts with existing nodes.
        pub fn renamePath(self: *Self, from: String, to: String) !DirOrStored.Content {
            const existing = try self.makePathRecursive(from, .{});
            std.debug.assert(existing.is_new == false);
            const target_dirname = std.Io.Dir.path.dirnamePosix(to);
            const target_basename = std.Io.Dir.path.basenamePosix(to);
            const rename_only_base = common.nullishEq(String, std.Io.Dir.path.dirnamePosix(from), target_dirname);
            if (Nested != void and existing.content == .nested) { // renaming a shader under program can be done only on basename basis
                if (rename_only_base) {
                    const n = existing.content.nested.nested orelse {
                        protectedError(from);
                        return Error.InvalidPath;
                    };
                    self.nested_bus.dispatchNoThrow(Tag(Nested).Event{ .action = .remove, .tag = n.tag.? });
                    try n.tag.?.rename(target_basename);
                    self.nested_bus.dispatchNoThrow(Tag(Nested).Event{ .action = .assign, .tag = n.tag.? });
                    return existing.content;
                } else {
                    return Error.InvalidPath;
                }
            } else switch (existing.content) {
                .tag => |tag| if (rename_only_base) {
                    const dir = tag.parent;
                    self.bus.dispatchNoThrow(StoredTag.Event{ .action = .remove, .tag = tag });
                    try tag.rename(target_basename);
                    const new_tag = dir.files.getPtr(target_basename).?;
                    self.bus.dispatchNoThrow(StoredTag.Event{ .action = .assign, .tag = new_tag });
                    return .{ .tag = tag };
                } else {
                    self.bus.dispatchNoThrow(StoredTag.Event{ .action = .remove, .tag = tag });
                    const f = tag.fetchRemove();
                    return .{ .tag = try self.assignTagTo(f, to, .overwrite) };
                },
                else => |dir| {
                    if (rename_only_base) {
                        try dir.dir.rename(target_basename);
                        return .{ .dir = dir.dir };
                    } else {
                        const from_parent = dir.dir.parent orelse &self.tagged_root;
                        const old: StoredDir.DirMap.KV = from_parent.dirs.fetchRemove(dir.dir.name).?;
                        self.allocator.free(old.value.name);

                        const target_parent = try self.makePathRecursive(target_dirname orelse "", .{ .create_new = true, .create_as_dir = true });
                        const target_dupe = try self.allocator.dupe(u8, target_basename);
                        const new = try target_parent.content.dir.dirs.getOrPut(self.allocator, target_dupe);
                        new.value_ptr.* = old.value;
                        new.value_ptr.name = target_dupe;
                        return .{ .dir = new.value_ptr };
                    }
                },
            }
        }

        /// Assigns a tag to an existing untagged content item specified by reference and index.
        /// - `ref`: Reference key of the untagged content.
        /// - `index`: Part index (if parted storage).
        /// - `path`: Target virtual path for the tag.
        /// - `if_exists`: Behavior strategy if the tag path already exists.
        /// Errors:
        /// - `std.mem.Allocator.Error`: Returned when allocating memory during path creation or tagging.
        /// - `Error.TargetNotFound`: Returned if the untagged reference does not exist in storage.
        /// - `Error.TagExists`: Returned if a tag already exists at the path and `if_exists` is `.error`.
        /// - `Error.DirExists`: Returned if the path points to a directory.
        pub fn assignTag(
            self: *@This(),
            ref: Stored.Ref,
            index: usize,
            path: String,
            if_exists: decls.ExistsBehavior,
        ) (Error || std.mem.Allocator.Error)!*StoredTag {
            // check for all
            if (self.all.get(ref)) |ptr| {
                return self.assignTagTo(if (is_parted) &ptr.parts.items[index] else ptr, path, if_exists);
            } else {
                log.err("Tried to put tag {s} to {x} but the pointer has no untagged content", .{ path, ref });
                return Error.TargetNotFound;
            }
        }

        /// Assigns a tag directly to a stored item reference.
        /// - `stored`: Pointer to the stored item.
        /// - `path`: Target virtual path for the tag.
        /// - `if_exists`: Behavior strategy if the tag path already exists.
        /// Errors:
        /// - `std.mem.Allocator.Error`: Returned when allocating memory during path creation or backlink storage.
        /// - `Error.TagExists`: Returned if a tag already exists at the path and `if_exists` is `.error`.
        /// - `Error.DirExists`: Returned if the target path points to an existing directory.
        pub fn assignTagTo(
            self: *@This(),
            stored: *Stored,
            path: String,
            if_exists: decls.ExistsBehavior,
        ) (Error || std.mem.Allocator.Error)!*StoredTag {
            if (if_exists == .@"error") if (stored.tag) |tag| {
                log.err("Tried to put tag {s} to {x} but the pointer has already tag {}", .{ path, getRef(stored), tag });
                return Error.TagExists;
            };

            var target = try self.makePathRecursive(path, .{ .create_new = true, .overwrite = if_exists != .@"error" });

            if (target.content == .dir) {
                log.err("Tried to put tag {s} to {x} but the path is a directory", .{ path, getRef(stored) });
                return Error.DirExists;
            }
            if (Stored != void) {
                // assign "reverse pointer" (from the content to the tag)
                target.content.tag.target = stored;
                if (stored.tag == null or if_exists == .overwrite) {
                    stored.tag = target.content.tag;
                    self.bus.dispatchNoThrow(StoredTag.Event{ .action = .assign, .tag = target.content.tag });
                } else if (if_exists == .link) {
                    try target.content.tag.backlinks.append(self.allocator, target.content.tag);
                    // TODO: also dispatch event here?
                } else unreachable; // error should be already thrown at self.makePathRecursive
            }
            return target.content.tag;
        }

        /// Creates a virtual directory at the specified path.
        /// - `path`: Virtual path of the directory to create.
        /// Errors:
        /// - `std.mem.Allocator.Error`: Returned when allocating memory for directory nodes or paths.
        /// - `Error`: Returned if path creation fails or encounters conflicts.
        pub fn mkdir(self: *@This(), path: String) !*Dir(Stored) {
            return (try self.makePathRecursive(path, .{ .create_new = true, .create_as_dir = true })).content.dir;
        }

        /// Returns the pointer to the created untagged resource, with UNDEFINED content
        // zlinter-disable-next-line declaration_naming - false positive
        pub const createUntagged = if (is_parted) struct {
            fn c(self: *Self, ref: Stored.Ref, count: usize) !*Container {
                return try self.createUntaggedImpl(ref, count);
            }
        }.c else struct {
            fn c(self: *Self, ref: Stored.Ref) !*Stored {
                return try self.createUntaggedImpl(ref, 1);
            }
        }.c;

        /// Returns the pointer to the created untagged resource, with UNDEFINED content
        fn createUntaggedImpl(self: *@This(), ref: Stored.Ref, count: usize) !*stored_or_container {
            if (Stored == void) {
                @compileError("This storage stores void");
            }
            const maybe_ptr = try self.all.getOrPut(self.allocator, ref);
            if (!maybe_ptr.found_existing) {
                const new = try self.pool.create(self.allocator);
                if (is_parted) {
                    new.* = Container{
                        .allocator = self.allocator,
                    };
                }
                maybe_ptr.value_ptr.* = new;
            }
            if (is_parted) {
                // zlinter-disable-next-line no_unsafe_undefined - should be handled by the caller
                try maybe_ptr.value_ptr.*.parts.appendNTimes(self.allocator, undefined, count);
                return maybe_ptr.value_ptr.*;
            } else return maybe_ptr.value_ptr.*;
        }

        /// `recursive` => if the path points to a directory, remove the contents recursively.
        /// Does not erase tag content from the untagged StorageModule.
        pub fn untag(self: *Self, path: String, recursive: bool) (std.mem.Allocator.Error || Error)!void {
            const ptr = try self.makePathRecursive(path, .{}); // also checks for existence
            if (Nested != void and ptr.content == .nested) {
                (ptr.content.nested.nested orelse {
                    protectedError(path);
                    return Error.InvalidPath;
                }).tag.?.remove();
            } else switch (ptr.content) {
                .dir => |content_dir| {
                    if (!recursive) {
                        return Error.DirExists;
                    }
                    var subdirs = content_dir.dirs.iterator();
                    while (subdirs.next()) |subdir| {
                        // remove content of subdirs
                        try untag(self, subdir.key_ptr.*, true);

                        // remove self
                        content_dir.deinit(); // removes subdirs and files references
                        // TODO convert to tail-recursion
                        if (content_dir.parent) |parent| {
                            std.debug.assert(parent.dirs.remove(content_dir.name));
                        }
                    }
                },
                else => |content_tag| { // a single file
                    self.bus.dispatchNoThrow(StoredTag.Event{ .action = .remove, .tag = content_tag.tag });
                    content_tag.tag.remove();
                },
            }
        }

        /// Remove a `Stored` from both tagged and untagged StorageModule.
        /// Use `untag` to remove only a record in the tagged StorageModule.
        pub fn remove(self: *@This(), ref: Stored.Ref) !void {
            // remove the content
            const removed_maybe = self.all.fetchRemove(ref);
            if (removed_maybe) |removed| {
                if (is_parted) {
                    for (removed.value.parts.items) |item| {
                        // Remove all which pointed to this file
                        if (item.tag) |t| for (t.backlinks.items) |tag| {
                            tag.remove();
                        };
                    }
                } else {
                    if (removed.value.tag) |t| {
                        self.bus.dispatchNoThrow(StoredTag.Event{ .action = .remove, .tag = t });
                        t.remove();
                    }
                }
            } else {
                return Error.TargetNotFound;
            }
        }

        /// Remove only from tagged, kepp in untagged
        pub fn untagIndex(self: *@This(), ref: Stored.Ref, index: usize) !void {
            const contents_maybe = self.all.get(ref);
            if (contents_maybe) |contents| {
                if (if (is_parted) contents.items[index].tag else contents.tag) |tag| {
                    self.bus.dispatchNoThrow(StoredTag.Event{ .action = .remove, .tag = tag });
                    tag.remove();
                } else {
                    return Error.NotTagged;
                }
            } else {
                return Error.TargetNotFound;
            }
        }

        /// Remove only from tagged, kepp in untagged
        pub fn untagAll(self: *@This(), ref: Stored.Ref) !void {
            const contents_maybe = self.all.get(ref);
            if (contents_maybe) |contents| {
                for (contents.parts.items) |item| {
                    if (item.tag) |tag| {
                        self.bus.dispatchNoThrow(StoredTag.Event{ .action = .remove, .tag = tag });
                        tag.remove();
                    } else {
                        return Error.NotTagged;
                    }
                }
            } else {
                return Error.TargetNotFound;
            }
        }

        pub fn stat(self: *@This(), locator: StorageModule.Locator(Stored).Name) !StatPayload {
            if (Stored == void) {
                @compileError("Stat is not possible for void Storages");
            }
            switch (locator) {
                .untagged => |combined| {
                    const ptr = self.all.get(combined.ref) orelse return Error.TargetNotFound;
                    const s = ptr.parts.items[combined.part].stat;
                    return StatPayload{
                        .type = @backingInt(FileType.file),
                        .accessed = s.accessed,
                        .created = s.created,
                        .modified = s.modified,
                        .size = if (ptr.parts.items[combined.part].getSource()) |sr| sr.len else 0,
                    };
                },
                .tagged => |path| {
                    const ptr = try self.makePathRecursive(path, .{});
                    if (ptr.content == .dir) {
                        const dir = ptr.content.dir;
                        return StatPayload{
                            .type = @backingInt(FileType.directory),
                            .accessed = dir.stat.accessed,
                            .created = dir.stat.created,
                            .modified = dir.stat.modified,
                            .size = 0,
                        };
                    } else if (Nested == void) {
                        const s = ptr.content.tag.target.stat;
                        return StatPayload{
                            .type = //TODO symlinks
                            @backingInt(FileType.file),
                            .accessed = s.accessed,
                            .created = s.created,
                            .modified = s.modified,
                            .size = if (ptr.content.tag.target.getSource()) |sr| sr.len else 0,
                        };
                    } else if (ptr.content == .nested) {
                        if (ptr.content.nested.nested) |n| {
                            return StatPayload{
                                .type = @backingInt(FileType.file),
                                .accessed = n.stat.accessed,
                                .created = n.stat.created,
                                .modified = n.stat.modified,
                                .size = if (n.getSource()) |s| s.len else 0,
                            };
                        } else {
                            const now = Stat.now();
                            return StatPayload{
                                .type = @backingInt(FileType.directory),
                                .accessed = now.accessed,
                                .created = now.created,
                                .modified = now.modified,
                                .size = 0,
                            };
                        }
                    }
                },
            }
        }

        pub const DirOrStored = struct {
            pub const Content = if (Nested != void) union(enum) {
                dir: *Dir(Stored),
                nested: struct {
                    parent: *const Stored,
                    /// `null` => Nested untagged root
                    nested: ?*Nested = null,
                    part: usize = 0,
                },
                tag: *Tag(Stored),
            } else union(enum) {
                dir: *Dir(Stored),
                tag: *Tag(Stored),
            };
            is_new: bool,
            content: Content,
        };

        pub fn getStoredByLocator(self: *@This(), locator: StorageModule.Locator(Stored).Name) !*Stored {
            return switch (locator) {
                .tagged => |path| try self.getStoredByPath(path),
                .untagged => |combined| if (is_parted) if (self.all.get(combined.ref)) |s|
                    &s.parts.items[combined.part]
                else
                    Error.TargetNotFound else if (self.all.getPtr(combined.ref)) |s| s else Error.TargetNotFound,
            };
        }

        // Return a tagged Stored
        // TODO not create paths when only reading
        pub fn getStoredByPath(self: *@This(), path: String) !*Stored {
            if (Stored == void) {
                @compileError("This storage stores void");
            }
            const ptr = try self.makePathRecursive(path, .{});
            switch (ptr.content) {
                .tag => |tag| return tag.target,
                else => return Error.DirExists,
            }
        }

        /// Resolves `path` and returns it.
        /// Errors
        /// - `Error.TagExists` when the path points to a file
        pub fn getDirByPath(self: *@This(), path: String) !*Dir(Stored) {
            const ptr = try self.makePathRecursive(path, .{});
            switch (ptr.content) {
                .dir => |dir| return dir,
                else => return Error.TagExists,
            }
        }

        pub fn removeDir(self: *@This(), path: String) !void {
            // TODO really needed to create the path?
            const ptr = try self.makePathRecursive(path, .{});
            if (ptr.content == .dir) {
                ptr.content.dir.deinit();
            } else {
                return Error.TagExists;
            }
        }

        /// Gets an existing tag or directory, throws error if it doesn't exist, or
        /// - `create_new` => if the path pointer does not exist, create it (recursively).
        /// - `create_as_dir` switches between creating a pointer for new Tag(payload) or Dir(payload)
        /// - `overwrite` => return the path pointer even if it already exists and create_new is true (this means the function should always succeed).
        /// Caller should assign pointer from the content to the tag when the tag path pointer is created or changed.
        /// Makes this kind of a universal function.
        pub fn makePathRecursive(
            self: *@This(),
            path: String,
            options: MakePathOptions,
        ) (std.mem.Allocator.Error || Error)!DirOrStored {
            const create_new = options.create_new;
            const overwrite = options.overwrite;
            const create_as_dir = options.create_as_dir;
            var path_iterator = std.mem.splitScalar(u8, if (path.len > 0 and path[0] == '/') path[1..] else path, '/');
            var root: String = "";
            var current_dir_entry: Dir(Stored).DirMap.Entry = .{ .value_ptr = &self.tagged_root, .key_ptr = &root };

            while (path_iterator.next()) |path_part| {
                // traverse directories
                if (current_dir_entry.value_ptr.dirs.getEntry(path_part)) |found| {
                    current_dir_entry = .{ .value_ptr = found.value_ptr, .key_ptr = found.key_ptr };
                } else {
                    if (path_iterator.peek()) |next_path_part| { // there is another path part (nested directory or file) pending
                        if (Nested != void) {
                            return self.makePathEntry(
                                .{ .dir = current_dir_entry.value_ptr, .subpath = next_path_part },
                                path_part,
                                .{ .create = create_new, .overwrite = overwrite, .create_as_dir = create_as_dir },
                            );
                        } else if (create_new) { // create recursive directory structure
                            log.debug(
                                "Recursively creating directory {s} in /{s}",
                                .{ path_part, path_iterator.buffer[0 .. (path_iterator.index orelse (path_part.len + 1)) - path_part.len - 1] },
                            );
                            const new_dir = try StoredDir.createIn(self.allocator, current_dir_entry.value_ptr, path_part);
                            current_dir_entry = .{ .value_ptr = new_dir, .key_ptr = &new_dir.name };
                        } else {
                            return error.DirectoryNotFound;
                        }
                    } else {
                        return self.makePathEntry(
                            if (Nested != void) .{ .dir = current_dir_entry.value_ptr, .subpath = "" } else current_dir_entry.value_ptr,
                            path_part,
                            .{ .create = create_new, .overwrite = overwrite, .create_as_dir = create_as_dir },
                        );
                    }
                }
            }

            // at this point we have found a directory but not a file
            return .{
                .is_new = false,
                .content = .{ .dir = current_dir_entry.value_ptr },
            };
        }

        /// Tag's `target` will be `undefined` if new
        fn makePathEntry(
            self: *@This(),
            in_dir: if (Nested != void) struct { dir: *Dir(Stored), subpath: String } else *Dir(Stored),
            name: String,
            options: struct { create: bool, overwrite: bool, create_as_dir: bool },
        ) (std.mem.Allocator.Error || Error)!DirOrStored {
            const create = options.create;
            const overwrite = options.overwrite;
            const create_as_dir = options.create_as_dir;
            const dir = if (Nested != void) in_dir.dir else in_dir;
            if (name.len == 0 and (Nested == void or in_dir.subpath.len == 0)) { //root
                return .{
                    .is_new = false,
                    .content = .{ .dir = dir },
                };
            }
            // traverse files
            if (dir.files.getEntry(name)) |existing_file| {
                if (Nested != void and in_dir.subpath.len > 0) {
                    existing_file.value_ptr.target.touch();
                    const nested_locator = try StorageModule.Locator(Nested).parse(in_dir.subpath);
                    return .{ .content = if (nested_locator.file()) |n|
                        try existing_file.value_ptr.target.getNested(n.name)
                    else
                        .{ .nested = .{ .parent = existing_file.value_ptr.target } }, .is_new = false };
                } else {
                    dir.touch();
                }
                if (Nested == void or in_dir.subpath.len == 0) {
                    if (overwrite) {
                        if (create_as_dir) {
                            return Error.TagExists;
                        }

                        // Remove old / overwrite
                        const old_content = existing_file.value_ptr.target;
                        old_content.dirty();
                        log.debug("Overwriting tag {s} from with {s}", .{ existing_file.value_ptr.name, name });
                        // remove existing tag
                        existing_file.value_ptr.remove();
                        // overwrite tag and content
                        // filter out the path separator
                        const first_sep = if (std.mem.findScalar(u8, name, std.Io.Dir.path.sep_posix)) |s| s + 1 else 0;
                        const last_sep = if (std.mem.findScalarLast(u8, name, std.Io.Dir.path.sep_posix)) |s| s - 1 else name.len;
                        const name_dupe = try self.allocator.dupe(u8, name[first_sep..last_sep]);
                        const new_file = try dir.files.getOrPut(dir.allocator, name_dupe);
                        std.debug.assert(new_file.found_existing == false);
                        new_file.value_ptr.* = StoredTag{
                            .name = name_dupe,
                            .parent = dir,
                            .target = if (Stored == void) {
                                // void Stored has no target
                            } else old_content,
                        };
                    } else if (create) {
                        return Error.TagExists;
                    }
                    return .{
                        .is_new = false,
                        .content = .{ .tag = existing_file.value_ptr },
                    };
                }
                // now _contains_folders is true and (in_dir.subpath.len == 0 or no targets found)
                return Error.TargetNotFound;
            } else {
                // target does not exist as file. Maybe it exists as directory
                if (create) {
                    if (create_as_dir) {
                        if (dir.dirs.getEntry(name)) |existing_dir| {
                            if (!overwrite) {
                                return Error.DirExists;
                            }

                            existing_dir.value_ptr.dirty();
                            return .{
                                .is_new = false,
                                .content = .{ .dir = existing_dir.value_ptr },
                            };
                        } else {
                            // create NEW directory
                            log.debug("Making new tag dir {s}", .{name});
                            return .{
                                .is_new = true,
                                .content = .{ .dir = try StoredDir.createIn(self.allocator, dir, name) },
                            };
                        }
                    }

                    log.debug("Making new tag file {s}", .{name});
                    const name_dupe = try self.allocator.dupe(u8, name);
                    const new_file = try dir.files.getOrPut(dir.allocator, name_dupe);
                    std.debug.assert(new_file.found_existing == false);
                    dir.touch();
                    new_file.value_ptr.* = StoredTag{
                        .name = name_dupe,
                        .parent = dir,
                        // zlinter-disable-next-line no_unsafe_undefined - meant to be initialiazed by the caller
                        .target = if (Stored == void) {
                            // void Stored has no target
                        } else undefined,
                    };
                    // the caller should assign reverse pointer to the tag
                    return .{
                        .is_new = true,
                        .content = .{ .tag = new_file.value_ptr },
                    };
                } else {
                    log.debug("Path {s} not found", .{name});
                    return Error.DirectoryNotFound;
                }
            }
        }
    };
}

pub const Error = std.fmt.ParseIntError ||
    error{ NotUntagged, NotTagged, TagExists, DirExists, AlreadyTagged, DirectoryNotFound, TargetNotFound, InvalidPath };
pub const FileType = enum(usize) {
    unknown = 0,
    file = 1,
    directory = 2,
    symbolic_link = 64,
};

fn StatMixin(StatT: type) type {
    return struct {
        pub fn touch(mixin: *@This()) void {
            const self: *StatT = @alignCast(@fieldParentPtr("stat", mixin));
            self.accessed = milliTimestamp();
        }

        pub fn dirty(mixin: *@This()) void {
            const self: *StatT = @alignCast(@fieldParentPtr("stat", mixin));
            const time = milliTimestamp();
            if (self.created == 0) {
                self.created = time;
            }
            self.accessed = time;
            self.modified = time;
        }
    };
}

pub const Stat = struct {
    accessed: i64,
    created: i64,
    modified: i64,

    stat: StatMixin(@This()) = .{},

    pub fn now() @This() {
        const time = milliTimestamp();
        return @This(){ .accessed = time, .created = time, .modified = time };
    }
    pub fn toPayload(self: @This(), @"type": FileType, size: usize) !StatPayload {
        return StatPayload{
            .type = @backingInt(@"type"),
            .accessed = self.accessed,
            .created = self.created,
            .modified = self.modified,
            .size = size,
        };
    }

    pub fn newer(virtual: Stat, physical: anytype) Stat {
        return Stat{
            .accessed = @max(virtual.accessed, @divTrunc(physical.atime, 1000)),
            .created = @max(virtual.created, @divTrunc(physical.ctime, 1000)),
            .modified = @max(virtual.modified, @divTrunc(physical.mtime, 1000)),
        };
    }
};

pub const Permissions = enum(u8) {
    read_write = 0,
    read_only = 1,

    pub fn jsonStringify(self: @This(), jw: anytype) !void {
        // write as number
        try jw.write(@backingInt(self));
    }
};

/// VSCode Filesystem Provider compatible payload
pub const StatPayload = struct {
    type: usize,
    accessed: i64,
    created: i64,
    modified: i64,
    size: usize,
    permissions: Permissions = .read_write,

    stat: StatMixin(@This()) = .{},

    pub const empty_readonly = @This(){
        .type = @backingInt(FileType.unknown),
        .accessed = 0,
        .created = 0,
        .modified = 0,
        .size = 0,
        .permissions = .read_only,
    };

    pub fn fromPhysical(physical: anytype, file_type: FileType) @This() {
        // Zig 0.17.1 std bug: the Windows `Permissions.readOnly()` references the
        // `windows.FILE_ATTRIBUTE_READONLY` constant that was removed from std.
        // Use the new `FILE.ATTRIBUTE` bitfield instead.
        const read_only = if (@hasDecl(@TypeOf(physical.permissions), "toAttributes"))
            @as(std.os.windows.FILE.ATTRIBUTE, @bitCast(@backingInt(physical.permissions))).READONLY
        else
            physical.permissions.readOnly();
        return StatPayload{
            .accessed = if (physical.atime) |t| t.toMicroseconds() else 0,
            .modified = physical.mtime.toMicroseconds(),
            .created = physical.ctime.toMicroseconds(),
            .permissions = if (read_only) Permissions.read_only else Permissions.read_write,
            .type = @backingInt(file_type),
            .size = @intCast(physical.size),
        };
    }
};

pub fn Dir(Taggable: type) type {
    return struct {
        const DirMap = std.StringHashMapUnmanaged(Dir(Taggable));
        const FileMap = std.StringHashMapUnmanaged(Tag(Taggable));
        allocator: std.mem.Allocator,
        dirs: DirMap = .empty,
        files: FileMap = .empty,
        /// owned by the Dir
        name: String,
        stat: Stat,
        /// `null` for `tagged_root`. Should be set otherwise.
        parent: ?*@This(),
        /// is owned by services/shaders module
        physical: ?String = null,

        fn createIn(allocator: std.mem.Allocator, parent: *@This(), name: String) !*@This() {
            const name_dupe = try allocator.dupe(u8, name);
            const result = try parent.dirs.getOrPut(parent.allocator, name_dupe);
            parent.stat.stat.touch();
            result.value_ptr.* = @This(){
                .allocator = allocator,
                .name = name_dupe,
                .parent = parent,
                .stat = Stat.now(),
            };
            return result.value_ptr;
        }

        fn deinit(self: *@This()) void {
            var it = self.dirs.valueIterator();
            while (it.next()) |dir| {
                dir.deinit();
            }
            self.dirs.deinit(self.allocator);

            var it_f = self.files.valueIterator();
            while (it_f.next()) |file| {
                file.deinit();
            }
            self.files.deinit(self.allocator);
            self.allocator.free(self.name);
        }

        pub fn listPhysical(
            self: *@This(),
            allocator: std.mem.Allocator,
            result: *std.ArrayList(CString),
            subpath: String,
            recursive: bool,
        ) !void {
            if (Taggable != void) {
                self.stat.accessed = milliTimestamp();
            }

            const io = common.io;
            var already = std.StringHashMapUnmanaged(void).empty;
            defer already.deinit(allocator);

            if (self.physical) |path| {
                var physical_dir = try std.Io.Dir.openDirAbsolute(io, path, .{});
                defer physical_dir.close(io);
                const dir = try physical_dir.openDir(io, subpath, .{});
                var stack = try std.ArrayList(std.Io.Dir).initCapacity(allocator, 2);
                defer stack.deinit(allocator);
                var current_path = std.ArrayList(u8).empty;
                defer current_path.deinit(allocator);

                stack.appendAssumeCapacity(dir);
                while (stack.pop()) |current| {
                    defer @constCast(&current).close(io);
                    var current_it = current.iterate();
                    while (try current_it.next(io)) |dir_entry| {
                        const item_path: ?ZString = blk: {
                            switch (dir_entry.kind) {
                                .directory => {
                                    if (recursive) {
                                        try stack.append(allocator, try current.openDir(io, dir_entry.name, .{}));
                                    }
                                    break :blk try std.mem.concatWithSentinel(allocator, u8, &.{ current_path.items, "/", dir_entry.name, "/" }, 0);
                                },
                                .file, .sym_link, .named_pipe, .character_device, .block_device, .unknown => {
                                    break :blk try std.mem.concatWithSentinel(allocator, u8, &.{ current_path.items, "/", dir_entry.name }, 0);
                                },
                                else => break :blk null,
                            }
                        };
                        if (item_path) |p| {
                            const has = try already.getOrPut(allocator, p);
                            if (has.found_existing) {
                                continue;
                            }
                            try result.append(allocator, p.ptr);
                        }
                    }
                }
            }
        }

        pub fn format(self: @This(), comptime _: []const u8, _: std.fmt.FormatOptions, writer: anytype) !void {
            if (self.parent) |parent| {
                try writer.print("{}/", .{parent});
            }
            try writer.writeAll(self.name);
        }

        pub fn rename(self: *@This(), new_name: String) !void {
            if (self.parent) |p| {
                const new_name_dupe = try p.allocator.dupe(u8, new_name);
                const old_ptr = p.dirs.getKeyPtr(self.name).?;
                const result = try p.dirs.getOrPut(p.allocator, new_name_dupe);
                self.allocator.free(self.name);
                result.value_ptr.* = self.*;
                result.value_ptr.name = new_name_dupe;
                // TODO: all refs freed?
                p.dirs.removeByPtr(old_ptr);
            } else {
                return error.InvalidPath; // root cannot be renamed (root is the only dir without parent)
            }
        }

        pub fn touch(self: *@This()) void {
            self.stat.stat.touch();
            if (self.parent) |p| p.touch();
        }

        pub fn dirty(self: *@This()) void {
            self.stat.stat.dirty();
            if (self.parent) |p| p.dirty();
        }
    };
}

pub fn Tag(Taggable: type) type {
    return struct {
        /// Owned by the tag.
        /// Name cannot contain '/' and '>'.
        name: String,
        parent: *Dir(Taggable),
        target: if (Taggable == void) void else *Taggable,
        /// Reverse symlinks (other paths that point to this path).
        /// This is used to remove all references to a file when it is removed.
        ///
        /// Owned by the tag.
        backlinks: std.ArrayList(*Tag(Taggable)) = .empty,

        /// Fired when an action is performed on the tag
        pub const Event = struct {
            action: Action,
            tag: *Tag(Taggable),
        };

        pub fn deinit(self: *@This()) void {
            const parent = self.parent;
            const name = self.name;
            self.backlinks.deinit(parent.allocator);
            std.debug.assert(parent.files.remove(name));
            parent.allocator.free(name);
        }

        pub fn fullPathAlloc(self: *@This(), allocator: std.mem.Allocator, comptime sentinel: bool) !if (sentinel) [:0]const u8 else String {
            if (Taggable != void) {
                self.target.*.stat.accessed = milliTimestamp();
            }
            var path_stack = std.ArrayList(u8).empty;
            errdefer path_stack.deinit(allocator);
            var dir_stack = std.ArrayList(String).empty;
            defer dir_stack.deinit(allocator);
            var root: ?*Dir(Taggable) = self.parent;
            while (root != null) {
                try dir_stack.append(allocator, root.?.name);
                root = root.?.parent;
            }
            for (0..dir_stack.items.len) |i| {
                try path_stack.appendSlice(allocator, dir_stack.items[dir_stack.items.len - i - 1]);
                try path_stack.append(allocator, '/');
            }
            try path_stack.appendSlice(allocator, self.name);
            if (sentinel) {
                try path_stack.append(allocator, 0);
            }
            return if (sentinel) try path_stack.toOwnedSliceSentinel(allocator, 0) else try path_stack.toOwnedSlice(allocator);
        }

        pub fn format(self: @This(), comptime _: []const u8, _: std.fmt.FormatOptions, writer: anytype) !void {
            if (Taggable != void) {
                self.stat.accessed = milliTimestamp();
            }

            try writer.print("{}/", .{self.parent});
            try writer.writeAll(self.name);
        }

        /// Remove a record from the tagged storage
        pub fn remove(self: *@This()) void {
            self.removeAllThatBacklinks();
            self.deinit();
        }

        pub fn fetchRemove(self: *@This()) *Taggable {
            self.removeAllThatBacklinks();
            self.backlinks.deinit(self.parent.allocator);
            if (self.parent.files.fetchRemove(self.name)) |removed| {
                return removed.value.target;
            } else unreachable;
        }

        fn removeAllThatBacklinks(self: *@This()) void {
            for (self.backlinks.items) |tag| {
                tag.remove();
            }
        }

        pub fn rename(self: *@This(), new_name: String) !void {
            const new_name_dupe = try self.parent.allocator.dupe(u8, new_name);
            const old_name = self.name;
            const result = try self.parent.files.getOrPut(self.parent.allocator, new_name_dupe);
            result.value_ptr.* = self.*;
            result.value_ptr.name = new_name_dupe;

            self.removeAllThatBacklinks(); // TODO: want to keep the backlinks?
            std.debug.assert(self.parent.files.remove(self.name));
            result.value_ptr.parent.allocator.free(old_name);
        }
    };
}

pub const untagged_path = "/untagged";
/// Flags for locating shader file's metadata
pub const MetaFile = enum {
    /// Locates supported features for this shader source
    capabilities,
    /// Locates the instrumentation and compile diagnostics
    diagnostics,
    /// Locates the instrumented version of the file
    instrumented,
};
/// `T` must have a `Ref` declaration
pub fn Locator(T: type) type {
    return struct {
        meta: ?MetaFile = null,
        name: Name,

        pub const Name = union(enum) {
            /// If zero length, it means tagged root
            tagged: String,
            untagged: PartRef,

            pub const untagged_root = Name{ .untagged = PartRef.root };
            pub const tagged_root = Name{ .tagged = "" };

            pub fn isRoot(self: @This()) bool {
                switch (self) {
                    .tagged => |s| {
                        return s.len == 0 or s[0] == '/';
                    },
                    .untagged => |ref| {
                        return ref.isRoot();
                    },
                }
            }

            pub fn isUntaggedRoot(self: @This()) bool {
                switch (self) {
                    .untagged => |ref| {
                        return ref.isRoot();
                    },
                    else => {},
                }
                return false;
            }

            /// Returns `null` if the `Name` represents a (un)tagged root instead of a file
            pub fn file(name: @This()) ?@This() {
                return if (name.isRoot()) null else name;
            }

            /// `combined` is a path under /untagged
            pub fn parseUntagged(path: String) !Name {
                var combined = path;
                if (path.len > 0 and path[0] == '/') {
                    // remove leading slash
                    combined = path[1..];
                }
                if (combined.len == 0) {
                    return Name{ .untagged = PartRef.root };
                }
                return Name{ .untagged = try PartRef.parse(combined) };
            }

            pub fn parse(path: String) !Name {
                if (std.mem.startsWith(u8, path, untagged_path)) {
                    if (path.len == untagged_path.len or (path[untagged_path.len] == '/' and path.len == untagged_path.len + 1)) {
                        return Name{ .untagged = PartRef.root };
                    }
                    const last_dot = std.mem.findScalarLast(u8, path, '.') orelse path.len;
                    return try Name.parseUntagged(path[untagged_path.len + 1 .. last_dot]);
                } else {
                    return Name{ .tagged = path };
                }
            }

            pub fn taggedOrNull(self: @This()) ?String {
                return switch (self) {
                    .tagged => |name| name,
                    else => null,
                };
            }

            pub fn toTagged(self: @This(), name: String) !@This() {
                return switch (self) {
                    .tagged => Error.AlreadyTagged,
                    .untagged => {
                        return @This(){
                            .tagged = name,
                        };
                    },
                };
            }

            pub fn untaggedOrNull(self: @This()) ?PartRef {
                return switch (self) {
                    .tagged => null,
                    .untagged => |u| u,
                };
            }

            pub fn format(self: @This(), comptime _: []const u8, _: std.fmt.FormatOptions, writer: anytype) !void {
                switch (self) {
                    .tagged => |s| {
                        try writer.writeAll(s);
                    },
                    .untagged => |ref| {
                        try writer.print(untagged_path[1..] ++ "/{}", .{ref});
                    },
                }
            }
        };

        pub const PartRef = struct {
            const separator = '_';
            // TODO Vulkan uses 64bit handles even on 32bit platforms
            /// If zero, it means untagged root
            ref: T.Ref,
            part: usize,

            pub const root = @This(){ .ref = if (@hasDecl(T.Ref, "root")) .root else @fromBackingInt(@intCast(0)), .part = 0 };
            pub fn isRoot(self: @This()) bool {
                return self.part == root.part and self.ref == root.ref;
            }
            pub fn parse(combined: String) Error!PartRef {
                var parts = std.mem.splitScalar(u8, combined, separator);
                return PartRef{
                    .ref = @fromBackingInt(@intCast(std.fmt.parseUnsigned(usize, parts.next() orelse
                        return Error.InvalidPath, 16) catch |e| return if (e == std.fmt.ParseIntError.InvalidCharacter) Error.InvalidPath else e)),
                    .part = std.fmt.parseUnsigned(usize, parts.next() orelse
                        return Error.InvalidPath, 16) catch |e| return if (e == std.fmt.ParseIntError.InvalidCharacter) Error.InvalidPath else e,
                };
            }

            pub fn format(value: @This(), comptime _: []const u8, _: std.fmt.FormatOptions, writer: anytype) !void {
                return writer.print("{x}_{x}", .{ @backingInt(value.ref), value.part });
            }
        };

        pub fn Nesting(U: type) type {
            return struct {
                /// (un)tagged program / tagged dir / (un)tagged nested under tagged program / (un) tagged program roots.
                name: Name,
                /// Sources nested under (un)tagged program (or their roots).
                nested: Locator(U),
                /// Full path, including both the name and optional nested resource.
                full_path: String,

                pub const untagged_root = @This(){ .name = Name.untagged_root, .nested = Locator.untagged_root };
                pub const tagged_root = @This(){ .name = Name.tagged_root, .nested = Locator.tagged_root };

                pub fn parse(path: String) !@This() {
                    var without_instr = path;
                    const has_meta = blk: {
                        const ext = std.Io.Dir.path.extension(path);
                        if (ext.len > 1) if (std.meta.stringToEnum(MetaFile, ext[1..])) |meta| {
                            without_instr = path[0 .. path.len - @tagName(meta).len - 1]; // - 1 for the dot
                            break :blk meta;
                        };
                        break :blk null;
                    };

                    if (std.mem.findLast(u8, without_instr, untagged_path)) |nested_untagged| {
                        if (nested_untagged != 0) {
                            // Nested untagged under (un)tagged
                            return @This(){
                                .full_path = without_instr,
                                .name = try Name.parse(without_instr[0..nested_untagged]),
                                .nested = Locator(U){
                                    .meta = has_meta,
                                    .name = try Locator(U).Name.parseUntagged(
                                        without_instr[nested_untagged + untagged_path.len .. std.mem.findScalarLast(u8, without_instr, '.') orelse
                                            without_instr.len],
                                    ),
                                },
                            };
                        }
                    }

                    const last_slash = if (std.mem.findScalarLast(u8, without_instr, '/')) |last_slash| blk: {
                        if (last_slash < without_instr.len - 1) { // Not the very last character
                            // Nested tagged under (un) tagged
                            return @This(){
                                .full_path = without_instr,
                                .name = try Name.parse(without_instr[0..last_slash]),
                                .nested = Locator(U){
                                    .meta = has_meta,
                                    .name = try Locator(U).Name.parse(without_instr[last_slash + 1 ..]),
                                },
                            };
                        }
                        break :blk last_slash;
                    } else null;

                    return @This(){
                        .full_path = without_instr,
                        .name = try Name.parse(without_instr[0 .. last_slash orelse without_instr.len]),
                        .nested = Locator(U){
                            .meta = has_meta,
                            .name = try Locator(U).Name.parse(without_instr[last_slash orelse (without_instr.len) ..]), // tagged nested (or root)
                        },
                    };
                }

                pub fn toTagged(self: @This(), allocator: std.mem.Allocator, name: String) !@This() {
                    return if (self.nested.isRoot())
                        @This(){
                            .name = try self.name.toTagged(name),
                            .nested = Locator(U).tagged_root,
                            .full_path = try allocator.dupe(u8, name),
                        }
                    else
                        @This(){
                            .name = self.name,
                            .nested = try self.nested.toTagged(name),
                            .full_path = try allocator.print("{}", .{self}),
                        };
                }

                pub fn format(self: @This(), comptime _: []const u8, _: std.fmt.FormatOptions, writer: anytype) !void {
                    try writer.print("{}/{}", .{ self.name, self.nested });
                }

                pub fn isUntagged(self: @This()) bool {
                    return if (self.hasNested()) self.nested.isUntagged() else self.name == .untagged;
                }

                pub fn hasNested(self: @This()) bool {
                    return !self.nested.isRoot();
                }

                pub fn maybeNested(self: @This()) ?Locator(U) {
                    return if (self.hasNested()) self.nested else null;
                }
            };
        }

        pub const untagged_root = Locator(T){ .name = Name.untagged_root };
        pub const tagged_root = Locator(T){ .name = Name.tagged_root };

        pub fn parse(subpath: String) !Locator(T) {
            var without_instr = subpath;
            const has_meta = blk: {
                const ext = std.Io.Dir.path.extension(subpath);
                if (ext.len > 1) if (std.meta.stringToEnum(MetaFile, ext[1..])) |meta| {
                    without_instr = subpath[0 .. subpath.len - @tagName(meta).len - 1]; // - 1 for the dot
                    break :blk meta;
                };
                break :blk null;
            };

            return Locator(T){
                .meta = has_meta,
                .name = try Name.parse(without_instr),
            };
        }

        /// Returns `null` if the `Locator` represents (un)tagged root instead of a file resource
        pub fn file(locator: @This()) ?@This() {
            return if (locator.name.isRoot()) null else locator;
        }

        pub fn format(self: @This(), comptime _: []const u8, _: std.fmt.FormatOptions, writer: anytype) !void {
            try writer.print("{}", .{self.name});
            if (self.meta) |meta| {
                try writer.writeByte('.');
                try writer.writeAll(@tagName(meta));
            }
        }

        pub fn isUntaggedRoot(locator: @This()) bool {
            return locator.name.isUntaggedRoot();
        }

        pub fn isRoot(locator: @This()) bool {
            return locator.name.isRoot();
        }

        pub fn isUntagged(locator: @This()) bool {
            return locator.name == .untagged;
        }

        pub fn toTagged(self: @This(), name: String) !@This() {
            return @This(){
                .meta = self.meta,
                .name = try self.name.toTagged(name),
            };
        }
    };
}
pub const Action = enum {
    /// After the tag is assigned to a file
    assign,
    /// Before the tag is removed
    remove,
};
