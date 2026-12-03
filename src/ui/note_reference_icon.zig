//! Native mask geometry pre-flattened from assets/note_reference.svg with Zenit gen_svg_assets (id 60024).
const icon_ir = @import("icon_ir");

pub const asset: icon_ir.Asset = blk: {
    const s0_c0_pts = [_]icon_ir.Point{
        .{ .x = 9, .y = 21 },
        .{ .x = 6, .y = 21 },
        .{ .x = 5.234633, .y = 20.84776 },
        .{ .x = 4.5857863, .y = 20.414213 },
        .{ .x = 4.1522408, .y = 19.765366 },
        .{ .x = 4, .y = 19 },
        .{ .x = 4, .y = 5 },
        .{ .x = 4.1522408, .y = 4.234633 },
        .{ .x = 4.585787, .y = 3.5857863 },
        .{ .x = 5.234633, .y = 3.152241 },
        .{ .x = 6, .y = 3 },
        .{ .x = 13, .y = 3 },
        .{ .x = 17, .y = 7 },
        .{ .x = 17, .y = 11 },
    };
    const s0_c1_pts = [_]icon_ir.Point{
        .{ .x = 13, .y = 3 },
        .{ .x = 13, .y = 7 },
        .{ .x = 17, .y = 7 },
    };
    const s0_c2_pts = [_]icon_ir.Point{
        .{ .x = 7.5, .y = 10.5 },
        .{ .x = 11.5, .y = 10.5 },
    };
    const s0_c3_pts = [_]icon_ir.Point{
        .{ .x = 7.5, .y = 14 },
        .{ .x = 9, .y = 14 },
    };
    const s0_contours = [_]icon_ir.Contour{
        .{ .points = &s0_c0_pts, .closed = false },
        .{ .points = &s0_c1_pts, .closed = false },
        .{ .points = &s0_c2_pts, .closed = false },
        .{ .points = &s0_c3_pts, .closed = false },
    };
    const s1_c0_pts = [_]icon_ir.Point{
        .{ .x = 14, .y = 20.5 },
        .{ .x = 13, .y = 20.5 },
        .{ .x = 11.85195, .y = 20.271639 },
        .{ .x = 10.878679, .y = 19.62132 },
        .{ .x = 10.228361, .y = 18.64805 },
        .{ .x = 10, .y = 17.5 },
        .{ .x = 10.228361, .y = 16.35195 },
        .{ .x = 10.87868, .y = 15.378679 },
        .{ .x = 11.851951, .y = 14.728361 },
        .{ .x = 13, .y = 14.5 },
        .{ .x = 14, .y = 14.5 },
    };
    const s1_c1_pts = [_]icon_ir.Point{
        .{ .x = 17, .y = 14.5 },
        .{ .x = 18, .y = 14.5 },
        .{ .x = 19.14805, .y = 14.728361 },
        .{ .x = 20.12132, .y = 15.378679 },
        .{ .x = 20.771639, .y = 16.35195 },
        .{ .x = 21, .y = 17.5 },
        .{ .x = 20.771639, .y = 18.64805 },
        .{ .x = 20.12132, .y = 19.62132 },
        .{ .x = 19.14805, .y = 20.271639 },
        .{ .x = 18, .y = 20.5 },
        .{ .x = 17, .y = 20.5 },
    };
    const s1_c2_pts = [_]icon_ir.Point{
        .{ .x = 13, .y = 17.5 },
        .{ .x = 18, .y = 17.5 },
    };
    const s1_contours = [_]icon_ir.Contour{
        .{ .points = &s1_c0_pts, .closed = false },
        .{ .points = &s1_c1_pts, .closed = false },
        .{ .points = &s1_c2_pts, .closed = false },
    };
    const zi_shapes = [_]icon_ir.Shape{
        .{ .contours = &s0_contours, .fill = false, .stroke_width = 1.9, .fill_rule = .nonzero },
        .{ .contours = &s1_contours, .fill = false, .stroke_width = 1.9, .fill_rule = .nonzero },
    };
    const zi_reps = [_]icon_ir.Rep{
        .{ .size = 24, .view_min_x = 0, .view_min_y = 0, .view_width = 24, .view_height = 24, .shapes = &zi_shapes },
    };
    break :blk .{ .svg_data = @embedFile("assets/note_reference.svg"), .default_width = 24, .default_height = 24, .icon_id = 60024, .reps = &zi_reps };
};
