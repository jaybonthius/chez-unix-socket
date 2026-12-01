# Design

Unix-domain sockets for threaded Chez Scheme 10.4.1 on Linux, bound to the C library with `foreign-procedure` and no C of its own. This note gives each choice and the prior art behind it. The interface itself is in the README.

## Prior art read

| Source | What it offers |
|---|---|
| Gambit (`lib/_io.scm`, `lib/os_setup.c`, as vendored in Gerbil, commit `0618730`) | TCP and UDP ports only; `AF_UNIX` appears only in a `socketpair` that connects a child process's ports; no `open-unix-server` or `open-unix-client` |
| Gerbil v0.19 `:std/os/socket`, `:std/io/socket` | system-call layer (`socket-device-bind`, `-listen`, `-accept`, `-connect`, `-shutdown`, `getsockopt`); `unix-listen` and `unix-connect` returning socket objects with readers and writers; datagram `recvfrom` and `sendto`; every descriptor non-blocking and close-on-exec |
| Racket `unix-socket-lib` (`racket/unix-socket.rkt`) | `unix-socket-connect` and `unix-socket-accept` return an input port and an output port; closing the output port shuts the socket down for writing, and the descriptor is closed when both ports are; `unix-socket-listen`, `unix-socket-close-listener`; abstract names on Linux given as a byte string starting with 0; stream only; no credentials |
| Chicken 4 `unix-sockets` egg | `unix-listen`, `unix-accept` (two ports), `unix-accept-ready?`, `unix-connect`, `unix-close`, `unix-pair` (socketpair, four ports); warns of `SIGPIPE` on a write to a closed peer |
| Chicken 5 `socket` egg | the BSD calls one for one (`socket`, `socket-bind`, `socket-listen`, `socket-accept`, `socket-connect`, `socket-shutdown`, `socket-receive!`, `socket-send`), `unix-address`, ports over a socket; each call blocks only its thread |
| JDK 21 (`java.net.UnixDomainSocketAddress`, `SocketChannel` and `ServerSocketChannel` with `StandardProtocolFamily.UNIX`, `jdk.net.ExtendedSocketOptions.SO_PEERCRED`) | path addresses only; the socket file "persists after the channel is closed, and must be removed"; peer credentials as a user and a group, an error on an unconnected socket; `shutdownInput`, `shutdownOutput` |
| Python 3.13 `socket` | `AF_UNIX` with `SOCK_STREAM`, `SOCK_DGRAM`, `SOCK_SEQPACKET`; `socketpair`; abstract names as a string or bytes starting with NUL; `SO_PEERCRED` through `getsockopt`; `send_fds` and `recv_fds` over `sendmsg` and `recvmsg` with `SCM_RIGHTS`; `makefile` ports whose close does not shut the socket down; `fromfd`, `fileno`; the file is not removed on close |
| Go 1.26 `net` (`unixsock.go`, `unixsock_posix.go`) | `ListenUnix`, `DialUnix`, `UnixListener.AcceptUnix`, `UnixConn.CloseRead` and `CloseWrite`, `ReadFromUnix`, `WriteToUnix`, `ReadMsgUnix` and `WriteMsgUnix` with `syscall.UnixRights` (received with `MSG_CMSG_CLOEXEC`); networks `unix`, `unixgram`, `unixpacket`; abstract names start with `@`; a listener unlinks its file on close when it made it (`SetUnlinkOnClose`); `syscall.GetsockoptUcred` |
| Guile (manual, not reachable for this note) | the BSD calls one for one, with the socket itself a port; `getsockopt` with `SO_PEERCRED` returns `#(pid uid gid)` |
| Chez 10.4.1 | no socket procedures; `open-fd-input-port` and `open-fd-output-port` over any descriptor, closing the descriptor when the port closes or is collected; fd reads and writes lock the bytevector and deactivate the thread (`c/new-io.c:453, 584`); `SIGPIPE` ignored at start-up (`c/schsig.c:851-854`); `__collect_safe` and `__errno` foreign procedures; `lock-object` and `object->reference-address` |

