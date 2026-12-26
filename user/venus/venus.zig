// SPDX-License-Identifier: BSD-2-Clause
//
// Vulkan commands as QEMU's virtio-gpu passes them on to the host's renderer, a
// protocol called Venus (M16). Written by hand for the commands that are used
// here, from the names and members of the Vulkan specification and from what the
// renderer accepts (wire format 1; tools/venus-check looks for that).
//
// All is in words of 32 bits, the lowest byte first. A command is its number, flags
// (1: with an answer), and its parameters in order. Numbers of 64 bits and sizes
// have two words, the lower one first. A pointer is a size, 0 or 1, and then what it
// points to, if that goes this way. An answer has the number of the command, its
// result if Vulkan gives one, and what it gives back.
//
// Vulkan's objects go by numbers that this side chooses, other than 0, each once in
// a context.
//
// Pure, with host tests. An answer is memory the host can write: it is to be copied
// before it is read here.

const std = @import("std");

/// The kind of context this is for.
pub const kind = 4;

/// The commands' numbers.
pub const number = struct {
    pub const create_instance = 0;
    pub const enumerate_physical_devices = 2;
    pub const get_physical_device_properties = 6;
    pub const get_physical_device_queue_family_properties = 7;
    pub const get_physical_device_memory_properties = 8;
    pub const create_device = 11;
    pub const queue_submit = 18;
    pub const allocate_memory = 21;
    pub const bind_buffer_memory = 28;
    pub const bind_image_memory = 29;
    pub const get_buffer_memory_requirements = 30;
    pub const get_image_memory_requirements = 31;
    pub const create_fence = 35;
    pub const reset_fences = 37;
    pub const get_fence_status = 38;
    pub const create_semaphore = 40;
    pub const create_buffer = 50;
    pub const create_image = 54;
    pub const create_image_view = 57;
    pub const create_shader_module = 59;
    pub const create_graphics_pipelines = 65;
    pub const create_compute_pipelines = 66;
    pub const create_pipeline_layout = 68;
    pub const create_command_pool = 85;
    pub const reset_command_pool = 87;
    pub const allocate_command_buffers = 88;
    pub const begin_command_buffer = 90;
    pub const end_command_buffer = 91;
    pub const cmd_bind_pipeline = 93;
    pub const cmd_set_viewport = 94;
    pub const cmd_set_scissor = 95;
    pub const cmd_draw = 106;
    pub const cmd_dispatch = 110;
    pub const cmd_copy_image_to_buffer = 116;
    pub const cmd_fill_buffer = 118;
    pub const cmd_pipeline_barrier = 126;
    pub const cmd_push_constants = 132;
    pub const enumerate_instance_version = 137;
    pub const get_device_queue_2 = 155;
    pub const get_semaphore_counter_value = 172;
    pub const get_buffer_device_address = 175;
    pub const set_reply_command_stream = 178;
    pub const cmd_begin_rendering = 213;
    pub const cmd_end_rendering = 214;
};

/// The structures' numbers. Each begins with its own and a pointer to more.
const structure = struct {
    const application_info = 0;
    const instance_create_info = 1;
    const device_queue_create_info = 2;
    const device_create_info = 3;
    const submit_info = 4;
    const memory_allocate_info = 5;
    const fence_create_info = 8;
    const semaphore_create_info = 9;
    const buffer_create_info = 12;
    const image_create_info = 14;
    const image_view_create_info = 15;
    const shader_module_create_info = 16;
    const pipeline_shader_stage_create_info = 18;
    const pipeline_vertex_input_state_create_info = 19;
    const pipeline_input_assembly_state_create_info = 20;
    const pipeline_viewport_state_create_info = 22;
    const pipeline_rasterization_state_create_info = 23;
    const pipeline_multisample_state_create_info = 24;
    const pipeline_color_blend_state_create_info = 26;
    const pipeline_dynamic_state_create_info = 27;
    const graphics_pipeline_create_info = 28;
    const compute_pipeline_create_info = 29;
    const pipeline_layout_create_info = 30;
    const command_pool_create_info = 39;
    const command_buffer_allocate_info = 40;
    const command_buffer_begin_info = 42;
    const image_memory_barrier = 45;
    const memory_barrier = 46;
    const rendering_info = 1000044000;
    const rendering_attachment_info = 1000044001;
    const pipeline_rendering_create_info = 1000044002;
    const dynamic_rendering_features = 1000044003;
    const memory_allocate_flags_info = 1000060000;
    const shader_draw_parameters_features = 1000063000;
    const device_queue_info_2 = 1000145003;
    const timeline_semaphore_features = 1000207000;
    const semaphore_type_create_info = 1000207002;
    const timeline_semaphore_submit_info = 1000207003;
    const buffer_device_address_info = 1000244001;
    const buffer_device_address_features = 1000257000;
    /// Venus's own.
    const device_queue_timeline_info = 1000384005;
};

/// A bit for each kind of program on the GPU.
const stage = struct {
    const vertex = 1;
    const fragment = 0x10;
    const compute = 0x20;
};

/// What a pipeline is for.
pub const For = enum {
    computing,
    pictures,

    /// The program that is given something with a call: for pictures, the one that
    /// places the corners.
    fn given(f: For) u32 {
        return switch (f) {
            .computing => stage.compute,
            .pictures => stage.vertex,
        };
    }
};

pub const Size = struct { width: u32, height: u32 };

/// Pictures have a blue byte, then green, red and alpha, each 0 to 255 for 0 to 1.
pub const Format = enum(u32) {
    /// In equal steps.
    linear = 44,
    /// The colours in the steps of sRGB, which are smaller in the dark. A program on the
    /// GPU still gives and gets them in equal ones.
    srgb = 50,
};

/// Where a program for the GPU starts: a shader, and the name of a function in it.
pub const Program = struct { shader: u64, start: []const u8 };

/// A value of a semaphore that counts up.
pub const Point = struct { semaphore: u64, value: u64 };

/// What can be given back. The numbers are those of the commands for it.
pub const Thing = enum(u32) {
    memory = 22,
    semaphore = 41,
    buffer = 51,
    image = 55,
    view = 58,
    shader = 60,
    pipeline = 67,
    layout = 69,
    /// With its lists.
    pool = 86,
};
const destroy_device = 12;
/// All of a picture that has one layer: its colours, at its one size.
const whole = .{ 1, 0, 1, 0, 1 };

/// How the GPU keeps a picture: for its use.
const kept = struct {
    const anyhow = 0;
    const to_draw = 2;
    const to_copy_from = 6;
};

pub const WriteError = error{NoRoom};

