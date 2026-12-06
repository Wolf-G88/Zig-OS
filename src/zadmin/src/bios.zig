//! Legacy BIOS boot for the universal edition: extlinux on the EFI (FAT32) partition plus
//! syslinux's GPT boot code in sector 0 (gpt.write puts it there). The same disk then
//! starts on old BIOS PCs and on UEFI ones. Only used when the live system has
//! /usr/lib/zigos/vmlinuz (universal ISO); the Stream build is unchanged.
const std = @import("std");
const sys = @import("sys.zig");
const inst = @import("install.zig");

// kernel + initramfs come from the boot stick (the same files its BIOS loader uses)
pub const kernel = "/run/zigos-media/boot/vmlinuz";
pub const initrd = "/run/zigos-media/boot/initrd.zst";
/// UEFI side: Ubuntu's signed shim -> signed GRUB -> Ubuntu's signed kernel, so it also starts
/// with Secure Boot on. shim is copied as ZIGOS.EFI and BOOTX64.EFI by the installer.
pub const sdboot = "/usr/lib/zigos/shimx64.efi";
const grub_efi = "/usr/lib/zigos/grubx64.efi";
const mm_efi = "/usr/lib/zigos/mmx64.efi";
pub const mbr = "/usr/lib/syslinux/mbr/gptmbr.bin";
const cmdline = "root=PARTLABEL=zigos-root rw quiet loglevel=3 net.ifnames=0 firmware_class.path=/var/lib/zigos/firmware";

pub fn available() bool {
    return sys.exists(kernel) and sys.exists(initrd) and sys.exists("/usr/bin/extlinux") and sys.exists(mbr) and sys.exists(sdboot) and sys.exists(grub_efi);
}

/// 440 bytes of boot code for sector 0, or null.
pub fn bootCode(buf: *[440]u8) ?[]const u8 {
    if (!available()) return null;
    const t = sys.readFile(mbr, buf) orelse return null;
    if (t.len < 400) return null;
    return t;
}

/// Copy kernel + initramfs to ESP/zigos and (re)install extlinux. `espdir` is mounted.
pub fn install(comptime espdir: []const u8) bool {
    if (!available()) return false;
    sys.mkdirs(espdir ++ "/zigos", 0o755);
    sys.mkdirs(espdir ++ "/syslinux", 0o755);
    if (!inst.copyFile(kernel, espdir ++ "/zigos/vmlinuz") or !inst.copyFile(initrd, espdir ++ "/zigos/initrd.zst")) return false;
    const cfg = "DEFAULT zigos\nPROMPT 0\nTIMEOUT 0\nLABEL zigos\n  KERNEL /zigos/vmlinuz\n  INITRD /zigos/initrd.zst\n  APPEND " ++ cmdline ++ "\n";
    const fd = sys.open(espdir ++ "/syslinux/syslinux.cfg", .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644) orelse return false;
    sys.writeAll(fd, cfg);
    _ = std.os.linux.close(fd);
    // UEFI: GRUB next to each shim copy, config where Ubuntu's signed GRUB looks for it
    const gcfg = "search --no-floppy --set=root --file /zigos/vmlinuz\nset timeout=0\nmenuentry \"Zig OS\" {\n  linux /zigos/vmlinuz " ++ cmdline ++ "\n  initrd /zigos/initrd.zst\n}\n";
    inline for (.{ "/EFI/BOOT", "/EFI/ZIGOS", "/EFI/ubuntu" }) |d| {
        sys.mkdirs(espdir ++ d, 0o755);
        if (!inst.copyFile(grub_efi, espdir ++ d ++ "/grubx64.efi")) return false;
        _ = inst.copyFile(mm_efi, espdir ++ d ++ "/mmx64.efi");
        if (!writeText(espdir ++ d ++ "/grub.cfg", gcfg)) return false;
    }
    return sys.run(&.{ "/usr/bin/extlinux", "--install", espdir ++ "/syslinux" }, true) == 0;
}

fn writeText(comptime path: [:0]const u8, text: []const u8) bool {
    const fd = sys.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644) orelse return false;
    sys.writeAll(fd, text);
    _ = std.os.linux.close(fd);
    return true;
}
