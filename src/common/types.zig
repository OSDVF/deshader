/// Converts fields from one struct to another.
pub fn convert(from: anytype, to: anytype) @TypeOf(to) {
    var result = to;
    inline for (@typeInfo(@TypeOf(from)).@"struct".field_names) |field_name| {
        @field(result, field_name) = @field(from, field_name);
    }
    return result;
}

/// Returns the error set of a function's return type.
pub fn FnErrorSet(f: type) type {
    return @typeInfo(@typeInfo(f).@"fn".return_type.?).error_union.error_set;
}
