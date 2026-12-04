const std = @import("std");
const Build = std.Build;
const Step = Build.Step;
const Target = std.Target;
const builtin = @import("builtin");
const Rope = std.ArrayList([]const u8);

// imageBuilder dependences references
const disklib = @import("disklib");
const MiB = disklib.size_constants.MiB;
const GPTr = disklib.size_constants.GPT_reserved_sectors;

const Arch = Target.Cpu.Arch;

const TargetArch = enum { x86_64, aarch64 };
const BiosMode = enum { bios, uefi };
const DiskLayout = enum { MBR, GPT };
const Bootloader = enum { limine };

var config: *Build.Module = undefined;

pub fn build(b: *std.Build) void {

    const target_arch = b.option(TargetArch, "tarch", "Target archtecture (Default is host)") orelse switch (builtin.cpu.arch) {
        .x86_64 => .x86_64,
        .aarch64 => .aarch64,
        else => std.debug.panic("System not implemented to host archtectore {s}!", .{@tagName(builtin.cpu.arch)}),
    };
    // -Doptimize=<Debug|ReleaseSafe|ReleaseFast|ReleaseSmall> or --release=<safe|fast|small>.
    // It has to be declared here and forwarded to every dependency: -Doptimize is a
    // per-package option, so without this the root rejects it ("invalid option").
    const optimize = b.standardOptimizeOption(.{});
    const target_bldr = b.option(Bootloader, "bootloader", "Desired bootloader (Default is Limine)") orelse .limine;

    const target_bios = b.option(BiosMode, "biosMode", "BIOS or UEFI (Default is BIOS)") orelse .bios;
    const disk_layout_temp = b.option(DiskLayout, "diskLayout", "Desired disk layout");

    // qemu options
    const memory = b.option([]const u8, "memory", "How much memory the machine has") orelse "128M";
    const cores = b.option(u8, "cores", "How much CPU cores the machine has") orelse 2;

    const use_gdb = b.option(bool, "useGDB", "use GDB for debugging") orelse false;
    const smoke_timeout = b.option(u32, "smokeTimeout", "Seconds 'zig build smoke' waits for the kernel to boot (Default is 120)") orelse 120;

    // runtime configuration options
    const systemUsers = b.option([]const u8, "systemUsers", "Default system's users configuration");

    if (target_bios == .uefi and disk_layout_temp == .MBR) @panic("MBR disk layout is not compatible with UEFI!");

    const arch: Arch = switch (target_arch) {
        .aarch64 => .aarch64,
        .x86_64 => .x86_64,
    };
    const disk_layout: DiskLayout = disk_layout_temp orelse switch (target_bios) {
        .bios => .MBR,
        .uefi => .GPT,
    };

    // load configuration
    config = b.addModule("build_config", .{ .root_source_file = b.path("config.zig") });

    // boot partition
    const bootloader_step = install_bootloader(b, "disk/boot/", arch, target_bios, target_bldr);
    const kernel_step = install_kernel(b, "disk/boot/", arch, target_bios, target_bldr, optimize);

    // main partition
    const fs_step = install_fs(
        b,
        "disk/main/",
        arch,
        target_bios,
        target_bldr,
        systemUsers,
    );

    // apps
    const apps_step = install_apps(b, "disk/main/bin", optimize);

    // generate disk image
    const install_disk = addDummyStep(b, "Install Disk Image");
    var disk_step: *Build.Step = undefined;

    // TODO put these in option flags
    const disk_boot_size = 10 * MiB;
    const disk_main_size = 10 * MiB;

    const limine_exe = if (builtin.os.tag == .windows) "dependencies/limine/limine.exe" else "dependencies/limine/limine";

    switch (disk_layout) {
        .MBR => {
            const disk_total_size = disk_boot_size + disk_main_size + 65;
            var disk = disklib.addBuildDiskImage(b, .{ .out_path = "Anthragon.img", .layout = .MBR, .size = disk_total_size });
            disk.addGap(64); // limine bios-install needs this gap in MBR
            disk.addPartition(.{ .fs = .vFAT, .name = "boot", .size = disk_boot_size, .path = "zig-out/disk/boot" });
            disk.addPartition(.{ .fs = .vFAT, .name = "main", .size = disk_main_size, .path = "zig-out/disk/main" });

            const bios_install = b.addSystemCommand(&.{
                limine_exe,
                "bios-install",
                "zig-out/Anthragon.img",
            });

            disk_step = &disk.makeStep().step;
            bios_install.step.dependOn(disk_step);
            install_disk.dependOn(&bios_install.step);
        },

        .GPT => {
            const disk_total_size = disk_boot_size + disk_main_size + GPTr;
            var disk = disklib.addBuildDiskImage(b, .{ .out_path = "Anthragon.img", .layout = .GPT, .size = disk_total_size, .identifier = "fadf1974-5373-4ac0-925a-7274169f1117" });

            disk.addPartition(.{ .fs = .vFAT, .name = "boot", .size = disk_boot_size, .identifier = "2da88725-18ea-4705-ab36-aad1be92e372", .path = "zig-out/disk/boot" });
            disk.addPartition(.{ .fs = .vFAT, .name = "main", .size = disk_main_size, .identifier = "79f1091e-22ed-4be0-8863-a68536572252", .path = "zig-out/disk/main" });

            disk_step = &disk.makeStep().step;
            install_disk.dependOn(disk_step);
        },
    }

    disk_step.dependOn(bootloader_step);
    disk_step.dependOn(kernel_step);
    disk_step.dependOn(fs_step);
    disk_step.dependOn(apps_step);

    // Generate qemu args and run it
    const a = b.allocator;
    var qemu_args = qemu_base_args(b, target_arch, target_bios, memory, cores);
    defer qemu_args.deinit(a);

    qemu_args.appendSlice(a, &.{ "-serial", "file:zig-out/stdout.txt" }) catch @panic("OOM");
    qemu_args.appendSlice(a, &.{ "-serial", "file:zig-out/stderr.txt" }) catch @panic("OOM");

    qemu_args.appendSlice(a, &.{ "-monitor", "mon:stdio" }) catch @panic("OOM");
    qemu_args.appendSlice(a, &.{ "-display", "gtk,zoom-to-fit=on" }) catch @panic("OOM");

    qemu_args.appendSlice(a, &.{ "-D", "zig-out/log.txt" }) catch @panic("OOM");
    qemu_args.appendSlice(a, &.{ "-d", "int,mmu,fpu,cpu_reset,guest_errors,strace" }) catch @panic("OOM");
    qemu_args.appendSlice(a, &.{"--no-reboot"}) catch @panic("OOM");
    qemu_args.appendSlice(a, &.{"--no-shutdown"}) catch @panic("OOM");
    //qemu_args.appendSlice(a, &.{"-trace", "*xhci*"}) catch @panic("OOM");
    if (use_gdb) qemu_args.appendSlice(a, &.{ "-s", "-S" }) catch @panic("OOM");

    qemu_args.appendSlice(a, &.{ "-qmp", "unix:qmp.socket,server,nowait" }) catch @panic("OOM");

    const run_qemu = b.addSystemCommand(qemu_args.items);
    const after_run = b.addSystemCommand(&.{ "bash", "afterrun.sh" });

    // default (only build)
    b.getInstallStep().dependOn(install_disk);

    run_qemu.step.dependOn(b.getInstallStep());
    after_run.step.dependOn(&run_qemu.step);

    // build and run
    const run_step = b.step("run", "Run the OS in qemu");
    run_step.dependOn(&after_run.step);

    // smoke test: boots the image headless and checks that the kernel reaches
    // its idle state without a panic (see scripts/smoke.sh)
    var smoke_args = qemu_base_args(b, target_arch, target_bios, memory, cores);
    defer smoke_args.deinit(a);
    smoke_args.appendSlice(a, &.{ "-serial", "file:zig-out/smoke/stdout.txt" }) catch @panic("OOM");
    smoke_args.appendSlice(a, &.{ "-serial", "file:zig-out/smoke/stderr.txt" }) catch @panic("OOM");
    smoke_args.appendSlice(a, &.{ "-display", "none" }) catch @panic("OOM");
    smoke_args.appendSlice(a, &.{ "-monitor", "none" }) catch @panic("OOM");
    smoke_args.appendSlice(a, &.{"--no-reboot"}) catch @panic("OOM");

    const smoke_cmd = b.addSystemCommand(&.{
        "bash",
        "scripts/smoke.sh",
        std.fmt.allocPrint(a, "{}", .{smoke_timeout}) catch @panic("OOM"),
        "zig-out/smoke/stdout.txt",
        "zig-out/smoke/stderr.txt",
    });
    smoke_cmd.addArgs(smoke_args.items);
    smoke_cmd.step.dependOn(b.getInstallStep());

    const smoke_step = b.step("smoke", "Boot the image headless in qemu and fail on kernel panic or timeout");
    smoke_step.dependOn(&smoke_cmd.step);
}