/// Puts commands in a buffer. One that does not fit leaves nothing.
pub const Writer = struct {
    buffer: []u32,
    len: usize = 0,

    pub fn words(w: *const Writer) []const u32 {
        return w.buffer[0..w.len];
    }

    fn put(w: *Writer, list: []const u32) WriteError!void {
        if (w.buffer.len - w.len < list.len) return error.NoRoom;
        @memcpy(w.buffer[w.len..][0..list.len], list);
        w.len += list.len;
    }

    /// Where answers go from here on, one behind the other: into a resource that
    /// the host has allocated.
    pub fn answersAt(w: *Writer, resource: u32, offset: u64, len: u64) WriteError!void {
        try w.put(&(.{ number.set_reply_command_stream, 0 } ++ long(1) ++ .{resource} ++ long(offset) ++ long(len)));
    }

    /// Which version of Vulkan the host has.
    pub fn version(w: *Writer) WriteError!void {
        try w.put(&(.{ number.enumerate_instance_version, 1 } ++ long(1)));
    }

    /// Make an instance, with no layers and no extensions, for a program that uses
    /// Vulkan 1.3 at most. A context can have one.
    pub fn newInstance(w: *Writer, id: u64) WriteError!void {
        const program = .{ structure.application_info, 0, 0 } ++
            long(0) ++ .{0} ++ long(0) ++ .{0} ++ // no names, no versions of its own
            .{1 << 22 | 3 << 12};
        const info = .{ structure.instance_create_info, 0, 0, 0 } ++ // no more structures, no flags
            long(1) ++ program ++
            .{0} ++ long(0) ++ .{0} ++ long(0); // layers, extensions
        try w.put(&(.{ number.create_instance, 1 } ++ long(1) ++ info ++ long(0) ++ long(1) ++ long(id)));
    }

    /// Make an object of a device, or of a GPU, with no allocator of our own.
    fn create(w: *Writer, command: u32, of: u64, info: []const u32, id: u64) WriteError!void {
        const start = w.len;
        errdefer w.len = start;
        try w.put(&(.{ command, 1 } ++ long(of) ++ long(1)));
        try w.put(info);
        try w.put(&(long(0) ++ long(1) ++ long(id)));
    }

    /// Which GPUs there are. They get these numbers, in order.
    pub fn devices(w: *Writer, of_instance: u64, ids: []const u64) WriteError!void {
        const start = w.len;
        errdefer w.len = start;
        try w.put(&(.{ number.enumerate_physical_devices, 1 } ++ long(of_instance) ++ long(1) ++ .{@as(u32, @intCast(ids.len))} ++ long(ids.len)));
        for (ids) |id| try w.put(&long(id));
    }

    /// What a GPU is.
    pub fn properties(w: *Writer, device: u64) WriteError!void {
        try w.put(&(.{ number.get_physical_device_properties, 1 } ++ long(device) ++ long(1)));
    }

    /// The kinds of queues a GPU has, at most so many.
    pub fn queues(w: *Writer, gpu: u64, most: u32) WriteError!void {
        try w.put(&(.{ number.get_physical_device_queue_family_properties, 1 } ++ long(gpu) ++ long(1) ++ .{most} ++ long(most)));
    }

    /// The kinds of memory a GPU has.
    pub fn memories(w: *Writer, gpu: u64) WriteError!void {
        try w.put(&(.{ number.get_physical_device_memory_properties, 1 } ++ long(gpu) ++ long(1) ++ long(Memories.most) ++ long(Memories.most_heaps)));
    }

    /// Open a GPU, with one queue of this kind. Its programs can use addresses of buffers,
    /// pictures can be drawn without objects that say in advance how, programs can ask for
    /// the number of a corner as Slang does, and there are semaphores that count.
    pub fn newDevice(w: *Writer, gpu: u64, family: u32, id: u64) WriteError!void {
        const one: f32 = 1;
        const its_queue = .{ structure.device_queue_create_info, 0, 0, 0, family, 1 } ++ long(1) ++ .{@as(u32, @bitCast(one))};
        const corners = .{ structure.shader_draw_parameters_features, 0, 0, 1 };
        const counting = .{structure.timeline_semaphore_features} ++ long(1) ++ corners ++ .{1};
        const drawing = .{structure.dynamic_rendering_features} ++ long(1) ++ counting ++ .{1};
        const addresses = .{structure.buffer_device_address_features} ++ long(1) ++ drawing ++ .{ 1, 0, 0 };
        const info = .{structure.device_create_info} ++ long(1) ++ addresses ++ .{ 0, 1 } ++ long(1) ++ its_queue ++
            .{0} ++ long(0) ++ .{0} ++ long(0) ++ long(0); // layers, extensions, features
        try w.create(number.create_device, gpu, &info, id);
    }

    /// The queue of a device. A submission to virtio-gpu could wait for it as line 1
    /// of the context; the renderer wants to have a number for that.
    pub fn getQueue(w: *Writer, of_device: u64, family: u32, id: u64) WriteError!void {
        const line = .{ structure.device_queue_timeline_info, 0, 0, 1 };
        const info = .{structure.device_queue_info_2} ++ long(1) ++ line ++ .{ 0, family, 0 };
        try w.put(&(.{ number.get_device_queue_2, 1 } ++ long(of_device) ++ long(1) ++ info ++ long(1) ++ long(id)));
    }

    /// A buffer that commands can write to, and programs by its address, without memory.
    pub fn newBuffer(w: *Writer, of_device: u64, len: u64, id: u64) WriteError!void {
        const copies_to = 2;
        const programs = 0x20;
        const by_address = 0x2_0000;
        const info = .{ structure.buffer_create_info, 0, 0, 0 } ++ long(len) ++ .{ copies_to | programs | by_address, 0, 0 } ++ long(0);
        try w.create(number.create_buffer, of_device, &info, id);
    }

    /// What memory a buffer needs.
    pub fn requirements(w: *Writer, of_device: u64, buffer: u64) WriteError!void {
        try w.put(&(.{ number.get_buffer_memory_requirements, 1 } ++ long(of_device) ++ long(buffer) ++ long(1)));
    }

    /// The address of a buffer that has memory, for programs on the GPU.
    pub fn address(w: *Writer, of_device: u64, buffer: u64) WriteError!void {
        const info = .{ structure.buffer_device_address_info, 0, 0 } ++ long(buffer);
        try w.put(&(.{ number.get_buffer_device_address, 1 } ++ long(of_device) ++ long(1) ++ info));
    }

    /// Memory of a kind, for buffers with an address too. If the processor can see that
    /// kind, the renderer makes it so that virtio-gpu can allocate a resource of it.
    pub fn newMemory(w: *Writer, of_device: u64, len: u64, of_kind: u32, id: u64) WriteError!void {
        const with_address = .{ structure.memory_allocate_flags_info, 0, 0, 2, 0 };
        try w.create(number.allocate_memory, of_device, &(.{structure.memory_allocate_info} ++ long(1) ++ with_address ++ long(len) ++ .{of_kind}), id);
    }

    /// Give a buffer its memory.
    pub fn bind(w: *Writer, of_device: u64, buffer: u64, to_memory: u64) WriteError!void {
        try w.put(&(.{ number.bind_buffer_memory, 1 } ++ long(of_device) ++ long(buffer) ++ long(to_memory) ++ long(0)));
    }

    /// A picture that can be drawn into and copied from, without memory. How it lies
    /// there is the GPU's affair.
    pub fn newImage(w: *Writer, of_device: u64, size: Size, format: Format, id: u64) WriteError!void {
        const flat = 1;
        const copied_from = 1;
        const drawn_into = 0x10;
        const info = .{ structure.image_create_info, 0, 0, 0, flat, @backingInt(format), size.width, size.height, 1 } ++
            .{ 1, 1, 1, 0, copied_from | drawn_into, 0, 0 } ++ long(0) ++ .{kept.anyhow}; // one size, layer and sample
        try w.create(number.create_image, of_device, &info, id);
    }

    /// What memory a picture needs.
    pub fn imageRequirements(w: *Writer, of_device: u64, image: u64) WriteError!void {
        try w.put(&(.{ number.get_image_memory_requirements, 1 } ++ long(of_device) ++ long(image) ++ long(1)));
    }

    /// Give a picture its memory.
    pub fn bindImage(w: *Writer, of_device: u64, image: u64, to_memory: u64) WriteError!void {
        try w.put(&(.{ number.bind_image_memory, 1 } ++ long(of_device) ++ long(image) ++ long(to_memory) ++ long(0)));
    }

    /// A picture as something to draw into: all of it, its colours as they are.
    pub fn newView(w: *Writer, of_device: u64, image: u64, format: Format, id: u64) WriteError!void {
        const flat = 1;
        const info = .{ structure.image_view_create_info, 0, 0, 0 } ++ long(image) ++ .{ flat, @backingInt(format), 0, 0, 0, 0 } ++ whole;
        try w.create(number.create_image_view, of_device, &info, id);
    }

    /// Where lists of commands for queues of a kind come from. They can be written
    /// again.
    pub fn newPool(w: *Writer, of_device: u64, family: u32, id: u64) WriteError!void {
        const written_again = 2;
        try w.create(number.create_command_pool, of_device, &.{ structure.command_pool_create_info, 0, 0, written_again, family }, id);
    }

    /// A list of commands.
    pub fn newList(w: *Writer, of_device: u64, from_pool: u64, id: u64) WriteError!void {
        const info = .{ structure.command_buffer_allocate_info, 0, 0 } ++ long(from_pool) ++ .{ 0, 1 };
        try w.put(&(.{ number.allocate_command_buffers, 1 } ++ long(of_device) ++ long(1) ++ info ++ long(1) ++ long(id)));
    }

    /// Start to write a list, which is submitted once.
    pub fn begin(w: *Writer, to_list: u64) WriteError!void {
        const once = 1;
        try w.put(&(.{ number.begin_command_buffer, 1 } ++ long(to_list) ++ long(1) ++ .{ structure.command_buffer_begin_info, 0, 0, once } ++ long(0)));
    }

    /// In a list: fill a part of a buffer with a word. No answer.
    pub fn fill(w: *Writer, to_list: u64, buffer: u64, offset: u64, len: u64, word: u32) WriteError!void {
        try w.put(&(.{ number.cmd_fill_buffer, 0 } ++ long(to_list) ++ long(buffer) ++ long(offset) ++ long(len) ++ .{word}));
    }

    /// A program for the GPU, in SPIR-V.
    pub fn newShader(w: *Writer, of_device: u64, code: []const u32, id: u64) WriteError!void {
        const start = w.len;
        errdefer w.len = start;
        const info = .{ structure.shader_module_create_info, 0, 0, 0 } ++ long(4 * code.len) ++ long(code.len);
        try w.put(&(.{ number.create_shader_module, 1 } ++ long(of_device) ++ long(1) ++ info));
        try w.put(code);
        try w.put(&(long(0) ++ long(1) ++ long(id)));
    }

    /// What a program is given with a call: so many bytes, and nothing else.
    pub fn newLayout(w: *Writer, of_device: u64, what: For, len: u32, id: u64) WriteError!void {
        const info = .{ structure.pipeline_layout_create_info, 0, 0, 0, 0 } ++ long(0) ++ .{1} ++ long(1) ++ .{ what.given(), 0, len };
        try w.create(number.create_pipeline_layout, of_device, &info, id);
    }

    /// Make a program for computing ready to run. It starts at its function "main".
    pub fn newComputePipeline(w: *Writer, of_device: u64, shader: u64, layout: u64, id: u64) WriteError!void {
        const start = w.len;
        errdefer w.len = start;
        // From no cache; a list with one.
        try w.put(&(.{ number.create_compute_pipelines, 1 } ++ long(of_device) ++ long(0) ++ .{1} ++ long(1) ++ .{ structure.compute_pipeline_create_info, 0, 0, 0 }));
        try w.startsAt(stage.compute, .{ .shader = shader, .start = "main" });
        try w.put(&(long(layout) ++ long(0) ++ .{0} ++ long(0) ++ long(1) ++ long(id)));
    }

    /// Make two programs ready to draw triangles into a picture: one places their
    /// corners, one colours what is between them. Without a size, the part that is drawn
    /// into has to be said in the list (`within`). Triangles are drawn from either side,
    /// over what is there.
    pub fn newPicturePipeline(w: *Writer, of_device: u64, corner: Program, pixel: Program, layout: u64, fixed: ?Size, format: Format, id: u64) WriteError!void {
        const start = w.len;
        errdefer w.len = start;
        const into = .{ structure.pipeline_rendering_create_info, 0, 0, 0, 1 } ++ long(1) ++ .{ @backingInt(format), 0, 0 };
        try w.put(&(.{ number.create_graphics_pipelines, 1 } ++ long(of_device) ++ long(0) ++ .{1} ++ long(1))); // from no cache; a list with one
        try w.put(&(.{structure.graphics_pipeline_create_info} ++ long(1) ++ into ++ .{ 0, 2 } ++ long(2)));
        try w.startsAt(stage.vertex, corner);
        try w.startsAt(stage.fragment, pixel);
        // Nothing is read for a corner but its number.
        try w.put(&(long(1) ++ .{ structure.pipeline_vertex_input_state_create_info, 0, 0, 0, 0 } ++ long(0) ++ .{0} ++ long(0)));
        const triangles = 3;
        try w.put(&(long(1) ++ .{ structure.pipeline_input_assembly_state_create_info, 0, 0, 0, triangles, 0 }));
        try w.put(&long(0)); // no tessellation
        try w.put(&(long(1) ++ .{ structure.pipeline_viewport_state_create_info, 0, 0, 0, 1 }));
        if (fixed) |size| {
            try w.put(&(long(1) ++ area(size) ++ .{1} ++ long(1) ++ .{ 0, 0, size.width, size.height }));
        } else try w.put(&(long(0) ++ .{1} ++ long(0)));
        // Filled, from both sides, lines 1.0 wide.
        try w.put(&(long(1) ++ .{ structure.pipeline_rasterization_state_create_info, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, float(1) }));
        try w.put(&(long(1) ++ .{ structure.pipeline_multisample_state_create_info, 0, 0, 0, 1, 0, 0 } ++ long(0) ++ .{ 0, 0 }));
        try w.put(&long(0)); // no depth
        const all_colours = 0xf;
        try w.put(&(long(1) ++ .{ structure.pipeline_color_blend_state_create_info, 0, 0, 0, 0, 0, 1 } ++ long(1) ++
            .{ 0, 0, 0, 0, 0, 0, 0, all_colours } ++ long(4) ++ .{ 0, 0, 0, 0 }));
        const its_viewport = 0;
        const its_scissor = 1;
        if (fixed == null) {
            try w.put(&(long(1) ++ .{ structure.pipeline_dynamic_state_create_info, 0, 0, 0, 2 } ++ long(2) ++ .{ its_viewport, its_scissor }));
        } else try w.put(&long(0)); // nothing is set later
        try w.put(&(long(layout) ++ long(0) ++ .{0} ++ long(0) ++ .{0}));
        try w.put(&(long(0) ++ long(1) ++ long(id)));
    }

    /// Where the program for a stage starts.
    fn startsAt(w: *Writer, of_stage: u32, program: Program) WriteError!void {
        try w.put(&(.{ structure.pipeline_shader_stage_create_info, 0, 0, 0, of_stage } ++ long(program.shader)));
        try w.text(program.start);
        try w.put(&long(0));
    }

    /// A text: how many bytes it has with a 0 at its end, and those in whole words.
    fn text(w: *Writer, s: []const u8) WriteError!void {
        const words_of_it = s.len / 4 + 1;
        if (w.buffer.len - w.len < 2 + words_of_it) return error.NoRoom;
        try w.put(&long(s.len + 1));
        @memset(w.buffer[w.len..][0..words_of_it], 0);
        for (s, 0..) |c, i| w.buffer[w.len + i / 4] |= @as(u32, c) << @intCast(8 * (i % 4));
        w.len += words_of_it;
    }

    /// In a list: which part of a picture is drawn into, from here on, and that it is
    /// also where pixels may be. For a pipeline without a size. No answer.
    pub fn within(w: *Writer, to_list: u64, size: Size) WriteError!void {
        try w.viewport(to_list, area(size));
        try w.scissor(to_list, .{ 0, 0, size.width, size.height });
    }

    /// In a list: x, y, width, height, and the least and the greatest depth, as floats.
    pub fn viewport(w: *Writer, to_list: u64, v: [6]u32) WriteError!void {
        try w.put(&(.{ number.cmd_set_viewport, 0 } ++ long(to_list) ++ .{ 0, 1 } ++ long(1) ++ v));
    }

    /// In a list: x, y, width, height.
    pub fn scissor(w: *Writer, to_list: u64, s: [4]u32) WriteError!void {
        try w.put(&(.{ number.cmd_set_scissor, 0 } ++ long(to_list) ++ .{ 0, 1 } ++ long(1) ++ s));
    }

    /// In a list: which pipeline is used from here on. No answer.
    pub fn use(w: *Writer, to_list: u64, what: For, pipeline: u64) WriteError!void {
        const point: u32 = switch (what) {
            .pictures => 0,
            .computing => 1,
        };
        try w.put(&(.{ number.cmd_bind_pipeline, 0 } ++ long(to_list) ++ .{point} ++ long(pipeline)));
    }

    /// In a list: what the program is given. No answer.
    pub fn give(w: *Writer, to_list: u64, layout: u64, what: For, list: []const u32) WriteError!void {
        const start = w.len;
        errdefer w.len = start;
        const len: u32 = @intCast(4 * list.len);
        try w.put(&(.{ number.cmd_push_constants, 0 } ++ long(to_list) ++ long(layout) ++ .{ what.given(), 0, len } ++ long(len)));
        try w.put(list);
    }

    /// In a list: run the program for so many groups. No answer.
    pub fn compute(w: *Writer, to_list: u64, groups: u32) WriteError!void {
        try w.put(&(.{ number.cmd_dispatch, 0 } ++ long(to_list) ++ .{ groups, 1, 1 }));
    }

    /// In a list: a picture is to be drawn. What was in it is lost. No answer.
    pub fn toDraw(w: *Writer, to_list: u64, image: u64) WriteError!void {
        try w.turn(to_list, image, .{ .stage = 1, .access = 0, .kept = kept.anyhow }, .{ .stage = 0x400, .access = 0x100, .kept = kept.to_draw });
    }

    /// In a list: a picture is drawn, and to be copied from. No answer.
    pub fn toCopyFrom(w: *Writer, to_list: u64, image: u64) WriteError!void {
        try w.turn(to_list, image, .{ .stage = 0x400, .access = 0x100, .kept = kept.to_draw }, .{ .stage = 0x1000, .access = 0x800, .kept = kept.to_copy_from });
    }

    const Use = struct { stage: u32, access: u32, kept: u32 };

    fn turn(w: *Writer, to_list: u64, image: u64, from: Use, to: Use) WriteError!void {
        const same_queue = 0xffff_ffff;
        try w.put(&(.{ number.cmd_pipeline_barrier, 0 } ++ long(to_list) ++ .{ from.stage, to.stage, 0 } ++
            .{0} ++ long(0) ++ .{0} ++ long(0) ++ .{1} ++ long(1) ++ // for one image
            .{ structure.image_memory_barrier, 0, 0, from.access, to.access, from.kept, to.kept, same_queue, same_queue } ++ long(image) ++ whole));
    }

    /// In a list: from here on a picture is drawn, which first has this colour (red,
    /// green, blue, alpha) everywhere. No answer.
    pub fn beginPicture(w: *Writer, to_list: u64, view: u64, size: Size, colour: [4]f32) WriteError!void {
        const first_filled = 1;
        const stored = 0;
        const into = .{ structure.rendering_attachment_info, 0, 0 } ++ long(view) ++ .{ kept.to_draw, 0 } ++ long(0) ++ .{ 0, first_filled, stored } ++
            .{ 0, 0 } ++ long(4) ++ @as([4]u32, @bitCast(colour)); // a colour, in floats
        try w.put(&(.{ number.cmd_begin_rendering, 0 } ++ long(to_list) ++ long(1) ++
            .{ structure.rendering_info, 0, 0, 0, 0, 0, size.width, size.height, 1, 0, 1 } ++ long(1) ++ into ++ long(0) ++ long(0)));
    }

    /// In a list: draw triangles with so many corners, so many times. No answer.
    pub fn draw(w: *Writer, to_list: u64, corners: u32, times: u32, first_corner: u32, first_time: u32) WriteError!void {
        try w.put(&(.{ number.cmd_draw, 0 } ++ long(to_list) ++ .{ corners, times, first_corner, first_time }));
    }

    /// In a list: the picture is drawn. No answer.
    pub fn endPicture(w: *Writer, to_list: u64) WriteError!void {
        try w.put(&(.{ number.cmd_end_rendering, 0 } ++ long(to_list)));
    }

    /// In a list: copy a picture into a buffer, line by line without gaps. No answer.
    pub fn copyImage(w: *Writer, to_list: u64, image: u64, size: Size, buffer: u64, offset: u64) WriteError!void {
        const colours = .{ 1, 0, 0, 1 };
        try w.put(&(.{ number.cmd_copy_image_to_buffer, 0 } ++ long(to_list) ++ long(image) ++ .{kept.to_copy_from} ++ long(buffer) ++ .{1} ++ long(1) ++
            long(offset) ++ .{ 0, 0 } ++ colours ++ .{ 0, 0, 0, size.width, size.height, 1 }));
    }

    /// In a list: what these commands wrote before is for the processor to read, when
    /// the fence is reached. No answer.
    pub fn forProcessor(w: *Writer, to_list: u64, from: enum { copies, computing }) WriteError!void {
        const transfer: u32, const written: u32 = switch (from) {
            .copies => .{ 0x1000, 0x1000 },
            .computing => .{ 0x800, 0x40 },
        };
        const processor = 0x4000;
        const read = 0x2000;
        try w.put(&(.{ number.cmd_pipeline_barrier, 0 } ++ long(to_list) ++ .{ transfer, processor, 0 } ++
            .{1} ++ long(1) ++ .{ structure.memory_barrier, 0, 0, written, read } ++
            .{0} ++ long(0) ++ .{0} ++ long(0))); // for buffers and for images
    }

    pub fn end(w: *Writer, to_list: u64) WriteError!void {
        try w.put(&(.{ number.end_command_buffer, 1 } ++ long(to_list)));
    }

    /// A fence that is not reached.
    pub fn newFence(w: *Writer, of_device: u64, id: u64) WriteError!void {
        try w.create(number.create_fence, of_device, &.{ structure.fence_create_info, 0, 0, 0 }, id);
    }

    /// Have the GPU do a list. The fence is reached when it has.
    pub fn submit(w: *Writer, to_queue: u64, the_list: u64, then_fence: u64) WriteError!void {
        const info = .{ structure.submit_info, 0, 0 } ++ .{0} ++ long(0) ++ long(0) ++ // waits for nothing
            .{1} ++ long(1) ++ long(the_list) ++ .{0} ++ long(0);
        try w.put(&(.{ number.queue_submit, 1 } ++ long(to_queue) ++ .{1} ++ long(1) ++ info ++ long(then_fence)));
    }

    /// Whether a fence is reached.
    pub fn reached(w: *Writer, of_device: u64, the_fence: u64) WriteError!void {
        try w.put(&(.{ number.get_fence_status, 1 } ++ long(of_device) ++ long(the_fence)));
    }

    /// Use a fence again.
    pub fn reset(w: *Writer, of_device: u64, the_fence: u64) WriteError!void {
        try w.put(&(.{ number.reset_fences, 1 } ++ long(of_device) ++ .{1} ++ long(1) ++ long(the_fence)));
    }

    /// A semaphore that counts up, from this value. Submissions wait for a value and set one.
    pub fn newTimeline(w: *Writer, of_device: u64, value: u64, id: u64) WriteError!void {
        const counts = 1;
        const how = .{ structure.semaphore_type_create_info, 0, 0, counts } ++ long(value);
        try w.create(number.create_semaphore, of_device, &(.{structure.semaphore_create_info} ++ long(1) ++ how ++ .{0}), id);
    }

    /// Which value it has.
    pub fn timeline(w: *Writer, of_device: u64, semaphore: u64) WriteError!void {
        try w.put(&(.{ number.get_semaphore_counter_value, 1 } ++ long(of_device) ++ long(semaphore) ++ long(1)));
    }

    /// Have the GPU do these lists when the semaphores have the values to wait for, and
    /// then set others. No fence.
    pub fn submitTimed(w: *Writer, to_queue: u64, lists: []const u64, waits: []const Point, sets: []const Point) WriteError!void {
        const start = w.len;
        errdefer w.len = start;
        const every_stage = 0x1_0000;
        try w.put(&(.{ number.queue_submit, 1 } ++ long(to_queue) ++ .{1} ++ long(1) ++ .{structure.submit_info} ++ long(1)));
        try w.put(&.{ structure.timeline_semaphore_submit_info, 0, 0 });
        for ([_][]const Point{ waits, sets }) |points| {
            try w.count(points.len);
            for (points) |p| try w.put(&long(p.value));
        }
        try w.count(waits.len);
        for (waits) |p| try w.put(&long(p.semaphore));
        try w.put(&long(waits.len));
        for (waits) |_| try w.put(&.{every_stage});
        try w.count(lists.len);
        for (lists) |list| try w.put(&long(list));
        try w.count(sets.len);
        for (sets) |p| try w.put(&long(p.semaphore));
        try w.put(&long(0));
    }

    /// How many there are, and that so many follow.
    fn count(w: *Writer, n: usize) WriteError!void {
        try w.put(&(.{@as(u32, @intCast(n))} ++ long(n)));
    }

    /// Take back what the lists of a pool have in them. The GPU is done with them.
    pub fn resetPool(w: *Writer, of_device: u64, pool: u64) WriteError!void {
        try w.put(&(.{ number.reset_command_pool, 1 } ++ long(of_device) ++ long(pool) ++ .{0}));
    }

    /// Give an object back, which nothing uses any more.
    pub fn giveBack(w: *Writer, of_device: u64, what: Thing, id: u64) WriteError!void {
        try w.put(&(.{ @backingInt(what), 1 } ++ long(of_device) ++ long(id) ++ long(0)));
    }

    /// Give a device back, which has no objects any more.
    pub fn closeDevice(w: *Writer, id: u64) WriteError!void {
        try w.put(&(.{ destroy_device, 1 } ++ long(id) ++ long(0)));
    }

    /// Any words, for tests.
    pub fn other(w: *Writer, list: []const u32) WriteError!void {
        try w.put(list);
    }
};

