const c = @import("c.zig").c;
pub fn main() void {
    _ = c.wl_display_create();
    _ = &c.wlr_backend_autocreate;
    _ = &c.wlr_scene_create;
    _ = &c.wlr_xdg_shell_create;
    _ = &c.wlr_cursor_create;
    _ = @sizeOf(c.struct_wlr_xdg_toplevel);
    _ = @sizeOf(c.struct_wlr_keyboard);
    _ = @sizeOf(c.struct_wlr_cursor);
    _ = @sizeOf(c.struct_wlr_output);
    _ = @sizeOf(c.struct_wlr_seat);
    _ = @sizeOf(c.struct_wlr_scene_tree);
    _ = @sizeOf(c.struct_wlr_pointer_button_event);
}
