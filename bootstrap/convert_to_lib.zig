// Copyright (C) 2025  Ondřej Sabela
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License
// along with this program. If not, see <https://www.gnu.org/licenses/>.

//! Convert executable to dynamic library. Does not really work for now but I will not relent.

const std = @import("std");

archive: std.Build.LazyPath,
output: std.Build.LazyPath,
generated: std.Build.GeneratedFile,
step: std.Build.Step,
target: std.Target,

pub fn create(b: *std.Build, original: std.Build.LazyPath, target: std.Target) !*@This() {
    const self = try b.allocator.create(@This());
    self.* = .{
        .archive = original,
        // SAFETY: assigned right after
        .generated = undefined,
        // SAFETY: assigned right after
        .output = undefined,
        .step = std.Build.Step.init(.{ .id = .custom, .makeFn = make, .name = "convert_to_lib", .owner = b }),
        .target = target,
    };
    self.generated = .{ .step = &self.step };
    self.output = .{ .generated = .{ .file = &self.generated } };
    original.addStepDependencies(&self.step);

    return self;
}

fn make(step: *std.Build.Step, options: std.Build.Step.MakeOptions) anyerror!void {
    const self: *@This() = @fieldParentPtr("step", step);
    const node = options.progress_node.start(step.owner.fmt("converting to lib {s}", .{self.archive.getPath(step.owner)}), 1);

    self.wrapped() catch |err| {
        try step.addError("converting to lib failed: {s} at {?}", .{ @errorName(err), @errorReturnTrace() });
    };

    defer node.end();
}

fn wrapped(self: *@This()) !void {
    const b = self.step.owner;

    const original = self.archive.getPath(b);

    var man = b.graph.cache.obtain();
    defer man.deinit();
    // Random bytes to make unique. Refresh this with new random bytes when
    // implementation is modified in a non-backwards-compatible way.
    man.hash.add(@as(u32, 0xeace0));
    man.hash.addBytes(original);
    const result_path = b.pathJoin(&.{
        "tmp",
        &man.hash.final(),
        try std.mem.concat(b.allocator, u8, &.{
            std.fs.path.basename(original),
            std.Target.ObjectFormat.default(self.target.os.tag, self.target.cpu.arch).fileExt(self.target.cpu.arch),
        }),
    });
    self.generated.path = try b.cache_root.join(b.allocator, &.{result_path});

    if (try self.step.cacheHitAndWatch(&man)) {
        return;
    }
    const dest_dirname = std.fs.path.dirname(result_path).?;
    b.cache_root.handle.makePath(dest_dirname) catch |err| {
        return self.step.fail("unable to make path '{}{s}': {s}", .{
            b.cache_root, dest_dirname, @errorName(err),
        });
    };

    const orig = try std.fs.openFileAbsolute(original, .{});
    defer orig.close();
    const result = try b.cache_root.handle.createFile(result_path, .{});
    defer result.close();

    switch (self.target.cpu.arch) {
        .arc,
        .arm,
        .armeb,
        .thumb,
        .thumbeb,
        .loongarch32,
        .mips,
        .mipsel,
        .nvptx64,
        .powerpc,
        .powerpcle,
        .riscv32,
        .sparc,
        .spirv32,
        .wasm32,
        .x86,
        => {
            try rewriteHeader(false, b.allocator, orig, result);
        },
        else => {
            try rewriteHeader(true, b.allocator, orig, result);
        },
    }

    try self.step.writeManifestAndWatch(&man);
}

fn rewriteHeader(comptime x64: bool, allocator: std.mem.Allocator, source: std.fs.File, dest: std.fs.File) !void {
    const Hdr = if (x64) std.elf.Elf64_Ehdr else std.elf.Elf32_Ehdr;

    var reader = source.reader();
    var bytes = try reader.readAllAlloc(allocator, 100_000_000);
    defer allocator.free(bytes);

    var hdr = std.mem.bytesAsValue(Hdr, bytes[0..@sizeOf(Hdr)]);
    hdr.e_type = std.elf.ET.DYN;

    const Shdr = if (x64) std.elf.Elf64_Shdr else std.elf.Elf32_Shdr;
    const shdrs = @as([*]align(1) const Shdr, @ptrCast(bytes.ptr + hdr.e_shoff))[0..hdr.e_shnum];

    const shstrtab_loc = shdrs[hdr.e_shstrndx];
    const shstrtab = bytes[shstrtab_loc.sh_offset..][0..shstrtab_loc.sh_size];

    for (shdrs) |*shdr| {
        // get content of section
        const section = bytes[shdr.sh_offset..][0..shdr.sh_size];
        const name_loc = shdr.sh_name;
        const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(shstrtab.ptr + name_loc)), 0);

        if (std.mem.eql(u8, name, ".dynamic")) {
            // replace section content
            const Dyn = if (x64) std.elf.Elf64_Dyn else std.elf.Elf32_Dyn;
            const nentries = @divExact(section.len, @sizeOf(Dyn));

            const entries = @as([*]align(1) Dyn, @ptrCast(section.ptr))[0..nentries];
            for (entries) |*entry| {
                if (entry.d_tag == std.elf.DT_FLAGS_1) {
                    entry.d_val = entry.d_val & ~@as(if (x64) u64 else u32, std.elf.DF_1_PIE);
                    break;
                }
            }
            break;
        }
    }

    try dest.writeAll(bytes);
}

// TODO LIEF does not support saving :/
pub fn main() !void {
    var gpa = std.heap.DebugAllocator(.{}).init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);
    if (args.len < 2) {
        std.log.err("convert_to_lib: 2 arguments required, got {d}", .{args.len - 1});
        return error.InvalidArgs;
    }

    const input = args[1];
    const output = args[2];

    const lief = @cImport(@cInclude("LIEF/LIEF.h"));

    try std.fs.cwd().copyFile(input, std.fs.cwd(), output, .{});

    const binary = lief.elf_parse(output);
    if (binary) |b| {
        b.*.header.file_type = lief.LIEF_ET_DYN;
        var i: usize = 0;
        while (b.*.dynamic_entries[i] != null) : (i += 1) {
            const entry = b.*.dynamic_entries[i];
            if (entry.*.tag == lief.LIEF_DT_FLAGS_1) {
                const flags_entry: *lief.Elf_DynamicEntry_Flags_t = @ptrCast(entry);
                b.*.dynamic_entries[i].*.value = flags_entry.value & ~@as(u64, lief.LIEF_DF_1_PIE);
            }
        }
    }
    _ = lief.elf_binary_save_header(binary);
    defer lief.elf_binary_destroy(binary);
}