/// All of a picture of this size, as a viewport.
fn area(size: Size) [6]u32 {
    return .{ 0, 0, float(@floatFromInt(size.width)), float(@floatFromInt(size.height)), 0, float(1) };
}

fn float(x: f32) u32 {
    return @bitCast(x);
}

fn long(x: u64) [2]u32 {
    return .{ @truncate(x), @intCast(x >> 32) };
}

pub const ReadError = error{
    /// It ends before it is complete.
    CutShort,
    /// Not the answer to that command.
    OtherAnswer,
    /// Vulkan said no.
    Refused,
    /// It does not have what was asked for.
    Missing,
};

pub const Version = struct {
    major: u7,
    minor: u10,
    patch: u12,

    /// How many words of an answer it takes.
    pub const answer_words = 5;

    pub fn read(answer: []const u32) ReadError!Version {
        var r: Reader = .{ .rest = answer };
        try r.answerTo(number.enumerate_instance_version);
        if (try r.word() != 0) return error.Refused;
        try r.expect(1);
        return .from(try r.word());
    }

    fn from(v: u32) Version {
        return .{ .major = @truncate(v >> 22), .minor = @truncate(v >> 12), .patch = @truncate(v) };
    }
};

/// Takes an answer apart from the front.
const Reader = struct {
    rest: []const u32,

    fn take(r: *Reader, n: usize) ReadError![]const u32 {
        if (r.rest.len < n) return error.CutShort;
        defer r.rest = r.rest[n..];
        return r.rest[0..n];
    }

    fn word(r: *Reader) ReadError!u32 {
        return (try r.take(1))[0];
    }

    fn longWord(r: *Reader) ReadError!u64 {
        const two = try r.take(2);
        return @as(u64, two[1]) << 32 | two[0];
    }

    fn answerTo(r: *Reader, command: u32) ReadError!void {
        if (try r.word() != command) return error.OtherAnswer;
    }

    /// A number of 64 bits, such as a size, that can only be this one.
    fn expect(r: *Reader, x: u64) ReadError!void {
        if (!std.mem.eql(u32, try r.take(2), &long(x))) return error.Missing;
    }
};

