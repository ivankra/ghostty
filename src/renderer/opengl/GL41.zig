//! Pipeline support for OpenGL 4.1, which lacks OpenGL 4.3's storage
//! buffers, separate vertex buffer bindings and layout(binding): storage
//! buffers are read as buffer textures, vertex attribute pointers are set per
//! draw, and samplers and uniform blocks are bound by name.
const GL41 = @This();

const std = @import("std");
const gl = @import("opengl");

const Pipeline = @import("Pipeline.zig");

/// Vertex attributes, set up per draw for the vertex buffer.
attributes: []const Attribute,
divisor: gl.c.GLuint,
/// Texture for the storage buffer, on texture unit `buffer_texture_unit`.
buffer_texture: gl.Texture,

const buffer_texture_unit = 4;

const Attribute = struct {
    size: gl.c.GLint,
    type: gl.c.GLenum,
    float: bool,
    offset: usize,
};

pub fn initPipeline(comptime VertexAttributes: ?type, opts: Pipeline.Options) !Pipeline {
    const alloc = std.heap.c_allocator;
    const vertex_fn = try glsl410(alloc, opts.vertex_fn);
    defer alloc.free(vertex_fn);
    const fragment_fn = try glsl410(alloc, opts.fragment_fn);
    defer alloc.free(fragment_fn);

    const program = try gl.Program.createVF(vertex_fn, fragment_fn);
    errdefer program.destroy();
    const pbind = try program.use();
    defer pbind.unbind();
    try bindNames(program);

    const fbo = try gl.Framebuffer.create();
    errdefer fbo.destroy();
    const vao = try gl.VertexArray.create();
    errdefer vao.destroy();
    const buffer_texture = try gl.Texture.create();
    errdefer buffer_texture.destroy();

    return .{
        .program = program,
        .fbo = fbo,
        .vao = vao,
        .stride = if (VertexAttributes) |VA| @sizeOf(VA) else 0,
        .blending_enabled = opts.blending_enabled,
        .gl41 = .{
            .attributes = if (VertexAttributes) |VA| comptime attributesOf(VA) else &.{},
            .divisor = switch (opts.step_fn) {
                .per_vertex => 0,
                .per_instance => 1,
                .constant => std.math.maxInt(gl.c.GLuint),
            },
            .buffer_texture = buffer_texture,
        },
    };
}

pub fn deinit(self: *const GL41) void {
    self.buffer_texture.destroy();
}

/// Binds a step's vertex buffer and (steps have at most one) storage buffer.
pub fn bindBuffers(
    self: GL41,
    vaobind: gl.VertexArray.Binding,
    buffers: []const ?gl.Buffer,
    stride: usize,
) !void {
    if (buffers[0]) |vbo| {
        const vbobind = try vbo.bind(.array);
        defer vbobind.unbind();
        for (self.attributes, 0..) |a, i| {
            const idx: gl.c.GLuint = @intCast(i);
            try vaobind.enableAttribArray(idx);
            try vbobind.attributeDivisor(idx, self.divisor);
            if (a.float) {
                try vbobind.attributeAdvanced(idx, a.size, a.type, false, @intCast(stride), a.offset);
            } else {
                try vbobind.attributeIAdvanced(idx, a.size, a.type, @intCast(stride), a.offset);
            }
        }
    }
    if (buffers.len > 1) if (buffers[1]) |buf| {
        try gl.Texture.active(buffer_texture_unit);
        const tbind = try self.buffer_texture.bind(.buffer);
        try tbind.buffer(gl.c.GL_R32UI, buf.id);
    };
}

/// GLSL 4.30 source as GLSL 4.10: rewrites `#version 430` and drops
/// `binding = N` from layout qualifiers (bindNames binds by name instead).
fn glsl410(alloc: std.mem.Allocator, src: []const u8) ![:0]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var rest = src;
    while (std.mem.indexOf(u8, rest, "layout(")) |start| {
        const end = std.mem.indexOfScalarPos(u8, rest, start, ')') orelse break;
        try out.appendSlice(alloc, rest[0..start]);
        var empty = true;
        var it = std.mem.tokenizeScalar(u8, rest[start + "layout(".len .. end], ',');
        while (it.next()) |q| {
            const qualifier = std.mem.trim(u8, q, " ");
            if (std.mem.startsWith(u8, qualifier, "binding")) continue;
            try out.appendSlice(alloc, if (empty) "layout(" else ", ");
            try out.appendSlice(alloc, qualifier);
            empty = false;
        }
        rest = rest[end + 1 ..];
        if (!empty) {
            try out.append(alloc, ')');
        } else if (rest.len > 0 and rest[0] == ' ') {
            rest = rest[1..];
        }
    }
    try out.appendSlice(alloc, rest);

    if (std.mem.indexOf(u8, out.items, "#version 430")) |i| out.items[i + 10] = '1';
    return try out.toOwnedSliceSentinel(alloc, 0);
}

/// Binds the uniform block and samplers that our shaders and custom shaders
/// use by name, to the indices RenderPass binds them at.
fn bindNames(program: gl.Program) !void {
    if (program.uniformBlockIndex("Globals")) |index| {
        try program.uniformBlockBinding(index, 1);
    }
    inline for (.{
        .{ "image", 0 },
        .{ "atlas_grayscale", 0 },
        .{ "atlas_color", 1 },
        .{ "iChannel0", 0 },
        .{ "bg_cells", buffer_texture_unit },
    }) |entry| {
        program.setUniform(entry[0], entry[1]) catch |err| switch (err) {
            error.UniformNameInvalid => {},
            else => return err,
        };
    }
}

/// Vertex attributes for the fields of T, like Pipeline's autoAttribute.
fn attributesOf(comptime T: type) []const Attribute {
    const fields = @typeInfo(T).@"struct";
    var attributes: [fields.field_names.len]Attribute = undefined;
    for (fields.field_names, fields.field_types, &attributes) |name, FieldType, *a| {
        const FT = switch (@typeInfo(FieldType)) {
            .@"struct" => |s| s.backing_integer.?,
            .@"enum" => |e| e.tag_type,
            else => FieldType,
        };
        const size, const IT = switch (@typeInfo(FT)) {
            .array => |arr| .{ arr.len, arr.child },
            else => .{ 1, FT },
        };
        a.* = .{
            .size = size,
            .type = switch (IT) {
                u8 => gl.c.GL_UNSIGNED_BYTE,
                u16 => gl.c.GL_UNSIGNED_SHORT,
                u32 => gl.c.GL_UNSIGNED_INT,
                i8 => gl.c.GL_BYTE,
                i16 => gl.c.GL_SHORT,
                i32 => gl.c.GL_INT,
                f16 => gl.c.GL_HALF_FLOAT,
                f32 => gl.c.GL_FLOAT,
                else => @compileError("unsupported vertex attribute type"),
            },
            .float = IT == f16 or IT == f32,
            .offset = @offsetOf(T, name),
        };
    }
    const final = attributes;
    return &final;
}
