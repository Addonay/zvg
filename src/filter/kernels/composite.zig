//! Port of filtra_kernels/src/composite.rs: `feComposite`.

const simd = @import("simd.zig");
const types = @import("../types.zig");
const arithmetic_kernel = @import("arithmetic.zig");

const U16x16 = simd.U16x16;
const Source = simd.Source;
const Target = simd.Target;
const CompositeOperator = types.CompositeOperator;

/// `feComposite`.
pub fn composite(src: Source, backdrop: Source, dst: Target, operator: CompositeOperator) void {
    const inputs = [2]Source{ src, backdrop };

    switch (operator) {
        .lighter => lighter(inputs, dst),
        .arithmetic => |k| arithmetic_kernel.arithmetic(inputs, dst, .{ k.k1, k.k2, k.k3, k.k4 }),
        else => porterDuff(inputs, dst, operator),
    }
}

fn lighter(inputs: [2]Source, dst: Target) void {
    var it: simd.PixelChunks(2) = .init(inputs, dst);
    while (it.next()) |item| {
        const s: simd.U8x32 = simd.loadBytes(item.inputs[0]);
        const b: simd.U8x32 = simd.loadBytes(item.inputs[1]);
        item.output.* = s +| b;
    }
}

fn porterDuff(inputs: [2]Source, dst: Target, operator: CompositeOperator) void {
    var it: simd.PixelChunks(2) = .init(inputs, dst);
    while (it.next()) |item| {
        const source = simd.Wide.load(item.inputs[0]);
        const backdrop = simd.Wide.load(item.inputs[1]);
        simd.combine(source, backdrop, operator, term).store(item.output);
    }
}

/// The Porter-Duff term of `operator`, for the lanes of one channel.
fn term(operator: CompositeOperator, cs: U16x16, sa: U16x16, cb: U16x16, ba: U16x16) U16x16 {
    const one: U16x16 = @splat(255);
    return switch (operator) {
        .in => simd.div255(cs *% ba),
        .out => simd.div255(cs *% (one -% ba)),
        .atop => simd.div255(cs *% ba +% cb *% (one -% sa)),
        .xor => simd.div255(cs *% (one -% ba) +% cb *% (one -% sa)),
        else => simd.sourceOver({}, cs, sa, cb, ba),
    };
}
