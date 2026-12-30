// Copyright (C) 2025  Ondřej Sabela
//
// SPDX-License-Identifier: LicenseRef-MITNC-1.1
// Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE
//
// This file is part of Deshader and is licensed under the
// MIT + No Capture License (MITNC-1.1). See LICENSE.md for details.

const std = @import("std");

/// Duplicates a slice of slices using the given allocator.
pub fn dupeSliceOfSlices(alloc: std.mem.Allocator, t: type, input: []const []const t) ![]const []const t {
    var result = try alloc.alloc([]const t, input.len);
    for (0..input.len) |i| {
        result[i] = try alloc.dupe(t, input[i]);
    }
    return result;
}

/// Duplicates a hash map using the given allocator.
pub fn dupeHashMap(H: type, alloc: std.mem.Allocator, input: H) !H {
    var result = H.init(alloc);
    var iter = input.iterator();
    while (iter.next()) |item| {
        try result.put(item.key_ptr.*, item.value_ptr.*);
    }
    return result;
}
