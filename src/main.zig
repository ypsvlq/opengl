const std = @import("std");
const xml = @import("xml.zig");
const Registry = @import("Registry.zig");
const Api = @import("Api.zig");

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const io = init.io;

    var args = try init.minimal.args.iterateAllocator(allocator);
    _ = args.skip();
    const registry_path = args.next() orelse return error.MissingArgument;
    const output_path = args.next() orelse return error.MissingArgument;
    const api = args.next() orelse return error.MissingArgument;
    const version = args.next() orelse return error.MissingArgument;
    const profile = args.next() orelse return error.MissingArgument;
    const extensions_path = args.next() orelse return error.MissingArgument;
    const thread_local = args.next() orelse return error.MissingArgument;

    var extensions: std.ArrayList([]const u8) = .empty;
    const extension_names = try readFile(allocator, io, extensions_path);
    var extension_name_iter = std.mem.tokenizeAny(u8, extension_names, &std.ascii.whitespace);
    while (extension_name_iter.next()) |name| {
        try extensions.append(allocator, try allocator.print("GL_{s}", .{name}));
    }

    const registry_bytes = try readFile(allocator, io, registry_path);
    const registry = try Registry.init(allocator, registry_bytes);

    const output = try std.Io.Dir.cwd().createFile(io, output_path, .{});
    defer output.close(io);
    var buffer: [4096]u8 = undefined;
    var writer = output.writer(io, &buffer);

    try generate(
        allocator,
        &writer.interface,
        registry,
        .{ .api = api, .version = version, .profile = profile },
        extensions.items,
        std.mem.eql(u8, thread_local, "true"),
    );

    try writer.interface.flush();
}

