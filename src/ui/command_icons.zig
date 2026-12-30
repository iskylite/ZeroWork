//! Shared vector icon mapping for all built-in `@` commands across the
//! terminal `@` palette, parameter popovers, interactive `@help` card and Cmd+K.
const std = @import("std");
const ui = @import("ui");

pub fn forCommand(name: []const u8) ui.SvgAsset {
    const pairs = [_]struct { []const u8, ui.SvgAsset }{
        .{ "@up", ui.icons.upload },
        .{ "@dl", ui.icons.download },
        .{ "@sftp", ui.icons.folder },
        .{ "@note", ui.icons.book },
        .{ "@ai", ui.icons.sparkles },
        .{ "@fix", ui.icons.wrench },
        .{ "@copy", ui.icons.copy },
        .{ "@new", ui.icons.plus },
        .{ "@split", ui.icons.columns_2 },
        .{ "@dup", ui.icons.copy },
        .{ "@reconn", ui.icons.refresh_cw },
        .{ "@grp", ui.icons.users },
        .{ "@pin", ui.icons.pin },
        .{ "@color", ui.icons.palette },
        .{ "@sync", ui.icons.radio },
        .{ "@ts", ui.icons.clock_3 },
        .{ "@history", ui.icons.history },
        .{ "@log", ui.icons.rotate_ccw_clock },
        .{ "@mark", ui.icons.bookmark },
        .{ "@notify", ui.icons.bell },
        .{ "@export", ui.icons.file_output },
        .{ "@socks", ui.icons.plug_zap },
        .{ "@fwd", ui.icons.arrow_left_right },
        .{ "@web", ui.icons.globe },
        .{ "@route", ui.icons.route },
        .{ "@theme", ui.icons.palette },
        .{ "@shell", ui.icons.layers },
        .{ "@help", ui.icons.book_open },
        .{ "@dots", ui.icons.heart },
        .{ "@@", ui.icons.at_sign },
    };
    for (pairs) |pair| {
        if (std.ascii.eqlIgnoreCase(name, pair[0])) return pair[1];
    }
    return ui.icons.command;
}
