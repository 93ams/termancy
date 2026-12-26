//! Where an entry of a KDL, HCL, or property list document is written, for pointing at it
//! (`locate`) and changing it in place (`edit`).

/// One entry: a node, property, attribute, block, dict entry, or an item of a list.
pub const Span = struct {
    /// Its key path in the tree, a list's items by index.
    path: []const []const u8,
    /// Where to point: its value when it has one, else where it starts.
    offset: usize,
    kind: enum { entry, item, property } = .entry,
    /// The whole entry, its name included, without what ends or separates it.
    start: usize,
    end: usize,
    /// Its value's text, empty for a node without arguments; for a table, where a KDL node's
    /// next property goes. Both 0 when the value is not in one piece.
    value_start: usize = 0,
    value_end: usize = 0,
    /// KDL: the value has a type annotation, which is before `value_start`.
    typed: bool = false,
    /// What it may be given more entries as.
    container: enum { none, table, array } = .none,
    /// A container's text, between its braces or tags; null when it has none yet.
    inside: ?[2]usize = null,
    /// HCL: nothing in the value would be evaluated (a template), or is a heredoc.
    literal: bool = true,
    /// HCL: there is a comment inside the value.
    commented: bool = false,
};
