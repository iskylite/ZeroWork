"""ZeroWork ZW1 peer. Executed in memory by pty_protocol.zig after raw-mode handshake."""
import base64
import hashlib
import os
import stat
import tempfile

CHUNK = 32768


class Failure(Exception):
    pass


def encode(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def decode(data):
    return base64.b64decode(data + b"=" * (-len(data) % 4), altchars=b"-_", validate=True)


def receive():
    line = read_frame()
    if line == b"C":
        raise Failure("Cancelled")
    return line


def upload(name, length):
    if os.path.lexists(name):
        raise FileExistsError()
    digest = hashlib.sha256()
    with tempfile.NamedTemporaryFile(dir=".", prefix=".zw-", delete=True) as dest:
        count = 0
        while count < length:
            reply("A" + str(count))
            line = receive()
            if not line.startswith(b"D"):
                raise Failure("ProtocolError")
            data = decode(line[1:])
            if len(data) != min(CHUNK, length - count):
                raise Failure("ProtocolError")
            dest.write(data)
            digest.update(data)
            count += len(data)
        reply("A" + str(count))
        if receive() != b"H" + digest.hexdigest().encode():
            raise Failure("ChecksumMismatch")
        dest.flush()
        os.fsync(dest.fileno())
        # Atomic, never overwrite an existing destination, including a symlink.
        os.link(dest.name, name)
    return "OK"


def download(name):
    digest = hashlib.sha256()
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_NOCTTY)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode):
            raise Failure("NotRegularFile")
        left = info.st_size
        reply("L" + str(left))
        while True:
            if receive() != b"N":
                raise Failure("ProtocolError")
            if not left:
                break
            data = os.read(fd, min(left, CHUNK))
            if not data:
                raise Failure("FileChanged")
            left -= len(data)
            digest.update(data)
            reply("D" + encode(data))
        current = os.fstat(fd)
        if info.st_size != current.st_size or info.st_mtime_ns != current.st_mtime_ns:
            raise Failure("FileChanged")
        return "H" + digest.hexdigest()
    finally:
        os.close(fd)


def run():
    reply("P" + encode(os.fsencode(os.uname().nodename) + b":" + os.getcwdb()))
    request = receive()
    action = request[:1]
    size, encoded = request[1:].split(b":", 1)
    name = decode(encoded)
    if (os.path.basename(name) in (b"", b".", b"..") or
            any(c < 32 or c == 127 for c in name)):
        raise Failure("InvalidPath")
    if action == b"U" and os.path.basename(name) == name and size.isdigit():
        return upload(name, int(size))
    if action == b"D":
        return download(name)
    raise Failure("InvalidPath")


try:
    result = run()
except Failure as exc:
    result = "X" + str(exc)
except FileExistsError:
    result = "XPathAlreadyExists"
except FileNotFoundError:
    result = "XFileNotFound"
except PermissionError:
    result = "XAccessDenied"
except TimeoutError:
    result = "XPeerTimeout"
except OSError as exc:
    import errno
    result = "XNoSpaceLeft" if exc.errno == errno.ENOSPC else "XRemoteIoError"