/// The answer to a command that makes an object with this number.
pub const made_words = 6;
pub fn made(answer: []const u32, command: u32, id: u64) ReadError!void {
    var r: Reader = .{ .rest = answer };
    try r.answerTo(command);
    if (try r.word() != 0) return error.Refused;
    try r.expect(1);
    try r.expect(id);
}

/// The answer to `getQueue`, which can't be refused.
pub const queue_words = 5;
pub fn gotQueue(answer: []const u32, id: u64) ReadError!void {
    var r: Reader = .{ .rest = answer };
    try r.answerTo(number.get_device_queue_2);
    try r.expect(1);
    try r.expect(id);
}

/// The answer to a command that gives nothing back.
pub const done_words = 2;
pub fn done(answer: []const u32, command: u32) ReadError!void {
    var r: Reader = .{ .rest = answer };
    try r.answerTo(command);
    if (try r.word() != 0) return error.Refused;
}

/// The answer to `reached`.
pub const reached_words = 2;
pub fn isReached(answer: []const u32) ReadError!bool {
    var r: Reader = .{ .rest = answer };
    try r.answerTo(number.get_fence_status);
    return switch (try r.word()) {
        0 => true,
        1 => false,
        else => error.Refused,
    };
}

/// The answer to `giveBack` and `closeDevice`, which can't be refused.
pub const gone_words = 1;
pub fn gone(answer: []const u32, what: ?Thing) ReadError!void {
    var r: Reader = .{ .rest = answer };
    try r.answerTo(if (what) |x| @backingInt(x) else destroy_device);
}

/// The answer to `timeline`.
pub const timeline_words = 6;
pub fn timelineAt(answer: []const u32) ReadError!u64 {
    var r: Reader = .{ .rest = answer };
    try r.answerTo(number.get_semaphore_counter_value);
    if (try r.word() != 0) return error.Refused;
    try r.expect(1);
    return r.longWord();
}

/// The answer to `address`.
pub const address_words = 3;
pub fn addressOf(answer: []const u32) ReadError!u64 {
    var r: Reader = .{ .rest = answer };
    try r.answerTo(number.get_buffer_device_address);
    const at = try r.longWord();
    return if (at == 0) error.Missing else at;
}

/// The answer to `queues`.
pub const Queues = struct {
    pub fn answerWords(most: usize) usize {
        return 6 + 6 * most;
    }

    /// The first kind that can both draw and compute, if there is one. It can copy too,
    /// whether it says so or not.
    pub fn read(answer: []const u32, most: u32) ReadError!?u32 {
        const both: u32 = 1 | 2;
        var r: Reader = .{ .rest = answer };
        try r.answerTo(number.get_physical_device_queue_family_properties);
        try r.expect(1);
        const n = try r.word();
        if (most < n) return error.Missing;
        try r.expect(n);
        for (0..n) |i| {
            const family = try r.take(6);
            if (family[0] & both == both and family[1] != 0) return @intCast(i);
        }
        return null;
    }
};

/// The answer to `requirements` and to `imageRequirements`.
pub const Requirements = struct {
    len: u64,
    alignment: u64,
    /// A bit for each kind of memory that will do.
    kinds: u32,

    pub const answer_words = 8;

    pub fn read(answer: []const u32, command: u32) ReadError!Requirements {
        var r: Reader = .{ .rest = answer };
        try r.answerTo(command);
        try r.expect(1);
        return .{ .len = try r.longWord(), .alignment = try r.longWord(), .kinds = try r.word() };
    }
};

