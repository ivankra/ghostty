//! Wrapper for handling render pipelines.
const Self = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const gl = @import("opengl");

const log = std.log.scoped(.opengl);

/// Options for initializing a render pipeline.
pub const Options = struct {
    /// GLSL source of the vertex function
    vertex_fn: [:0]const u8,
    /// GLSL source of the fragment function
    fragment_fn: [:0]const u8,

    /// Vertex step function
    step_fn: StepFunction = .per_vertex,

    /// Whether to enable blending.
    blending_enabled: bool = true,

    pub const StepFunction = enum {
        constant,
        per_vertex,
        per_instance,
    };
};

program: gl.Program,

fbo: gl.Framebuffer,

vao: gl.VertexArray,

stride: usize,

blending_enabled: bool,

/// Vertex attributes, set up per draw for the vertex buffer: OpenGL 4.1 has
/// no separate vertex buffer bindings, and attribute pointers capture the
/// buffer bound when they're set.
attributes: []const Attribute,
divisor: gl.c.GLuint,

/// Texture for the storage buffer, on texture unit `buffer_texture_unit`:
/// OpenGL 4.1 has no storage buffers.
buffer_texture: gl.Texture,

const buffer_texture_unit = 4;

const Attribute = struct {
    size: gl.c.GLint,
    type: gl.c.GLenum,
    float: bool,
    offset: usize,
};

pub fn init(comptime VertexAttributes: ?type, opts: Options) !Self {
    // Load and compile our shaders.
    const program = try gl.Program.createVF(
        opts.vertex_fn,
        opts.fragment_fn,
    );
    errdefer program.destroy();

    const pbind = try program.use();
    defer pbind.unbind();
    try bindNames(program);

    const fbo = try gl.Framebuffer.create();
    errdefer fbo.destroy();
    const fbobind = try fbo.bind(.framebuffer);
    defer fbobind.unbind();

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
        .attributes = if (VertexAttributes) |VA| comptime attributesOf(VA) else &.{},
        .divisor = switch (opts.step_fn) {
            .per_vertex => 0,
            .per_instance => 1,
            .constant => std.math.maxInt(gl.c.GLuint),
        },
        .buffer_texture = buffer_texture,
    };
}

pub fn deinit(self: *const Self) void {
    self.buffer_texture.destroy();
    self.program.destroy();
}

/// Binds a step's vertex buffer and (steps have at most one) storage buffer.
pub fn bindBuffers(
    self: *const Self,
    vaobind: gl.VertexArray.Binding,
    buffers: []const ?gl.Buffer,
) !void {
    if (buffers[0]) |vbo| {
        const vbobind = try vbo.bind(.array);
        defer vbobind.unbind();
        for (self.attributes, 0..) |a, i| {
            const idx: gl.c.GLuint = @intCast(i);
            try vaobind.enableAttribArray(idx);
            try vbobind.attributeDivisor(idx, self.divisor);
            if (a.float) {
                try vbobind.attributeAdvanced(idx, a.size, a.type, false, @intCast(self.stride), a.offset);
            } else {
                try vbobind.attributeIAdvanced(idx, a.size, a.type, @intCast(self.stride), a.offset);
            }
        }
    }
    if (buffers.len > 1) if (buffers[1]) |buf| {
        try gl.Texture.active(buffer_texture_unit);
        const tbind = try self.buffer_texture.bind(.buffer);
        try tbind.buffer(gl.c.GL_R32UI, buf.id);
    };
}

/// Binds the uniform block and samplers that our shaders and custom shaders
/// use by name (GLSL 4.10 has no layout(binding)), to the indices
/// RenderPass binds them at.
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

/// Vertex attributes for the fields of T.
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
