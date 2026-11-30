//! Markdown and Teams HTML, both ways, with control characters made visible. Needs only `std`.

const markdown = @import("markdown.zig");
const teams_html = @import("teams_html.zig");
const text = @import("text.zig");

/// Markdown as Teams writes it in a message's HTML, for `send`.
pub const writeMarkdownAsHtml = teams_html.writeMarkdown;
/// A message's Teams HTML as Markdown, for `messages`.
pub const writeHtmlAsMarkdown = markdown.writeHtml;
pub const writeVisible = text.writeVisible;
pub const nextControl = text.nextControl;
pub const link_count_max = teams_html.link_count_max;
/// The longest text `writeMarkdownAsHtml` reads.
pub const text_size_max = @import("Blocks.zig").text_size_max;
pub const link_shortest = teams_html.link_shortest;

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("spec_test.zig");
}