/// The answer to `memories`.
pub const Memories = struct {
    const most = 32;
    const most_heaps = 16;
    pub const answer_words = 1 + 2 + 1 + 2 + 2 * most + 1 + 2 + 3 * most_heaps;

    pub const Where = enum {
        /// The processor can see it too, through its cache, and neither side has to do
        /// something for the other to see what it wrote.
        both,
        /// The GPU's own.
        gpu,
    };

    /// The first of these kinds that is such memory.
    pub fn read(answer: []const u32, kinds: u32, where: Where) ReadError!?u32 {
        const own = 1;
        const visible = 2;
        const coherent = 4;
        const cached = 8;
        const all: u32 = switch (where) {
            .both => visible | coherent | cached,
            .gpu => own,
        };
        var r: Reader = .{ .rest = answer };
        try r.answerTo(number.get_physical_device_memory_properties);
        try r.expect(1);
        const n = try r.word();
        if (most < n) return error.Missing;
        try r.expect(most);
        const list = try r.take(2 * most);
        if (most_heaps < try r.word()) return error.Missing;
        try r.expect(most_heaps);
        _ = try r.take(3 * most_heaps);
        for (0..n) |i| {
            if (kinds >> @intCast(i) & 1 != 0 and list[2 * i] & all == all) return @intCast(i);
        }
        return null;
    }
};

/// The answer to `devices`.
pub const Devices = struct {
    pub fn answerWords(asked: usize) usize {
        return 7 + 2 * asked;
    }

    /// How many of these there are. If there are more GPUs than were asked for, it is
    /// all of them.
    pub fn read(answer: []const u32, ids: []const u64) ReadError!usize {
        const incomplete = 5;
        var r: Reader = .{ .rest = answer };
        try r.answerTo(number.enumerate_physical_devices);
        const result = try r.word();
        if (result != 0 and result != incomplete) return error.Refused;
        try r.expect(1);
        const n = try r.word();
        if (ids.len < n) return error.Missing;
        try r.expect(n);
        for (ids[0..n]) |id| try r.expect(id);
        return n;
    }
};

/// What a GPU is: the answer to `properties`.
pub const Properties = struct {
    version: Version,
    /// Those of PCI, for a GPU on PCI. Others have a number over 0xffff.
    vendor: u32,
    device: u32,
    kind: Kind,
    name_room: [name_bytes]u8,
    name_len: usize,

    pub const Kind = enum { other, integrated, discrete, virtual, processor };

    const name_bytes = 256;
    const uuid_bytes = 16;
    /// The limits, which are not read, and five words that are yes or no.
    const limits_words = 135;
    const flags_words = 5;
    pub const answer_words = 1 + 2 + 5 + (2 + name_bytes / 4) + (2 + uuid_bytes / 4) + limits_words + flags_words;

    pub fn read(answer: []const u32) ReadError!Properties {
        var r: Reader = .{ .rest = answer };
        try r.answerTo(number.get_physical_device_properties);
        try r.expect(1);
        const version: Version = .from(try r.word());
        _ = try r.word(); // the driver's version, each in its own way
        const vendor = try r.word();
        const device = try r.word();
        const what = try r.word();
        if (@typeInfo(Kind).@"enum".field_names.len <= what) return error.Missing;
        try r.expect(name_bytes);
        var p: Properties = .{ .version = version, .vendor = vendor, .device = device, .kind = @fromBackingInt(@as(@typeInfo(Kind).@"enum".tag_type, @intCast(what))), .name_room = undefined, .name_len = 0 };
        for (try r.take(name_bytes / 4), 0..) |w, i| std.mem.writeInt(u32, p.name_room[4 * i ..][0..4], w, .little);
        p.name_len = std.mem.indexOfScalar(u8, &p.name_room, 0) orelse return error.Missing;
        // It is to be printed.
        for (p.name_room[0..p.name_len]) |*c| if (c.* < ' ' or 0x7e < c.*) {
            c.* = '?';
        };
        try r.expect(uuid_bytes);
        _ = try r.take(uuid_bytes / 4 + limits_words);
        // Were the limits longer or shorter, something else would be here.
        for (try r.take(flags_words)) |w| if (1 < w) return error.Missing;
        return p;
    }

    pub fn name(p: *const Properties) []const u8 {
        return p.name_room[0..p.name_len];
    }
};

// ---- host tests ----

const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;
const expectError = std.testing.expectError;

test "commands" {
    var room: [13]u32 = undefined;
    var w: Writer = .{ .buffer = &room };
    try w.answersAt(7, 0x1_0000_1000, 0x2_0000_0100);
    try expectEqualSlices(u32, &.{ 178, 0, 1, 0, 7, 0x1000, 1, 0x100, 2 }, w.words());
    try w.version();
    try expectEqualSlices(u32, &.{ 137, 1, 1, 0 }, w.words()[9..]);
    try expectError(error.NoRoom, w.version());
    try expectError(error.NoRoom, w.other(&.{0}));
    try expectEqual(13, w.words().len);
    // One that fits only in part leaves nothing.
    var small: Writer = .{ .buffer = room[0..8] };
    try expectError(error.NoRoom, small.answersAt(1, 0, 0));
    try expectEqual(0, small.words().len);
}

test "commands for an instance" {
    var room: [64]u32 = undefined;
    var w: Writer = .{ .buffer = &room };
    try w.newInstance(0x5_0000_0001);
    // Its number, with an answer; the information is there: its structure's number,
    // no other structure, no flags; about the program: no names and versions, and
    // Vulkan 1.3; no layers and no extensions; no allocator; and room for the instance,
    // with its number.
    try expectEqualSlices(u32, &.{ 0, 1, 1, 0, 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x40_3000, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 1, 5 }, w.words());
    w.len = 0;
    try w.devices(1, &.{ 0x10, 0x2_0000_0011 });
    try expectEqualSlices(u32, &.{ 2, 1, 1, 0, 1, 0, 2, 2, 0, 0x10, 0, 0x11, 2 }, w.words());
    w.len = 0;
    try w.properties(0x3_0000_0010);
    try expectEqualSlices(u32, &.{ 6, 1, 0x10, 3, 1, 0 }, w.words());
    // One that fits only in part leaves nothing.
    var small: Writer = .{ .buffer = room[0..12] };
    try expectError(error.NoRoom, small.devices(1, &.{ 1, 2 }));
    try expectEqual(0, small.words().len);
}

test "the instance" {
    const good = [_]u32{ 0, 0, 1, 0, 7, 2 };
    const id = 0x2_0000_0007;
    try made(&good, 0, id);
    try expectEqual(good.len, made_words);
    for (0..good.len) |n| try expectError(error.CutShort, made(good[0..n], 0, id));
    try expectError(error.Missing, made(&good, 0, 7));
    try expectError(error.OtherAnswer, made(&.{ 1, 0, 1, 0, 7, 2 }, 0, id));
    try expectError(error.Refused, made(&.{ 0, 0xffff_fffd, 1, 0, 7, 2 }, 0, id));
    try expectError(error.Missing, made(&.{ 0, 0, 0, 0, 7, 2 }, 0, id));
}

