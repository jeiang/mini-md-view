//! Test root for the parts that do not need a window: the Markdown parser, diagram layout, syntax
//! highlighting and the names of headings.

test {
    _ = @import("address.zig");
    _ = @import("markdown.zig");
    _ = @import("history.zig");
    _ = @import("mermaid.zig");
    _ = @import("highlight.zig");
    _ = @import("document.zig");
}