fn generate(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    registry: Registry,
    target: Api.Target,
    extensions: [][]const u8,
    thread_local: bool,
) !void {
    const api = try Api.init(allocator, registry, target, extensions);
    const enums = api.enums.keys();

    const commands, const types = blk: {
        var commands: std.ArrayList([]const u8) = .empty;
        var types: std.StringArrayHashMapUnmanaged(void) = .empty;

        var command_iter = api.commands.keyIterator();
        while (command_iter.next()) |key_ptr| {
            const name = key_ptr.*;
            const command = registry.command_map.get(name).?;

            var list = std.Io.Writer.Allocating.init(allocator);
            try list.writer.print("{c}{s}: ?*const fn (", .{ std.ascii.toLower(name[2]), name[3..] });

            var param_iter = command.findChildrenByTag("param");
            var comma = false;
            while (param_iter.next()) |param| {
                try list.writer.print("{s}{s}_: ", .{ if (comma) ", " else "", param.getCharData("name").? });
                comma = true;
                if (try writeType(&list.writer, param)) |ptype| {
                    try types.put(allocator, ptype, {});
                }
            }

            try list.writer.writeAll(") callconv(APIENTRY) ");

            if (try writeType(&list.writer, command.findChildByTag("proto").?)) |ptype| {
                try types.put(allocator, ptype, {});
            }

            try commands.append(allocator, list.toArrayList().items);
        }
        break :blk .{ commands.items, types.keys() };
    };

    std.mem.sort([]const u8, types, {}, stringLessThan);
    std.mem.sort([]const u8, enums, {}, stringLessThan);
    std.mem.sort([]const u8, extensions, {}, stringLessThan);
    std.mem.sort([]const u8, commands, {}, stringLessThan);

    try writer.writeAll(
        \\const std = @import("std");
        \\pub fn load(getProcAddress: anytype) !void {
        \\    @setEvalBranchQuota(100000);
        \\    const function_names = comptime blk: {
        \\        const field_names = @typeInfo(Functions).@"struct".field_names;
        \\        var names: [field_names.len][*:0]const u8 = undefined;
        \\        for (&names, field_names) |*name, field_name| name.* = "gl" ++ &[_]u8{std.ascii.toUpper(field_name[0])} ++ field_name[1..];
        \\        break :blk names;
        \\    };
        \\    const function_pointers: *[function_names.len]?*const anyopaque = @ptrCast(&functions);
        \\    for (function_pointers, function_names) |*pointer, name| {
        \\        pointer.* = @ptrCast(getProcAddress(name));
        \\    }
        \\
    );
    if (extensions.len > 0) {
        try writer.writeAll(
            \\    const extension_names = comptime blk: {
            \\        const field_names = @typeInfo(Extensions).@"struct".field_names;
            \\        var names: [field_names.len][]const u8 = undefined;
            \\        for (&names, field_names) |*name, field_name| name.* = "GL_" ++ field_name;
            \\        break :blk names;
            \\    };
            \\    const extension_flags: *[extension_names.len]bool = @ptrCast(&extensions);
            \\
        );
        if (api.commands.contains("glGetStringi")) {
            try writer.writeAll(
                \\    const version = std.mem.sliceTo(getString(VERSION), 0);
                \\    if (std.mem.findScalar(u8, version, '.')) |dot| {
                \\        const number_start = if (std.mem.findLastNone(u8, version[0..dot], "0123456789")) |index| index + 1 else 0;
                \\        const major_version = try std.fmt.parseUnsigned(u8, version[number_start..dot], 10);
                \\        if (major_version >= 3) {
                \\            var num_extensions: i32 = undefined;
                \\            getIntegerv(NUM_EXTENSIONS, &num_extensions);
                \\            var i: u32 = 0;
                \\            while (i < num_extensions) : (i += 1) {
                \\                const extension = std.mem.sliceTo(getStringi(EXTENSIONS, i), 0);
                \\                for (extension_flags, extension_names) |*flag, name| {
                \\                    if (std.mem.eql(u8, name, extension)) {
                \\                        flag.* = true;
                \\                        break;
                \\                    }
                \\                }
                \\            }
                \\            return;
                \\        }
                \\    }
                \\
            );
        }
        try writer.writeAll(
            \\    const extension_string = std.mem.sliceTo(getString(EXTENSIONS), 0);
            \\    for (extension_flags, extension_names) |*flag, name| {
            \\        if (std.mem.find(u8, extension_string, name)) |index| {
            \\            if (index == 0 or index + name.len == extension_string.len or (extension_string[index - 1] == ' ' and extension_string[index + name.len] == ' ')) {
            \\                flag.* = true;
            \\            }
            \\        }
            \\    }
            \\
        );
    }
    try writer.writeAll(
        \\}
        \\pub const APIENTRY: std.lang.CallingConvention = if (@import("builtin").os.tag == .windows) .winapi else .c;
        \\
    );

    for (types) |name| {
        if (!rewrite_types.has(name)) {
            try writer.writeAll("pub const ");
            try writeTypeName(writer, name);
            try writer.print(" = {s};\n", .{alias_types.get(name).?});
        }
    }

    for (enums) |name| {
        try writer.print("pub const {f} = {s};\n", .{ std.zig.fmtId(name[3..]), registry.enum_map.get(name).? });
    }

    if (extensions.len > 0) {
        try writer.writeAll("pub const Extensions = extern struct {\n");
        for (extensions) |name| {
            try writer.print("    {f}: bool = false,\n", .{std.zig.fmtId(name[3..])});
        }
        try writer.writeAll("};\n");
        try writer.print("pub {s}var extensions: Extensions = .{{}};\n", .{if (thread_local) "threadlocal " else ""});
    }

    try writer.writeAll("pub const Functions = extern struct {\n");
    for (commands) |command| {
        try writer.print("    {s} = null,\n", .{command});
    }
    try writer.writeAll("};\n");
    try writer.print("pub {s}var functions: Functions = .{{}};\n", .{if (thread_local) "threadlocal " else ""});

    for (commands) |command| {
        const colon = std.mem.findScalar(u8, command, ':').?;
        const param_start = std.mem.findScalar(u8, command, '(').?;
        const param_end = std.mem.findScalar(u8, command, ')').?;
        const callconv_end = std.mem.findScalarLast(u8, command, ')').?;

        try writer.print("pub fn {s}{s}{s} {{\n    return functions.{s}.?(", .{ command[0..colon], command[param_start .. param_end + 1], command[callconv_end + 1 ..], command[0..colon] });

        var param_iter = std.mem.splitAny(u8, command[param_start + 1 .. param_end], ":,");
        var comma = false;
        while (param_iter.next()) |name| {
            try writer.print("{s}{s}", .{ if (comma) "," else "", name });
            _ = param_iter.next();
            comma = true;
        }

        try writer.writeAll(");\n}\n");
    }
}