test "commands for a device" {
    var room: [18 * 64]u32 = undefined;
    // Each with the words it has to have. IDs have a high half too.
    const gpu = 0x1_0000_0010;
    const dev = 0x2_0000_0020;
    const Case = struct { []const u32, WriteError!void };
    var w: [18]Writer = undefined;
    for (&w, 0..) |*x, i| x.* = .{ .buffer = room[i * 64 ..][0..64] };
    const cases = [_]Case{
        .{ &.{ 7, 1, 0x10, 1, 1, 0, 3, 3, 0 }, w[0].queues(gpu, 3) },
        .{ &.{ 8, 1, 0x10, 1, 1, 0, 32, 0, 16, 0 }, w[1].memories(gpu) },
        // Addresses of buffers, pictures without render passes, semaphores that count, and
        // numbers of corners; one kind of queue, one of it with priority 1.0; no layers,
        // extensions, other features.
        .{ &.{ 11, 1, 0x10, 1, 1, 0, 3, 1, 0, 1000257000, 1, 0, 1000044003, 1, 0, 1000207000, 1, 0, 1000063000, 0, 0, 1, 1, 1, 1, 0, 0, 0, 1, 1, 0, 2, 0, 0, 0, 5, 1, 1, 0, 0x3f80_0000, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0x20, 2 }, w[2].newDevice(gpu, 5, dev) },
        .{ &.{ 155, 1, 0x20, 2, 1, 0, 1000145003, 1, 0, 1000384005, 0, 0, 1, 0, 5, 0, 1, 0, 0x30, 3 }, w[3].getQueue(dev, 5, 0x3_0000_0030) },
        .{ &.{ 50, 1, 0x20, 2, 1, 0, 12, 0, 0, 0, 0x1000, 9, 0x2_0022, 0, 0, 0, 0, 0, 0, 1, 0, 0x40, 4 }, w[4].newBuffer(dev, 0x9_0000_1000, 0x4_0000_0040) },
        .{ &.{ 30, 1, 0x20, 2, 0x40, 4, 1, 0 }, w[5].requirements(dev, 0x4_0000_0040) },
        .{ &.{ 21, 1, 0x20, 2, 1, 0, 5, 1, 0, 1000060000, 0, 0, 2, 0, 0x1000, 9, 6, 0, 0, 1, 0, 0x50, 5 }, w[6].newMemory(dev, 0x9_0000_1000, 6, 0x5_0000_0050) },
        .{ &.{ 28, 1, 0x20, 2, 0x40, 4, 0x50, 5, 0, 0 }, w[7].bind(dev, 0x4_0000_0040, 0x5_0000_0050) },
        .{ &.{ 85, 1, 0x20, 2, 1, 0, 39, 0, 0, 2, 5, 0, 0, 1, 0, 0x60, 6 }, w[8].newPool(dev, 5, 0x6_0000_0060) },
        .{ &.{ 88, 1, 0x20, 2, 1, 0, 40, 0, 0, 0x60, 6, 0, 1, 1, 0, 0x70, 7 }, w[9].newList(dev, 0x6_0000_0060, 0x7_0000_0070) },
        .{ &.{ 35, 1, 0x20, 2, 1, 0, 8, 0, 0, 0, 0, 0, 1, 0, 0x80, 8 }, w[10].newFence(dev, 0x8_0000_0080) },
        .{ &.{ 18, 1, 0x30, 3, 1, 1, 0, 4, 0, 0, 0, 0, 0, 0, 0, 1, 1, 0, 0x70, 7, 0, 0, 0, 0x80, 8 }, w[11].submit(0x3_0000_0030, 0x7_0000_0070, 0x8_0000_0080) },
        .{ &.{ 38, 1, 0x20, 2, 0x80, 8 }, w[12].reached(dev, 0x8_0000_0080) },
        .{ &.{ 37, 1, 0x20, 2, 1, 1, 0, 0x80, 8 }, w[13].reset(dev, 0x8_0000_0080) },
        .{ &.{ 175, 1, 0x20, 2, 1, 0, 1000244001, 0, 0, 0x40, 4 }, w[14].address(dev, 0x4_0000_0040) },
        .{ &.{ 59, 1, 0x20, 2, 1, 0, 16, 0, 0, 0, 12, 0, 3, 0, 7, 8, 9, 0, 0, 1, 0, 0x90, 9 }, w[15].newShader(dev, &.{ 7, 8, 9 }, 0x9_0000_0090) },
        // No sets of descriptors; one range, of the program for computing, from 0.
        .{ &.{ 68, 1, 0x20, 2, 1, 0, 30, 0, 0, 0, 0, 0, 0, 1, 1, 0, 0x20, 0, 16, 0, 0, 1, 0, 0xa0, 10 }, w[16].newLayout(dev, .computing, 16, 0xa_0000_00a0) },
        // No cache, one; the program: its shader, "main" with 5 bytes, no constants; its
        // layout; made from no other.
        .{ &.{ 66, 1, 0x20, 2, 0, 0, 1, 1, 0, 29, 0, 0, 0, 18, 0, 0, 0, 0x20, 0x90, 9, 5, 0, 0x6e69616d, 0, 0, 0, 0xa0, 10, 0, 0, 0, 0, 0, 1, 0, 0xb0, 11 }, w[17].newComputePipeline(dev, 0x9_0000_0090, 0xa_0000_00a0, 0xb_0000_00b0) },
    };
    for (cases, w[0..cases.len]) |c, *x| {
        try c[1];
        try expectEqualSlices(u32, c[0], x.words());
    }
    // One that fits only in part leaves nothing.
    var small: Writer = .{ .buffer = room[0..15] };
    try expectError(error.NoRoom, small.newFence(dev, 1));
    try expectError(error.NoRoom, small.newShader(dev, &.{ 1, 2, 3 }, 1));
    // Also where only the program does not fit, but what follows it would.
    small.buffer = room[0..21];
    try expectError(error.NoRoom, small.newShader(dev, &.{ 1, 2, 3, 4, 5, 6, 7, 8 }, 1));
    small.buffer = room[0..15];
    try expectError(error.NoRoom, small.give(1, 2, .computing, &.{ 1, 2, 3, 4, 5 }));
    try expectEqual(0, small.words().len);
}

test "a list" {
    var room: [64]u32 = undefined;
    var w: Writer = .{ .buffer = &room };
    const id = 0x7_0000_0070;
    try w.begin(id);
    try expectEqualSlices(u32, &.{ 90, 1, 0x70, 7, 1, 0, 42, 0, 0, 1, 0, 0 }, w.words());
    w.len = 0;
    try w.fill(id, 0x4_0000_0040, 0x1_0000_2000, 0x2_0000_3000, 0xcafe);
    try expectEqualSlices(u32, &.{ 118, 0, 0x70, 7, 0x40, 4, 0x2000, 1, 0x3000, 2, 0xcafe }, w.words());
    w.len = 0;
    try w.forProcessor(id, .copies);
    try expectEqualSlices(u32, &.{ 126, 0, 0x70, 7, 0x1000, 0x4000, 0, 1, 1, 0, 46, 0, 0, 0x1000, 0x2000, 0, 0, 0, 0, 0, 0 }, w.words());
    w.len = 0;
    try w.forProcessor(id, .computing);
    try expectEqualSlices(u32, &.{ 126, 0, 0x70, 7, 0x800, 0x4000, 0, 1, 1, 0, 46, 0, 0, 0x40, 0x2000, 0, 0, 0, 0, 0, 0 }, w.words());
    w.len = 0;
    try w.use(id, .computing, 0xb_0000_00b0);
    try expectEqualSlices(u32, &.{ 93, 0, 0x70, 7, 1, 0xb0, 11 }, w.words());
    w.len = 0;
    try w.give(id, 0xa_0000_00a0, .computing, &.{ 5, 6, 7 });
    try expectEqualSlices(u32, &.{ 132, 0, 0x70, 7, 0xa0, 10, 0x20, 0, 12, 12, 0, 5, 6, 7 }, w.words());
    w.len = 0;
    try w.compute(id, 32);
    try expectEqualSlices(u32, &.{ 110, 0, 0x70, 7, 32, 1, 1 }, w.words());
    w.len = 0;
    try w.end(id);
    try expectEqualSlices(u32, &.{ 91, 1, 0x70, 7 }, w.words());
}

test "commands for pictures" {
    var room: [256]u32 = undefined;
    var w: Writer = .{ .buffer = &room };
    const dev = 0x2_0000_0020;
    const list = 0x7_0000_0070;
    const image = 0xc_0000_00c0;
    const view = 0xd_0000_00d0;
    const size: Size = .{ .width = 128, .height = 64 };
    try w.newImage(dev, size, .linear, image);
    // Flat, blue green red alpha, 128 x 64 x 1; one size, one layer, one sample, laid out
    // as the GPU likes; copied from and drawn into; one queue; in no layout yet.
    try expectEqualSlices(u32, &.{ 54, 1, 0x20, 2, 1, 0, 14, 0, 0, 0, 1, 44, 128, 64, 1, 1, 1, 1, 0, 0x11, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0xc0, 12 }, w.words());
    w.len = 0;
    try w.imageRequirements(dev, image);
    try expectEqualSlices(u32, &.{ 31, 1, 0x20, 2, 0xc0, 12, 1, 0 }, w.words());
    w.len = 0;
    try w.bindImage(dev, image, 0x5_0000_0050);
    try expectEqualSlices(u32, &.{ 29, 1, 0x20, 2, 0xc0, 12, 0x50, 5, 0, 0 }, w.words());
    w.len = 0;
    try w.newView(dev, image, .linear, view);
    try expectEqualSlices(u32, &.{ 57, 1, 0x20, 2, 1, 0, 15, 0, 0, 0, 0xc0, 12, 1, 44, 0, 0, 0, 0, 1, 0, 1, 0, 1, 0, 0, 1, 0, 0xd0, 13 }, w.words());
    w.len = 0;
    try w.newLayout(dev, .pictures, 24, 0xa_0000_00a0);
    try expectEqualSlices(u32, &.{ 68, 1, 0x20, 2, 1, 0, 30, 0, 0, 0, 0, 0, 0, 1, 1, 0, 1, 0, 24, 0, 0, 1, 0, 0xa0, 10 }, w.words());
    w.len = 0;
    const corner: Program = .{ .shader = 0x9_0000_0090, .start = "corner" };
    const pixel: Program = .{ .shader = 0x9_0000_0090, .start = "pixel" };
    try w.newPicturePipeline(dev, corner, pixel, 0xa_0000_00a0, size, .linear, 0xb_0000_00b0);
    try expectEqualSlices(u32, &([_]u32{ 65, 1, 0x20, 2, 0, 0, 1, 1, 0 } ++
        // For one picture of that format, without depth and stencil.
        [_]u32{ 28, 1, 0, 1000044002, 0, 0, 0, 1, 1, 0, 44, 0, 0, 0 } ++
        // Two programs: "corner", 7 bytes with the 0, and "pixel", 6.
        [_]u32{ 2, 2, 0 } ++
        [_]u32{ 18, 0, 0, 0, 1, 0x90, 9, 7, 0, 0x6e72_6f63, 0x7265, 0, 0 } ++
        [_]u32{ 18, 0, 0, 0, 0x10, 0x90, 9, 6, 0, 0x6578_6970, 0x6c, 0, 0 } ++
        [_]u32{ 1, 0, 19, 0, 0, 0, 0, 0, 0, 0, 0, 0 } ++
        [_]u32{ 1, 0, 20, 0, 0, 0, 3, 0 } ++
        [_]u32{ 0, 0 } ++
        // 0, 0, 128.0, 64.0, 0, 1.0; and that no pixel is outside.
        [_]u32{ 1, 0, 22, 0, 0, 0, 1, 1, 0, 0, 0, 0x4300_0000, 0x4280_0000, 0, 0x3f80_0000, 1, 1, 0, 0, 0, 128, 64 } ++
        [_]u32{ 1, 0, 23, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x3f80_0000 } ++
        [_]u32{ 1, 0, 24, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0 } ++
        [_]u32{ 0, 0 } ++
        [_]u32{ 1, 0, 26, 0, 0, 0, 0, 0, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0xf, 4, 0, 0, 0, 0, 0 } ++
        [_]u32{ 0, 0 } ++
        // Its layout, no render pass, made from no other.
        [_]u32{ 0xa0, 10, 0, 0, 0, 0, 0, 0 } ++
        [_]u32{ 0, 0, 1, 0, 0xb0, 11 }), w.words());
    const pipeline_words = w.len;
    for (0..pipeline_words) |n| {
        var small: Writer = .{ .buffer = room[0..n] };
        try expectError(error.NoRoom, small.newPicturePipeline(dev, corner, pixel, 2, size, .linear, 3));
        try expectEqual(0, small.words().len);
    }

    w.len = 0;
    try w.toDraw(list, image);
    try expectEqualSlices(u32, &.{ 126, 0, 0x70, 7, 1, 0x400, 0, 0, 0, 0, 0, 0, 0, 1, 1, 0, 45, 0, 0, 0, 0x100, 0, 2, 0xffff_ffff, 0xffff_ffff, 0xc0, 12, 1, 0, 1, 0, 1 }, w.words());
    w.len = 0;
    try w.toCopyFrom(list, image);
    try expectEqualSlices(u32, &.{ 126, 0, 0x70, 7, 0x400, 0x1000, 0, 0, 0, 0, 0, 0, 0, 1, 1, 0, 45, 0, 0, 0x100, 0x800, 2, 6, 0xffff_ffff, 0xffff_ffff, 0xc0, 12, 1, 0, 1, 0, 1 }, w.words());
    w.len = 0;
    try w.use(list, .pictures, 0xb_0000_00b0);
    try expectEqualSlices(u32, &.{ 93, 0, 0x70, 7, 0, 0xb0, 11 }, w.words());
    w.len = 0;
    try w.give(list, 0xa_0000_00a0, .pictures, &.{ 5, 6 });
    try expectEqualSlices(u32, &.{ 132, 0, 0x70, 7, 0xa0, 10, 1, 0, 8, 8, 0, 5, 6 }, w.words());
    w.len = 0;
    try w.beginPicture(list, view, size, .{ 0, 0.5, 1, 2 });
    // All of it, one layer; one picture: no other to resolve into, filled first and kept.
    try expectEqualSlices(u32, &.{ 213, 0, 0x70, 7, 1, 0, 1000044000, 0, 0, 0, 0, 0, 128, 64, 1, 0, 1, 1, 0, 1000044001, 0, 0, 0xd0, 13, 2, 0, 0, 0, 0, 1, 0, 0, 0, 4, 0, 0, 0x3f00_0000, 0x3f80_0000, 0x4000_0000, 0, 0, 0, 0 }, w.words());
    w.len = 0;
    try w.draw(list, 3, 1, 0, 0);
    try expectEqualSlices(u32, &.{ 106, 0, 0x70, 7, 3, 1, 0, 0 }, w.words());
    w.len = 0;
    try w.endPicture(list);
    try expectEqualSlices(u32, &.{ 214, 0, 0x70, 7 }, w.words());
    w.len = 0;
    try w.copyImage(list, image, size, 0x4_0000_0040, 0x1_0000_2000);
    try expectEqualSlices(u32, &.{ 116, 0, 0x70, 7, 0xc0, 12, 6, 0x40, 4, 1, 1, 0, 0x2000, 1, 0, 0, 1, 0, 0, 1, 0, 0, 0, 128, 64, 1 }, w.words());
}