## Choices

**One socket object, with the system calls as procedures.** `make-unix-socket`, `unix-socket-bind!`, `unix-socket-listen!`, `unix-socket-accept`, `unix-socket-connect!` are the calls of the same names, as in Gerbil's device layer, Chicken's `socket` egg, Python and Guile. Binding apart from listening lets a server set the file's mode between the two (`chmod` then `listen`), so no client can connect before the mode is right; the umask cannot do it, since it is one value for the whole process. `unix-listen` and `unix-connect` do the usual sequence in one call, named as in Gerbil and Chicken's `unix-sockets` egg.

**Three socket types, as an enumeration.** `stream`, `datagram` and `seqpacket` (Python's three, Go's `unix`, `unixgram`, `unixpacket`), written `(unix-socket-type stream)` as R6RS writes `(buffer-mode block)`: a misspelling fails when the form is expanded. Procedures also take the plain symbol.

**Ports are views over copies of the descriptor.** `unix-socket-input-port` and `unix-socket-output-port` take the arguments of Chez's `open-fd-input-port` and return Chez's own file-descriptor ports over a close-on-exec copy (`F_DUPFD_CLOEXEC`). Three reasons:

- Chez's fd ports are the fastest ports Chez has, and they already let other threads collect while they wait.
- A reader thread and a writer thread need two port objects: Chez ports are not safe to share between threads (CSUG §15.9).
- Each Chez port closes its descriptor when it is closed, and also when the collector reclaims it. Two ports on one number would close it under each other, and the number could then name another file. With a copy each, a port closes only its own.

The cost is Python's rule, not Racket's: closing a port does not end the connection, because the socket and other ports still hold it. The peer sees the end when every copy is closed, or at once after `unix-socket-shutdown-output!` or `unix-socket-shutdown!`. Racket's rule (closing the output port shuts the socket down for writing) would need custom ports with Scheme read and write procedures, slower than Chez's, and a guardian to close descriptors that the program drops.

**Shutting down is three procedures and the only way to wake another thread.** `unix-socket-shutdown-input!`, `unix-socket-shutdown-output!` and `unix-socket-shutdown!` are Go's `CloseRead`, `CloseWrite` and Java's `shutdownInput` and `shutdownOutput`, with one name for both. Chez cannot interrupt a thread. On Linux, `shutdown` makes a thread blocked in `accept` return `EINVAL` and a thread blocked in a read return end of file; `close` from another thread wakes neither, and frees the number while the call still holds the socket. So a program stops a thread by shutting the socket down, waits for the thread, then closes the socket.

**Blocking calls block one thread only.** `accept4`, `connect`, `sendto`, `recvfrom`, `sendmsg`, `recvmsg` and `poll` are `__collect_safe`: the thread is deactivated during the call, so other threads run and the collector does not wait for it. A bytevector passed to such a call is locked with `lock-object` and passed by address, as Chez's own fd ports do. Each call is retried after `EINTR`. `unix-socket-wait` gives a time limit to any wait, as Chicken's `unix-accept-ready?` and `socket-receive-ready?` do, through `poll`.

**Addresses.** A string is a file path, encoded in UTF-8. A bytevector is the raw bytes of `sun_path`: a path in any encoding, or, when its first byte is 0, a name in Linux's abstract namespace. This is Racket's rule, and Python's for bytes. Addresses read back (`unix-socket-address`, `unix-socket-peer-address`, a datagram's sender) are a string for a path that is valid UTF-8, a bytevector otherwise or for an abstract name, and `#f` for an unnamed socket, as an accepted connection's client usually is. A path longer than 107 bytes, or an abstract name longer than 108, raises `ENAMETOOLONG` before any call.

**The file is not removed on close.** As in Java, Python and Racket, and unlike Go. The library cannot tell whether the file at the path is still this socket's: another process may have replaced it, and Go's own source notes the race. The program that chose the path deletes it with Chez's `delete-file`.