/// qemu arguments that describe the machine (cpu, disk, firmware, smp, memory).
/// Shared by `zig build run` and `zig build smoke`, which only differ in how
/// they wire serial, display and monitor.
fn qemu_base_args(
    b: *std.Build,
    target_arch: TargetArch,
    target_bios: BiosMode,
    memory: []const u8,
    cores: u8,
) Rope {
    var qemu_args: Rope = .empty;
    const a = b.allocator;

    switch (target_arch) {
        .aarch64 => {
            qemu_args.append(a, "qemu-system-aarch64") catch @panic("OOM");

            qemu_args.appendSlice(a, &.{ "-cpu", "cortex-a57" }) catch @panic("OOM");
            qemu_args.appendSlice(a, &.{ "-machine", "virt" }) catch @panic("OOM");

            qemu_args.appendSlice(a, &.{ "-device", "virtio-blk-device,drive=hd0,id=blk1" }) catch @panic("OOM");
            qemu_args.appendSlice(a, &.{ "-drive", "id=hd0,file=zig-out/Anthragon.img,format=raw,if=none" }) catch @panic("OOM");

            // for UEFI emulation
            if (target_bios == .uefi) qemu_args.appendSlice(a, &.{ "-bios", "dependencies/debug/aarch64_OVMF.fd" }) catch @panic("OOM");

            // as aarch64 don't have PS/2
            qemu_args.appendSlice(a, &.{ "-device", "qemu-xhci,id=usb" }) catch @panic("OOM");
            qemu_args.appendSlice(a, &.{ "-device", "usb-mouse" }) catch @panic("OOM");
            qemu_args.appendSlice(a, &.{ "-device", "usb-kbd" }) catch @panic("OOM");
            // as aarch64 don't have framebuffer
            qemu_args.appendSlice(a, &.{ "-device", "ramfb" }) catch @panic("OOM");
        },
        .x86_64 => {
            qemu_args.append(a, "qemu-system-x86_64") catch @panic("OOM");

            qemu_args.appendSlice(a, &.{ "-machine", "pc" }) catch @panic("OOM");

            //qemu_args.appendSlice(a, &.{ "-device", "ahci,id=ahci" }) catch @panic("OOM");
            //qemu_args.appendSlice(a, &.{ "-device", "ide-hd,drive=drive0,bus=ahci.0" }) catch @panic("OOM");
            qemu_args.appendSlice(a, &.{ "-drive", "id=drive0,file=zig-out/Anthragon.img,format=raw,if=ide" }) catch @panic("OOM");

            // for UEFI emulation
            if (target_bios == .uefi) qemu_args.appendSlice(a, &.{ "-bios", "dependencies/debug/x86_64_OVMF.fd" }) catch @panic("OOM");
        },
    }

    // general options
    qemu_args.appendSlice(a, &.{ "-smp", std.fmt.allocPrint(b.allocator, "{}", .{cores}) catch unreachable }) catch @panic("OOM");
    qemu_args.appendSlice(a, &.{ "-m", memory }) catch @panic("OOM");

    return qemu_args;
}