test "a text" {
    var room: [8]u32 = @splat(0xffff_ffff);
    for ([_]struct { []const u8, []const u32 }{
        .{ "main", &.{ 5, 0, 0x6e69_616d, 0 } },
        .{ "abc", &.{ 4, 0, 0x63_6261 } },
        .{ "", &.{ 1, 0, 0 } },
    }) |c| {
        var w: Writer = .{ .buffer = &room };
        try w.text(c[0]);
        try expectEqualSlices(u32, c[1], w.words());
        var small: Writer = .{ .buffer = room[0 .. c[1].len - 1] };
        try expectError(error.NoRoom, small.text(c[0]));
    }
}

test "a pipeline without a size, in sRGB" {
    const dev = 0x2_0000_0020;
    const list = 0x7_0000_0070;
    var room: [256]u32 = undefined;
    var w: Writer = .{ .buffer = &room };
    try w.newPicturePipeline(dev, .{ .shader = 0x9_0000_0090, .start = "vertexMain" }, .{ .shader = 0x8_0000_0080, .start = "p" }, 0xa_0000_00a0, null, .srgb, 0xb_0000_00b0);
    try expectEqualSlices(u32, &([_]u32{ 65, 1, 0x20, 2, 0, 0, 1, 1, 0 } ++
        [_]u32{ 28, 1, 0, 1000044002, 0, 0, 0, 1, 1, 0, 50, 0, 0, 0 } ++
        [_]u32{ 2, 2, 0 } ++
        [_]u32{ 18, 0, 0, 0, 1, 0x90, 9, 11, 0, 0x7472_6576, 0x614d_7865, 0x6e69, 0, 0 } ++
        [_]u32{ 18, 0, 0, 0, 0x10, 0x80, 8, 2, 0, 0x70, 0, 0 } ++
        [_]u32{ 1, 0, 19, 0, 0, 0, 0, 0, 0, 0, 0, 0 } ++
        [_]u32{ 1, 0, 20, 0, 0, 0, 3, 0 } ++
        [_]u32{ 0, 0 } ++
        // One viewport and one scissor, which are not said here.
        [_]u32{ 1, 0, 22, 0, 0, 0, 1, 0, 0, 1, 0, 0 } ++
        [_]u32{ 1, 0, 23, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x3f80_0000 } ++
        [_]u32{ 1, 0, 24, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0 } ++
        [_]u32{ 0, 0 } ++
        [_]u32{ 1, 0, 26, 0, 0, 0, 0, 0, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0xf, 4, 0, 0, 0, 0, 0 } ++
        [_]u32{ 1, 0, 27, 0, 0, 0, 2, 2, 0, 0, 1 } ++
        [_]u32{ 0xa0, 10, 0, 0, 0, 0, 0, 0 } ++
        [_]u32{ 0, 0, 1, 0, 0xb0, 11 }), w.words());

    w.len = 0;
    try w.within(list, .{ .width = 128, .height = 64 });
    try expectEqualSlices(u32, &.{ 94, 0, 0x70, 7, 0, 1, 1, 0, 0, 0, 0x4300_0000, 0x4280_0000, 0, 0x3f80_0000, 95, 0, 0x70, 7, 0, 1, 1, 0, 0, 0, 128, 64 }, w.words());
    w.len = 0;
    try w.draw(list, 6, 2, 9, 4);
    try expectEqualSlices(u32, &.{ 106, 0, 0x70, 7, 6, 2, 9, 4 }, w.words());
    w.len = 0;
    try w.newImage(dev, .{ .width = 128, .height = 64 }, .srgb, 0xc_0000_00c0);
    try expectEqual(50, w.words()[11]);
    w.len = 0;
    try w.newView(dev, 0xc_0000_00c0, .srgb, 0xd_0000_00d0);
    try expectEqual(50, w.words()[13]);
}

