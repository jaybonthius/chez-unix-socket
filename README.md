# chez-unix-socket

Unix-domain sockets for threaded Chez Scheme 10.4.1 on Linux: listen, accept and connect by path or abstract name, read and write through Chez ports, send datagrams, learn who connected, and pass file descriptors. It binds the C library with `foreign-procedure` and needs no C of its own. [DESIGN.md](DESIGN.md) gives each choice and its prior art.

```scheme
(import (chezscheme) (unix-socket))

(define text (make-transcoder (utf-8-codec) (eol-style lf)))

(define server (unix-listen "/run/user/1000/echo"))
(let loop ()
  (let ([client (unix-socket-accept server)])
    (fork-thread
      (lambda ()
        (let ([in (unix-socket-input-port client (buffer-mode block) text)]
              [out (unix-socket-output-port client (buffer-mode block) text)])
          (let-values ([(pid uid gid) (unix-socket-peer-credentials client)])
            (put-string out (format "hello, user ~a: ~a\n" uid (get-line in))))
          (close-port in)
          (close-port out)
          (unix-socket-close! client))))
    (loop)))
```

| Form | What it does |
|---|---|
| `(unix-socket-type name)` | `stream`, `datagram` or `seqpacket`, checked when the form is expanded; procedures also take the symbol |
| `(make-unix-socket type)` | a new socket, not yet bound or connected |
| `(unix-socket-pair type)` | two sockets connected to each other, as two values |
| `(unix-socket-bind! s address)` | gives the socket an address: for a path, makes the socket file |
| `(unix-socket-listen! s)`, `(unix-socket-listen! s backlog)` | accepts connections on a bound `stream` or `seqpacket` socket; the backlog defaults to the system's limit |
| `(unix-socket-accept s)` | waits for a connection and returns a socket for it |
| `(unix-socket-connect! s address)` | connects to a listening socket, or gives a `datagram` socket its default destination |
| `(unix-listen address)`, `(unix-listen address backlog)` | a `stream` socket bound to `address` and listening |
| `(unix-connect address)` | a `stream` socket connected to `address` |
| `(unix-socket-input-port s)`, `(unix-socket-input-port s b-mode)`, `(unix-socket-input-port s b-mode transcoder)` | a Chez file-descriptor port reading the socket, binary or, given a transcoder, textual; the arguments are those of `open-fd-input-port` |
| `(unix-socket-output-port s ...)` | the same for writing, as `open-fd-output-port` |
| `(unix-socket-send s bytevector)`, `(unix-socket-send s bytevector address)` | sends the whole bytevector, as one message on a `datagram` or `seqpacket` socket; with an address, to that address |
| `(unix-socket-receive s size)` | up to `size` bytes as a bytevector, waiting for some; the end-of-file object when a `stream` or `seqpacket` peer has gone. A message longer than `size` loses the rest |
| `(unix-socket-receive-from s size)` | the same, and the sender's address, as two values |
| `(unix-socket-send-descriptors s bytevector descriptors)` | sends a list of 1 to 253 open file descriptors with the bytevector, which must not be empty on a `stream` socket; the peer gets copies |
| `(unix-socket-receive-descriptors s size)` | as `unix-socket-receive`, and the list of descriptors that came with the bytes, as two values; each is a new close-on-exec descriptor the caller must close |
| `(unix-socket-wait s seconds)` | waits until a receive, a read or an accept would not wait, `seconds` at most, or with no limit when `seconds` is `#f`; `#t` when ready, else `#f` |
| `(unix-socket-shutdown-input! s)`, `(unix-socket-shutdown-output! s)`, `(unix-socket-shutdown! s)` | ends the connection for reading, writing, or both, for every holder of the socket and its ports: after `shutdown-output!` the peer reads end of file; after `shutdown-input!` reads here end; `shutdown!` also returns a thread blocked in `unix-socket-accept` |
| `(unix-socket-close! s)` | closes the socket's descriptor; closing twice does nothing. The socket file stays: delete it with `delete-file` |
| `(unix-socket-address s)`, `(unix-socket-peer-address s)` | the socket's own address and its peer's, `#f` when unnamed |
| `(unix-socket-peer-credentials s)` | the peer's process id, user id and group id when it connected, as three values |
| `(unix-socket-descriptor s)` | the socket's descriptor, still the socket's to close |
| `(descriptor->unix-socket descriptor)` | a socket on an open descriptor, such as one received or inherited; the socket owns it from then on |
| `unix-socket?`, `unix-socket-error?`, `unix-socket-error-errno` | the predicates, and the name of the error in a `&unix-socket-error` condition |

An address is a string, a file path, or a bytevector of raw path bytes; a bytevector whose first byte is 0 is a name in Linux's abstract namespace, which makes no file. Addresses read back are strings for paths in UTF-8 and bytevectors otherwise. A path holds at most 107 bytes and an abstract name 108.

A failed call raises `&unix-socket-error`, a subtype of `&i/o`, whose errno is the error's lowercase name, such as `econnrefused` or `epipe`. A failure about an address also carries R6RS's file condition naming it: `&i/o-file-does-not-exist`, `&i/o-file-protection`, `&i/o-file-already-exists` (`eaddrinuse`) or `&i/o-filename`. Bad arguments and closed sockets raise `&assertion`.

Every descriptor the library makes is close-on-exec, and writes never raise `SIGPIPE`.

## Threads

Accepting, connecting, receiving, sending and waiting let other threads run and collect meanwhile, and so do the ports' reads and writes. One socket may be used by several threads at once for different things: one thread accepting while another shuts the listener down, or a reader thread on the input port and a writer thread on the output port. A port belongs to one thread at a time, as every Chez port does.

Each port reads or writes its own copy of the socket's descriptor, so closing a port closes only that copy. A connection lasts while the socket or any of its ports is open: close all of them, or call `unix-socket-shutdown-output!`, for the peer to see the end.

Chez cannot interrupt a thread, and closing a socket does not wake a thread blocked on it. To stop such a thread, shut the socket down: a thread in `unix-socket-accept` then raises with `einval`, and one reading gets end of file. Close the socket only after every thread using it has returned, since its number may be reused at once for another file.

## Other systems

The library runs on Linux only. macOS and the BSDs have no abstract namespace or `SO_PEERCRED`, hold 104 bytes of path, and differ in constants and flags; DESIGN.md lists what a port would change.

## Building and testing

```sh
make SCHEME=/path/to/chez-10.4.1/scheme deps build
make SCHEME=/path/to/chez-10.4.1/scheme test
```

The tests need [chez-test](https://github.com/jaybonthius/chez-test), found beside this library or at `TEST_DIR`, and make their sockets in a folder of their own under `TMPDIR`. Programs import `(unix-socket)` with `--libdirs /path/to/chez-unix-socket/src::/path/to/chez-unix-socket/build/obj/src`. `CAP` prefixes every build and test process.