fn install_bootloader(
    b: *std.Build,
    path: []const u8,
    arch: Arch,
    bios: BiosMode,
    bldr: Bootloader,
) *Step {
    _ = bios;
    _ = bldr;

    var arena = std.heap.ArenaAllocator.init(b.allocator);
    const alloc = arena.allocator();
    defer arena.deinit();

    var install_bootloader_step = addDummyStep(b, "Install Bootloader");

    // limine files
    const bootloader = brk: switch (arch) {
        .aarch64 => {
            const dest = std.fs.path.join(alloc, &.{ path, "EFI/BOOT/BOOTAA64.EFI" }) catch @panic("OOM");
            break :brk b.addInstallFile(b.path("dependencies/limine/BOOTAA64.EFI"), dest);
        },
        .x86_64 => {
            const dest = std.fs.path.join(alloc, &.{ path, "EFI/BOOT/BOOTX64.EFI" }) catch @panic("OOM");
            break :brk b.addInstallFile(b.path("dependencies/limine/BOOTX64.EFI"), dest);
        },
        else => unreachable,
    };

    const limine_bios = brk: {
        const dest = std.fs.path.join(alloc, &.{ path, "boot/limine/limine-bios.sys" }) catch @panic("OOM");
        break :brk b.addInstallFile(b.path("dependencies/limine/limine-bios.sys"), dest);
    };
    const limine_config = brk: {
        const dest = std.fs.path.join(alloc, &.{ path, "boot/limine/limine.conf" }) catch @panic("OOM");
        break :brk b.addInstallFile(b.path("dependencies/limine/config.txt"), dest);
    };

    // OS files
    const kernel_config = brk: {
        const dest = std.fs.path.join(alloc, &.{ path, "setup.toml" }) catch @panic("OOM");
        break :brk b.addInstallFile(b.path("fs_config/setup.toml"), dest);
    };

    install_bootloader_step.dependOn(&bootloader.step);
    install_bootloader_step.dependOn(&limine_bios.step);
    install_bootloader_step.dependOn(&limine_config.step);

    install_bootloader_step.dependOn(&kernel_config.step);

    return install_bootloader_step;
}
fn install_kernel(
    b: *std.Build,
    path: []const u8,
    arch: Arch,
    bios: BiosMode,
    bldr: Bootloader,
    optimize: std.builtin.OptimizeMode,
) *Step {
    _ = bios;
    _ = bldr;

    const link_script = switch (arch) {
        .x86_64 => b.path("linkage/x86_64.ld"),
        .aarch64 => b.path("linkage/aarch64.ld"),
        else => unreachable,
    };

    const kernel_module = b.dependency("kernel", .{ .tarch = arch, .optimize = optimize }).module("kernel");
    kernel_module.addImport("config", config);
    const kernel_exe = b.addExecutable(.{
        .name = "kernel",
        .root_module = kernel_module,
        .use_llvm = true,
    });
    kernel_exe.entry = .{ .symbol_name = "__boot_entry__" };
    kernel_exe.setLinkerScript(link_script);

    if (arch.isX86()) {
        const lumiPCI_obj = b.addObject(.{
            .name = "lumiPCI",
            .root_module = b.dependency("module_lumiPCI", .{ .tarch = arch, .builtin = true, .optimize = optimize }).module("lumiPCI"),
            .use_llvm = true,
        });
        kernel_exe.root_module.addObject(lumiPCI_obj);

        const lumiATA_obj = b.addObject(.{
            .name = "lumiATA",
            .root_module = b.dependency("module_lumiATA", .{ .tarch = arch, .builtin = true, .optimize = optimize }).module("lumiATA"),
            .use_llvm = true,
        });
        kernel_exe.root_module.addObject(lumiATA_obj);
    }

    const lumiDisk_obj = b.addObject(.{
        .name = "lumiDisk",
        .root_module = b.dependency("module_lumiDisk", .{
            .tarch = arch,
            .builtin = true,
            .optimize = optimize,
        }).module("lumiDisk"),
        .use_llvm = true,
    });
    kernel_exe.root_module.addObject(lumiDisk_obj);

    const lumiFAT_obj = b.addObject(.{
        .name = "lumiFAT",
        .root_module = b.dependency("module_lumiFAT", .{
            .tarch = arch,
            .builtin = true,
            .optimize = optimize,
        }).module("lumiFAT"),
        .use_llvm = true,
    });
    kernel_exe.root_module.addObject(lumiFAT_obj);

    const kernel_install = b.addInstallArtifact(kernel_exe, .{ .dest_dir = .{ .override = .{ .custom = path } } });
    return &kernel_install.step;
}
fn install_fs(
    b: *std.Build,
    comptime path: []const u8,
    arch: Arch,
    bios: BiosMode,
    bldr: Bootloader,
    system_users_nullable: ?[]const u8,
) *Step {
    _ = arch;
    _ = bios;
    _ = bldr;

    const install_fs_step = addDummyStep(b, "Install File System Root");

    install_fs_step.dependOn(addInstallDir(b, path ++ "/sys"));
    install_fs_step.dependOn(addInstallDir(b, path ++ "/bin"));
    install_fs_step.dependOn(addInstallDir(b, path ++ "/users"));

    var files_to_write = b.addWriteFiles();
    install_fs_step.dependOn(&b.addInstallDirectory(.{
        .source_dir = files_to_write.getDirectory(),
        .install_dir = .{ .custom = path },
        .install_subdir = "",
    }).step);

    if (system_users_nullable) |system_users| {
        const User = struct {
            name: []const u8,
            guid: []const u8,
            perm: []const u8,
        };
        var users = std.ArrayList(User).empty;
        defer users.deinit(b.allocator);

        var iterator = std.mem.splitScalar(u8, system_users, ',');
        while (iterator.peek()) |_| {
            const username = iterator.next() orelse @panic("Invalid user string!");
            const userguid = iterator.next() orelse @panic("Invalid user string!");
            const userperm = iterator.next() orelse @panic("Invalid user string!");
            users.append(b.allocator, .{
                .name = username,
                .guid = userguid,
                .perm = userperm,
            }) catch unreachable;
        }

        var filebuf = std.Io.Writer.Allocating.init(b.allocator);
        const w = &filebuf.writer;

        for (users.items) |i| {
            w.writeAll("[[user]]\n") catch unreachable;
            w.print("name = '{s}'\n", .{i.name}) catch unreachable;
            w.print("uuid = '{s}'\n", .{i.guid}) catch unreachable;
            w.print("perm = '{s}'\n", .{i.perm}) catch unreachable;
            w.writeByte('\n') catch unreachable;

            install_fs_step.dependOn(addInstallDir(b, std.fmt.allocPrint(b.allocator, "{s}/users/{s}/.config", .{ path, i.name }) catch unreachable));
            install_fs_step.dependOn(addInstallDir(b, std.fmt.allocPrint(b.allocator, "{s}/users/{s}/.local", .{ path, i.name }) catch unreachable));
            install_fs_step.dependOn(addInstallDir(b, std.fmt.allocPrint(b.allocator, "{s}/users/{s}/downloads", .{ path, i.name }) catch unreachable));
            install_fs_step.dependOn(addInstallDir(b, std.fmt.allocPrint(b.allocator, "{s}/users/{s}/documents", .{ path, i.name }) catch unreachable));
        }

        const data = filebuf.toOwnedSlice() catch @panic("OOM");
        defer b.allocator.free(data);

        _ = files_to_write.add("sys/users.toml", data);
    }

    return install_fs_step;
}
fn install_apps(
    b: *std.Build,
    comptime path: []const u8,
    optimize: std.builtin.OptimizeMode,
) *Step {
    const install_apps_step = addDummyStep(b, "Install Applications");
    const apps = b.dependency("apps", .{ .optimize = optimize });

    const artifacts = [_]*Step.Compile{
        apps.artifact("helloworld"),
    };

    for (artifacts) |i| {
        const newpath = std.fmt.allocPrint(b.allocator, "{s}/{s}", .{ path, i.name }) catch @panic("OOM");
        const app_install = b.addInstallFile(i.getEmittedBin(), newpath);
        install_apps_step.dependOn(&app_install.step);
    }

    return install_apps_step;
}

fn addDummyStep(b: *Build, name: []const u8) *Step {
    return b.step(name, "");
}
fn addInstallDir(b: *Build, path: []const u8) *Step {
    // addInstallDirectory com um diretório vazio não cria o destino;
    // mkdir -p cria de fato (caminho resolvido a partir do install prefix).
    const mkdir = b.addSystemCommand(&.{ "mkdir", "-p" });
    mkdir.addFileArg(b.graph.path(.install_prefix, path));
    return &mkdir.step;
}