fn writeType(writer: *std.Io.Writer, element: *xml.Element) !?[]const u8 {
    const maybe_ptype = element.getCharData("ptype");

    const is_opaque = if (maybe_ptype) |ptype| std.mem.startsWith(u8, ptype, "struct ") else false;
    const replacements = [_][2][]const u8{
        .{ "const void *", "?*const anyopaque" },
        .{ "void *", "?*anyopaque" },
        .{ "*", if (is_opaque) "?*" else "[*c]" },
        .{ "const", "const " },
        .{ "void", "void" },
        .{ " ", "" },
    };
    var iter = std.mem.reverseIterator(element.children);
    while (iter.next()) |child| {
        var data = if (child == .char_data) child.char_data else continue;
        var old_data_len = data.len;
        while (data.len > 0) {
            for (replacements) |replacement| {
                if (std.mem.endsWith(u8, data, replacement[0])) {
                    try writer.writeAll(replacement[1]);
                    data.len -= replacement[0].len;
                }
            }
            if (data.len == old_data_len) {
                return error.UnknownType;
            }
            old_data_len = data.len;
        }
    }

    if (maybe_ptype) |ptype| {
        if (rewrite_types.get(ptype)) |name| {
            try writer.writeAll(name);
        } else {
            try writeTypeName(writer, ptype);
        }
    }

    return maybe_ptype;
}

fn writeTypeName(writer: *std.Io.Writer, name: []const u8) !void {
    if (!std.mem.startsWith(u8, name, "GL")) {
        if (std.mem.startsWith(u8, name, "struct ")) {
            try writer.writeAll(name[7..]);
            return;
        }
        return error.UnknownType;
    }

    if (std.mem.eql(u8, name, "GLsizei")) {
        try writer.writeAll("SizeI");
    } else if (std.mem.startsWith(u8, name, "GLclamp")) {
        try writer.print("Clamp{c}", .{std.ascii.toUpper(name[name.len - 1])});
    } else {
        try writer.print("{c}{s}", .{ std.ascii.toUpper(name[2]), name[3..] });
    }
}

const alias_types = std.StaticStringMap([]const u8).initComptime(.{
    .{ "GLenum", "u32" },
    .{ "GLboolean", "u8" },
    .{ "GLbitfield", "u32" },
    .{ "GLclampx", "i32" },
    .{ "GLsizei", "i32" },
    .{ "GLclampf", "f32" },
    .{ "GLclampd", "f64" },
    .{ "GLeglClientBufferEXT", "?*anyopaque" },
    .{ "GLeglImageOES", "?*anyopaque" },
    .{ "GLhandleARB", "if (builtin.os.tag == .macos) ?*anyopaque else u32" },
    .{ "GLfixed", "i32" },
    .{ "GLsync", "?*opaque {}" },
    .{ "struct _cl_context", "opaque {}" },
    .{ "struct _cl_event", "opaque {}" },
    .{ "GLDEBUGPROC", "?*const fn (source: Enum, type: Enum, id: u32, severity: Enum, length: SizeI, message: [*c]const u8, userparam: ?*const anyopaque) callconv(APIENTRY) void" },
    .{ "GLDEBUGPROCARB", "?*const fn (source: Enum, type: Enum, id: u32, severity: Enum, length: SizeI, message: [*c]const u8, userparam: ?*const anyopaque) callconv(APIENTRY) void" },
    .{ "GLDEBUGPROCKHR", "?*const fn (source: Enum, type: Enum, id: u32, severity: Enum, length: SizeI, message: [*c]const u8, userparam: ?*const anyopaque) callconv(APIENTRY) void" },
    .{ "GLDEBUGPROCAMD", "?*const fn (id: Enum, category: Enum, severity: Enum, length: SizeI, message: [*c]const u8, userParam: ?*anyopaque) callconv(APIENTRY) void" },
    .{ "GLvdpauSurfaceNV", "isize" },
    .{ "GLVULKANPROCNV", "?*const fn () callconv(APIENTRY) void" },
});

const rewrite_types = std.StaticStringMap([]const u8).initComptime(.{
    .{ "GLvoid", "" },
    .{ "GLbyte", "i8" },
    .{ "GLubyte", "u8" },
    .{ "GLshort", "i16" },
    .{ "GLushort", "u16" },
    .{ "GLint", "i32" },
    .{ "GLuint", "u32" },
    .{ "GLfloat", "f32" },
    .{ "GLdouble", "f64" },
    .{ "GLchar", "u8" },
    .{ "GLcharARB", "u8" },
    .{ "GLhalf", "u16" },
    .{ "GLhalfARB", "u16" },
    .{ "GLintptr", "isize" },
    .{ "GLintptrARB", "isize" },
    .{ "GLsizeiptr", "isize" },
    .{ "GLsizeiptrARB", "isize" },
    .{ "GLint64", "i64" },
    .{ "GLint64EXT", "i64" },
    .{ "GLuint64", "u64" },
    .{ "GLuint64EXT", "u64" },
    .{ "GLhalfNV", "u16" },
});

fn readFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var reader = file.reader(io, &.{});
    return reader.interface.readAlloc(allocator, try reader.getSize());
}

fn stringLessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.lessThan(u8, lhs, rhs);
}
