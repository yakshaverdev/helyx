# Runs a shell in a pseudo-terminal for Helyx.Terminal.
# argv: shell cols rows grace_ms. Frames are 4-byte big-endian length + tag + body.
# In: d<bytes> stdin, r<cols:16><rows:16> resize, c close. EOF on stdin also closes.
# Out: o<bytes> output, x<status:signed 32> once, at the end.
import errno, fcntl, os, pty, select, signal, struct, subprocess, sys, termios, time

shell, cols, rows, grace = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]) / 1000


def winsize(fd, cols, rows):
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))


pid, fd = pty.fork()
if pid == 0:
    try:
        winsize(0, cols, rows)
        os.execvp(shell, [shell])
    finally:
        os._exit(127)


# False once the port is gone, which closes the terminal like an EOF on stdin.
def send(tag, body=b""):
    out = struct.pack(">I", len(body) + 1) + tag + body
    try:
        while out:
            out = out[os.write(1, out):]
        return True
    except BrokenPipeError:
        return False


def read(f):
    try:
        return os.read(f, 65536)
    except BlockingIOError:
        return None
    except OSError as e:  # EIO on Linux once the slave side is gone
        if e.errno == errno.EIO:
            return b""
        raise


def reap(flags):
    try:
        done, status = os.waitpid(pid, flags)
    except ChildProcessError:
        return None
    return os.waitstatus_to_exitcode(status) if done else None


def signal_all(groups, sig):
    for group in groups:
        try:
            os.killpg(group, sig)
        except OSError:
            pass


# A SIGCHLD wakes select, so a shell that exits while a background job holds the pty still ends.
wake_r, wake_w = os.pipe()
for f in (fd, wake_r, wake_w):
    os.set_blocking(f, False)
signal.set_wakeup_fd(wake_w)
signal.signal(signal.SIGCHLD, lambda *_: None)

inbox, pending, status, closing = b"", b"", None, False
while status is None and not closing:
    readable, writable, _ = select.select([fd, 0, wake_r], [fd] if pending else [], [])
    if fd in writable:
        try:
            pending = pending[os.write(fd, pending):]
        except BlockingIOError:
            pass
    if fd in readable:
        data = read(fd)
        if data == b"":
            break
        if data:
            closing = not send(b"o", data)
    if wake_r in readable:
        read(wake_r)
        status = reap(os.WNOHANG)
    if 0 in readable and not closing:
        data = os.read(0, 65536)
        closing = data == b""
        inbox += data
        while len(inbox) >= 4 and len(inbox) >= 4 + struct.unpack(">I", inbox[:4])[0]:
            size = struct.unpack(">I", inbox[:4])[0]
            tag, body, inbox = inbox[4:5], inbox[5 : 4 + size], inbox[4 + size :]
            if tag == b"d":
                pending += body
            elif tag == b"r":
                winsize(fd, *struct.unpack(">HH", body))
            elif tag == b"c":
                closing = True

# Job control puts background pipelines in separate groups. Include only
# groups in this pty session, even after the shell has exited.
def session_groups():
    try:
        # BSD ps does not expose a numeric session id. Read it from the OS.
        rows = subprocess.check_output(["/bin/ps", "-axo", "pid="], text=True)
        groups = set()
        for value in rows.split():
            child = int(value)
            try:
                if os.getsid(child) == pid:
                    groups.add(os.getpgid(child))
            except OSError:
                continue  # The process may have exited during enumeration.
        return groups
    except (OSError, subprocess.SubprocessError, ValueError):
        return set()


# Signal the shell's group and the pty's foreground job, which job control puts in its own group.
# Never 0 or our own group: tcgetpgrp can return either once the shell is gone.
groups = {pid} | session_groups()
try:
    groups.add(os.tcgetpgrp(fd))
except OSError:
    pass
groups = {group for group in groups if group > 1 and group != os.getpgrp()}

if closing and status is None:
    signal_all(groups, signal.SIGHUP)
    signal_all(groups, signal.SIGTERM)
    signal_all(groups, signal.SIGCONT)
    deadline = time.monotonic() + grace
    while status is None and time.monotonic() < deadline:
        time.sleep(0.01)
        status = reap(os.WNOHANG)
else:
    while (data := read(fd)) and send(b"o", data):
        pass

signal_all(groups | session_groups(), signal.SIGKILL)
if status is None:
    status = reap(0)
send(b"x", struct.pack(">i", -9 if status is None else status))