test "semaphores that count, and giving back" {
    const dev = 0x2_0000_0020;
    var room: [128]u32 = undefined;
    var w: Writer = .{ .buffer = &room };
    try w.newTimeline(dev, 0x5_0000_0006, 0xe_0000_00e0);
    try expectEqualSlices(u32, &.{ 40, 1, 0x20, 2, 1, 0, 9, 1, 0, 1000207002, 0, 0, 1, 6, 5, 0, 0, 0, 1, 0, 0xe0, 14 }, w.words());
    w.len = 0;
    try w.timeline(dev, 0xe_0000_00e0);
    try expectEqualSlices(u32, &.{ 172, 1, 0x20, 2, 0xe0, 14, 1, 0 }, w.words());
    w.len = 0;
    const sets = [_]Point{ .{ .semaphore = 0xe_0000_00e0, .value = 0x1_0000_0002 }, .{ .semaphore = 0xf_0000_00f0, .value = 3 } };
    try w.submitTimed(0x3_0000_0030, &.{ 0x7_0000_0070, 0x7_0000_0071 }, &.{.{ .semaphore = 0xd_0000_00d0, .value = 4 }}, &sets);
    try expectEqualSlices(u32, &([_]u32{ 18, 1, 0x30, 3, 1, 1, 0, 4, 1, 0 } ++
        // The values: one to wait for, two to set.
        [_]u32{ 1000207003, 0, 0, 1, 1, 0, 4, 0, 2, 2, 0, 2, 1, 3, 0 } ++
        // Whose they are, with all stages waiting; and the lists.
        [_]u32{ 1, 1, 0, 0xd0, 13, 1, 0, 0x1_0000, 2, 2, 0, 0x70, 7, 0x71, 7, 2, 2, 0, 0xe0, 14, 0xf0, 15 } ++
        [_]u32{ 0, 0 }), w.words());
    for (0..w.len) |n| {
        var small: Writer = .{ .buffer = room[0..n] };
        try expectError(error.NoRoom, small.submitTimed(1, &.{ 2, 3 }, &sets, &sets));
        try expectEqual(0, small.words().len);
    }
    w.len = 0;
    try w.submitTimed(0x3_0000_0030, &.{}, &.{}, &.{});
    try expectEqualSlices(u32, &.{ 18, 1, 0x30, 3, 1, 1, 0, 4, 1, 0, 1000207003, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, w.words());
    w.len = 0;
    try w.resetPool(dev, 0x6_0000_0060);
    try expectEqualSlices(u32, &.{ 87, 1, 0x20, 2, 0x60, 6, 0 }, w.words());
    w.len = 0;
    try w.giveBack(dev, .view, 0xd_0000_00d0);
    try w.closeDevice(dev);
    try expectEqualSlices(u32, &.{ 58, 1, 0x20, 2, 0xd0, 13, 0, 0, 12, 1, 0x20, 2, 0, 0 }, w.words());

    try gone(&.{58}, .view);
    try gone(&.{12}, null);
    try expectError(error.OtherAnswer, gone(&.{55}, .view));
    try expectError(error.CutShort, gone(&.{}, .view));
    try expectEqual(0x1_0000_0002, try timelineAt(&.{ 172, 0, 1, 0, 2, 1 }));
    try expectError(error.Refused, timelineAt(&.{ 172, 0xffff_fffc, 1, 0, 2, 1 }));
    try expectError(error.Missing, timelineAt(&.{ 172, 0, 0, 0, 2, 1 }));
    try expectError(error.OtherAnswer, timelineAt(&.{ 38, 0, 1, 0, 2, 1 }));
    for (0..timeline_words) |n| try expectError(error.CutShort, timelineAt((&[_]u32{ 172, 0, 1, 0, 2, 1 })[0..n]));
}

test "answers of a device" {
    const id = 0x3_0000_0030;
    try gotQueue(&.{ 155, 1, 0, 0x30, 3 }, id);
    try expectError(error.OtherAnswer, gotQueue(&.{ 154, 1, 0, 0x30, 3 }, id));
    try expectError(error.Missing, gotQueue(&.{ 155, 0, 0, 0x30, 3 }, id));
    try expectError(error.Missing, gotQueue(&.{ 155, 1, 0, 0x30, 0 }, id));
    try expectError(error.CutShort, gotQueue(&.{ 155, 1, 0, 0x30 }, id));

    try done(&.{ 18, 0 }, 18);
    try expectError(error.Refused, done(&.{ 18, 1 }, 18));
    try expectError(error.OtherAnswer, done(&.{ 28, 0 }, 18));
    try expectError(error.CutShort, done(&.{18}, 18));

    try expectEqual(true, try isReached(&.{ 38, 0 }));
    try expectEqual(false, try isReached(&.{ 38, 1 }));
    // The GPU was lost.
    try expectError(error.Refused, isReached(&.{ 38, 0xffff_fffc }));
    try expectError(error.OtherAnswer, isReached(&.{ 37, 0 }));
    try expectError(error.CutShort, isReached(&.{38}));

    try expectEqual(0x4_0000_1000, try addressOf(&.{ 175, 0x1000, 4 }));
    try expectError(error.Missing, addressOf(&.{ 175, 0, 0 }));
    try expectError(error.OtherAnswer, addressOf(&.{ 174, 0x1000, 4 }));
    for (0..address_words) |n| try expectError(error.CutShort, addressOf((&[_]u32{ 175, 0x1000, 4 })[0..n]));

    const needs = [_]u32{ 30, 1, 0, 0x1000, 2, 0x100, 3, 0x81 };
    try expectEqual(needs.len, Requirements.answer_words);
    try expectEqual(Requirements{ .len = 0x2_0000_1000, .alignment = 0x3_0000_0100, .kinds = 0x81 }, try Requirements.read(&needs, 30));
    for (0..needs.len) |n| try expectError(error.CutShort, Requirements.read(needs[0..n], 30));
    try expectError(error.OtherAnswer, Requirements.read(&needs, 31));
    try expectError(error.Missing, Requirements.read(&.{ 30, 0, 0, 0, 0, 0, 0, 0 }, 30));
}

test "kinds of queues" {
    // One for pictures only, one for both without queues, one for computing only, and
    // one for both.
    const good = [_]u32{ 7, 1, 0, 4, 4, 0 } ++ [_]u32{ 5, 1, 0, 1, 1, 1 } ++ [_]u32{ 3, 0, 0, 1, 1, 1 } ++ [_]u32{ 6, 4, 64, 1, 1, 1 } ++ [_]u32{ 7, 1, 64, 1, 1, 1 };
    try expectEqual(good.len, Queues.answerWords(4));
    try expectEqual(3, try Queues.read(&good, 4));
    try expectEqual(3, try Queues.read(&good, 16));
    for (0..good.len) |n| try expectError(error.CutShort, Queues.read(good[0..n], 4));
    var none = good;
    none[24] = 0x22;
    try expectEqual(null, try Queues.read(&none, 4));
    try expectError(error.Missing, Queues.read(&good, 3));
    for ([_]struct { usize, u32, ReadError }{ .{ 0, 8, error.OtherAnswer }, .{ 1, 0, error.Missing }, .{ 4, 2, error.Missing } }) |b| {
        var a = good;
        a[b[0]] = b[1];
        try expectError(b[2], Queues.read(&a, 4));
    }
}

test "kinds of memory" {
    var good: [Memories.answer_words]u32 = @splat(0);
    @memcpy(good[0..6], &[_]u32{ 8, 1, 0, 4, 32, 0 });
    // The GPU's own; seen, but not through the cache; with it but not coherent; all.
    for ([_]u32{ 1, 6, 0xa, 0xe, 0xe }, 0..) |flags, i| good[6 + 2 * i] = flags;
    @memcpy(good[70..73], &[_]u32{ 2, 16, 0 });
    try expectEqual(3, try Memories.read(&good, 0xffff_ffff, .both));
    try expectEqual(0, try Memories.read(&good, 0xffff_ffff, .gpu));
    try expectEqual(null, try Memories.read(&good, 0xffff_fffe, .gpu));
    // Not one that will do, and one behind the last.
    try expectEqual(null, try Memories.read(&good, 0xffff_fff7, .both));
    for (0..good.len) |n| try expectError(error.CutShort, Memories.read(good[0..n], 0xffff_ffff, .both));
    for ([_]struct { usize, u32, ReadError }{ .{ 0, 7, error.OtherAnswer }, .{ 1, 0, error.Missing }, .{ 3, 33, error.Missing }, .{ 4, 31, error.Missing }, .{ 70, 17, error.Missing }, .{ 71, 15, error.Missing } }) |b| {
        var a = good;
        a[b[0]] = b[1];
        try expectError(b[2], Memories.read(&a, 0xffff_ffff, .both));
    }
}

test "the GPUs" {
    const ids = [_]u64{ 0x10, 0x11, 0x12 };
    const good = [_]u32{ 2, 0, 1, 0, 2, 2, 0, 0x10, 0, 0x11, 0 };
    try expectEqual(good.len, Devices.answerWords(2));
    try expectEqual(2, try Devices.read(&good, &ids));
    // More than were asked for.
    var more = good;
    more[1] = 5;
    try expectEqual(2, try Devices.read(&more, ids[0..2]));
    for (0..good.len) |n| try expectError(error.CutShort, Devices.read(good[0..n], &ids));
    // None.
    try expectEqual(0, try Devices.read(&.{ 2, 0, 1, 0, 0, 0, 0 }, &ids));
    // More than there is room for, another number of numbers, another GPU.
    try expectError(error.Missing, Devices.read(&good, ids[0..1]));
    const Bad = struct { usize, u32, ReadError };
    for ([_]Bad{
        .{ 0, 6, error.OtherAnswer },
        .{ 1, 0xffff_ffff, error.Refused },
        .{ 1, 1, error.Refused },
        .{ 2, 0, error.Missing },
        .{ 4, 3, error.Missing },
        .{ 4, 0xffff_ffff, error.Missing },
        .{ 5, 1, error.Missing },
        .{ 6, 1, error.Missing },
        .{ 9, 0x12, error.Missing },
        .{ 10, 1, error.Missing },
    }) |b| {
        var a = good;
        a[b[0]] = b[1];
        try expectError(b[2], Devices.read(&a, &ids));
    }
}

test "what a GPU is" {
    var good: [Properties.answer_words]u32 = @splat(0x4000);
    @memcpy(good[0..10], &[_]u32{ 6, 1, 0, 1 << 22 | 4 << 12 | 9, 77, 0x1002, 0x743f, 2, 256, 0 });
    @memset(good[10..74], 0);
    good[10] = std.mem.readInt(u32, "A \nB", .little);
    good[11] = 'C';
    @memcpy(good[74..76], &[_]u32{ 16, 0 });
    @memcpy(good[good.len - 5 ..], &[_]u32{ 1, 0, 1, 0, 1 });
    const p = try Properties.read(&good);
    try expectEqual(Version{ .major = 1, .minor = 4, .patch = 9 }, p.version);
    try expectEqual(0x1002, p.vendor);
    try expectEqual(0x743f, p.device);
    try expectEqual(.discrete, p.kind);
    try std.testing.expectEqualStrings("A ?BC", p.name());
    for (0..good.len) |n| try expectError(error.CutShort, Properties.read(good[0..n]));
    const Bad = struct { usize, u32, ReadError };
    for ([_]Bad{
        .{ 0, 2, error.OtherAnswer },
        .{ 1, 0, error.Missing },
        .{ 7, 5, error.Missing },
        .{ 7, 0xffff_ffff, error.Missing },
        .{ 8, 255, error.Missing },
        .{ 74, 17, error.Missing },
        .{ good.len - 5, 2, error.Missing },
        .{ good.len - 1, 2, error.Missing },
    }) |b| {
        var a = good;
        a[b[0]] = b[1];
        try expectError(b[2], Properties.read(&a));
    }
    // A name without an end.
    @memset(good[10..74], 0x4141_4141);
    try expectError(error.Missing, Properties.read(&good));
}

test "the version" {
    const good = [_]u32{ 137, 0, 1, 0, 1 << 22 | 4 << 12 | 308 };
    try expectEqual(Version{ .major = 1, .minor = 4, .patch = 308 }, try Version.read(&good));
    for (0..good.len) |n| try expectError(error.CutShort, Version.read(good[0..n]));
    const Bad = struct { usize, u32, ReadError };
    for ([_]Bad{
        .{ 0, 178, error.OtherAnswer },
        .{ 0, 0xa5a5_a5a5, error.OtherAnswer },
        .{ 1, 0xffff_ffff, error.Refused },
        .{ 1, 1, error.Refused },
        .{ 2, 0, error.Missing },
        .{ 3, 1, error.Missing },
    }) |b| {
        var a = good;
        a[b[0]] = b[1];
        try expectError(b[2], Version.read(&a));
    }
}
