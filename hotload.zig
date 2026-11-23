/// hotload (2026NOV20)
/// usage: hotload <file.py>
/// listens for changes to the provided python file, rerunning it when modified.
/// Changelog.
/// 2026NOV20: inital implementation
/// 2026NOV21: improve error handling for syscalls
///
/// Written by hand, except where noted below.
/// AI DISCLOSURES:
/// [1]: the default handling of SIGINT (CTRL+C) made it *seem* like the
/// program worked fine, however SIGTERM would not clean up the python process.
/// the AI-recommended addition of sigprocmask seemed like a regression at
/// first, because all signals were blocked. This issue occurs because
/// the child process inherits its parents signal mask, meaning that the child
/// process was now *also* blocking SIGINT and SIGTERM.
/// I was initially using std.process.spawn() for a more zig-like child spawning
/// implementation, however I moved back to fork() and kill() instead as that
/// allows me to call sigprocmask() as the child, thus unblocking SIGINT and
/// SIGTERM from the python process.
/// [2]: AI pointed me towards signalfd() to fix sigactions not picking up
/// SIGTERM or SIGINT signals. The code itself was written by me (i.e. ripped
/// from `man signalfd`)
/// [3]: AI noted that sigprocmask is necessary to prevent default signal
/// handling. This fixed a problem where `kill`ing this program would leave the
/// spawned process dangling.
/// [4]: AI noted that multiple file descriptors would block one another, and
/// suggested using a pollfd array to be able to pick the best file descriptor
/// to handle. I mostly used the AI-generated code but referenced `man poll` to
/// understand the purpose of revents.
/// [5]: AI noted that vim's write behavior (moving .swp) would invalidate the
/// original file's write descriptor, and suggested listening to more events than
/// i originally was to properly capture that type of change.
///
/// TL;DR: code was handwritten, AI provided help when I was stuck and man pages 
/// weren't making sense. 


const std = @import("std");
const linux = std.os.linux;

const inotify_mask = linux.IN.CLOSE_WRITE | linux.IN.MOVED_TO;

pub fn start_child(path: [*:0]const u8, sig_mask: *const linux.sigset_t, envp: [*:null]const ?[*:0]const u8) !linux.pid_t {
    const argv = [_:null]?[*:0]const u8{ "/usr/bin/python3", path };
    const pid = try catch_syscall(linux.pid_t, linux.fork());
    if (pid != 0) return pid;

    // see [1]
    _ = linux.sigprocmask(linux.SIG.UNBLOCK, sig_mask, null);
    _ = linux.execve("/usr/bin/python3", &argv, envp);
    linux.exit(127); // only reached if exec failed
}

fn reap(pid: linux.pid_t, flags: u32) bool {
    var status: i32 = 0;
    while (true) {
        const rc = linux.waitpid(pid, &status, flags);
        switch (linux.errno(rc)) {
            .SUCCESS => return rc != 0,
            .INTR => continue,
            else => return true, // already reaped
        }
    }
}

pub fn kill_child(pid: linux.pid_t, sig: linux.SIG, io: std.Io) void {
    _ = linux.kill(pid, sig);
    var waited_ms: u32 = 0;
    while (waited_ms < 2000) : (waited_ms += 10) {
        if (reap(pid, linux.W.NOHANG)) return;
        io.sleep(std.Io.Duration.fromMilliseconds(10), .real) catch {};
    }
    _ = linux.kill(pid, linux.SIG.KILL);
    _ = reap(pid, 0);
}

const SysError = error{Error};
fn catch_syscall(comptime T: type, syscall_return_value: usize) SysError!T {
    if (linux.errno(syscall_return_value) != .SUCCESS) return SysError.Error;
    return @intCast(syscall_return_value);
}

pub fn main(init: std.process.Init) !void {
    // form call for child process
    var args_iterator = try init.minimal.args.iterateAllocator(init.gpa);
    _ = args_iterator.skip();
    const path = args_iterator.next() orelse {
        std.log.err("Usage: hotload <file.py>", .{});
        return;
    };

    // if file doesn't, exit early

    // create file desc. to receive program exit signals
    // DISCLOSURE: see [2]
    var sig_mask = linux.sigemptyset();
    linux.sigaddset(&sig_mask, linux.SIG.INT);
    linux.sigaddset(&sig_mask, linux.SIG.TERM);
    // DISCLOSURE: see [3]
    _ = try catch_syscall(usize, linux.sigprocmask(linux.SIG.BLOCK, &sig_mask, null));
    const sig_fd = try catch_syscall(linux.fd_t, linux.signalfd(-1, &sig_mask, 0));
    defer _ = linux.close(sig_fd);

    // create file desc. to receive target file notifications
    const ino_fd = try catch_syscall(linux.fd_t, linux.inotify_init1(0));
    defer _ = linux.close(ino_fd);

    var wd = try catch_syscall(linux.fd_t, linux.inotify_add_watch(ino_fd, path, inotify_mask));
    defer _ = linux.inotify_rm_watch(ino_fd, wd);

    var pid = try start_child(path.ptr, &sig_mask, init.minimal.environ.block.slice.ptr);
    defer kill_child(pid, linux.SIG.TERM, init.io);

    // DISCLOSURE: see [4]
    var poll_fds = [_]std.posix.pollfd{
        .{ .fd = sig_fd, .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = ino_fd, .events = std.posix.POLL.IN, .revents = 0 },
    };

    // poll sig_fd and ino_fd for incoming events.
    // if we receive from sig_fd, it's guaranteed to be a program exit signal.
    // if we receive from ino_fd, we respawn the process.
    var sig_buf: [4096]u8 align(@alignOf(linux.signalfd_siginfo)) = undefined;
    var ino_buf: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
    while (true) {
        _ = std.posix.poll(&poll_fds, -1) catch |err| {
            std.log.err("could not poll fds: {}\n", .{err});
            break;
        };

        // poll sig_fd
        if (poll_fds[0].revents & std.posix.POLL.IN != 0) {
            _ = std.posix.read(sig_fd, &sig_buf) catch {};
            break;
        }

        // poll ino_fd
        if (poll_fds[1].revents & std.posix.POLL.IN == 0) continue;
        const ino_bytes: usize = std.posix.read(ino_fd, &ino_buf) catch |err| {
            std.log.err("could not read fd of inotify_init1(): {}\n", .{err});
            break;
        };
        if (ino_bytes == 0) break;

        var ino_offset: usize = 0;
        // DISCLOSURE: see [5]
        var is_wd_invalid = false;
        var is_process_stale = false;
        const ev_mask = linux.IN.MOVE_SELF | linux.IN.DELETE_SELF | linux.IN.IGNORED;
        while (ino_offset < ino_bytes) {
            var event: *const linux.inotify_event = undefined;
            event = @ptrCast(@alignCast(&ino_buf[ino_offset]));
            ino_offset += @sizeOf(linux.inotify_event) + event.len;
            if (event.mask & ev_mask != 0) is_wd_invalid = true;
            is_process_stale = true;
        }

        if (is_wd_invalid) {
            _ = linux.inotify_rm_watch(ino_fd, wd);
            init.io.sleep(std.Io.Duration.fromMilliseconds(10), .real) catch {
                std.log.warn("Failed to sleep... continuing anyways", .{});
            };
            wd = @intCast(linux.inotify_add_watch(ino_fd, path, inotify_mask));
        }

        if (is_process_stale) {
            kill_child(pid, linux.SIG.TERM, init.io);
            pid = start_child(path.ptr, &sig_mask, init.minimal.environ.block.slice.ptr) catch return;
        }
    }
}
