//! Images from local files, and the limit on the size of any image.

const std = @import("std");
const cocoa = @import("cocoa.zig");
const objc = @import("objc.zig");
const Id = objc.Id;

/// A small file can declare a huge picture, which would take gigabytes to draw.
const pixels_max = 64 * 1024 * 1024;

/// The images that a render loaded, which the next render of the document takes again. An image
/// that was drawn holds its decoded pixels, and to decode them takes longer than all other work
/// on a screenshot.
pub const Kept = struct {
    /// NSMutableDictionary from the time and path of a file to its NSImage.
    last: Id,
    /// The same for the images of the current render.
    used: Id,
};

/// Loads the image, or takes it from `kept` when the file did not change.
pub fn load(path: Id, kept: Kept) ?Id {
    const modified = cocoa.file_modified(path) orelse return null;
    var buffer: [std.c.PATH_MAX + 64]u8 = undefined;
    const name = .{ modified, cocoa.string_bytes(path) };
    const key = cocoa.string(std.fmt.bufPrint(&buffer, "{d} {s}", name) catch return null);
    const known = objc.send(?Id, kept.used, "objectForKey:", .{key}) orelse
        objc.send(?Id, kept.last, "objectForKey:", .{key});
    const image = known orelse read(path) orelse return null;
    objc.send(void, kept.used, "setObject:forKey:", .{ image, key });
    return image;
}

fn read(path: Id) ?Id {
    const loaded = objc.send(?Id, objc.alloc("NSImage"), "initWithContentsOfFile:", .{path});
    const image = objc.autorelease(loaded orelse return null);
    return if (size_allowed(image)) image else null;
}

pub fn size_allowed(image: Id) bool {
    const size = objc.send(cocoa.Size, image, "size", .{});
    if (!(size.width >= 1 and size.height >= 1)) return false;
    const representations = objc.send(Id, image, "representations", .{});
    for (0..objc.send(usize, representations, "count", .{})) |index| {
        const representation = objc.send(Id, representations, "objectAtIndex:", .{index});
        // A vector representation has no pixels, and gives zero here.
        const wide = objc.send(isize, representation, "pixelsWide", .{});
        const high = objc.send(isize, representation, "pixelsHigh", .{});
        if (wide < 0 or high < 0) return false;
        if (wide > pixels_max or high > pixels_max) return false;
        if (wide * high > pixels_max) return false;
    }
    return true;
}