**Peer credentials as three values.** `unix-socket-peer-credentials` returns the process id, user id and group id from `SO_PEERCRED`, Guile's `#(pid uid gid)` as values. Java's principal drops the process id; Go and Python return the raw `ucred`. The values are those of the peer when it connected (or, for `unix-socket-pair`, when the pair was made). An unconnected socket raises `ENOTCONN`, as Java does; Linux itself would give process id 0 and user id 4294967295.

**Datagrams and messages.** `unix-socket-send` and `unix-socket-receive` are `send` and `recv`; `unix-socket-receive-from` also returns the sender, as Go's `ReadFromUnix` and Python's `recvfrom`. On a stream socket `unix-socket-send` writes the whole bytevector, as Python's `sendall`. A datagram longer than the size asked for loses its tail, as in every source above. All writes pass `MSG_NOSIGNAL`, so a closed peer raises `EPIPE` whatever the process does with `SIGPIPE` (Chicken's warning).

**Passing descriptors.** `unix-socket-send-descriptors` and `unix-socket-receive-descriptors` are Python's `send_fds` and `recv_fds` over `SCM_RIGHTS`. Received descriptors are close-on-exec (`MSG_CMSG_CLOEXEC`, as Go). The receiver needs no count: its control buffer holds the kernel's limit of 253 descriptors per message and a credentials message besides, so none is ever dropped for lack of room. A stream socket carries descriptors only with at least one byte of data (measured: a zero-byte `sendmsg` sent nothing), so the bytevector must not be empty there.

**Errors are conditions.** A failed call raises a condition of type `&unix-socket-error`, a subtype of R6RS's `&i/o`, whose `errno` field is the error's name as a lowercase symbol (`econnrefused`, `epipe`), with a `&who`, the system's message and the irritants. A failure about an address also carries the R6RS file condition for it, naming the address: `&i/o-file-does-not-exist` for `ENOENT`, `&i/o-file-protection` for `EACCES` and `EPERM`, `&i/o-file-already-exists` for `EADDRINUSE`, and `&i/o-filename` otherwise. Wrong arguments and a closed socket raise `&assertion`, as Chez does.

**Descriptors in and out.** `unix-socket-descriptor` gives the socket's descriptor, for `poll` loops and for passing; `descriptor->unix-socket` takes ownership of one, as systemd's socket activation or `unix-socket-receive-descriptors` hands over, and reads its type from `SO_TYPE`. All sockets the library makes are close-on-exec.

## Left out

- Non-blocking mode and an event loop: each wait has its own thread, which threaded Chez supports, and `unix-socket-wait` covers time limits.
- General `getsockopt` and `setsockopt` (buffer sizes, `SO_PASSCRED`, timeouts): no use has asked for them, and `SO_RCVTIMEO` would make Chez's fd ports see `EAGAIN` on a blocking descriptor.
- Receiving credentials as messages (`SCM_CREDENTIALS`): `SO_PEERCRED` answers who connected, which is what servers check.
- Linux's automatic binding to an unused abstract name: a datagram client that wants replies binds a name of its own.
- Removing a stale socket file: the rule for deciding that a file is stale (a refused connection) belongs to the program.

## Other systems

The library runs only on Linux. On macOS and the BSDs:

- `sockaddr_un` starts with a length byte and holds 104 bytes of path, and there is no abstract namespace.
- `SO_PEERCRED` does not exist: `getpeereid` gives the user and group, and macOS adds `LOCAL_PEERPID` for the process id (FreeBSD's `LOCAL_PEERCRED` gives an `xucred`).
- macOS has no `SOCK_CLOEXEC`, `accept4`, `MSG_NOSIGNAL` or `MSG_CMSG_CLOEXEC`: the flags are set with `fcntl` after each call, a window in which another thread's `fork` and `exec` inherits the descriptor, and `SO_NOSIGPIPE` replaces `MSG_NOSIGNAL`. FreeBSD has all four.
- macOS has no `SOCK_SEQPACKET` for Unix sockets.
- The constants (`SOL_SOCKET` is `0xffff`) and error numbers differ.
- Whether `shutdown` wakes a thread blocked in `accept` there was not checked.
