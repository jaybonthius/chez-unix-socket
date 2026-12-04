(import (chezscheme) (test) (unix-socket))

(define folder
  (let ([f (format "~a/chez-unix-socket-messages-~a" (or (getenv "TMPDIR") "/tmp") (get-process-id))])
    (mkdir f)
    f))

(define (in-folder name) (string-append folder "/" name))

;; A test of what only some systems' Unix sockets have reports itself
;; skipped on the others.
(define-syntax test-with
  (syntax-rules ()
    [(_ (feature ...) name body ...)
     (if (for-all unix-socket-supported? (list (unix-socket-feature feature) ...))
         (test name body ...)
         (printf "skipped, this system has no ~{~a~^ or ~}: ~a\n" '(feature ...) name))]))

(define-syntax errno-raised
  (syntax-rules ()
    [(_ e) (guard (c [(unix-socket-error? c) (unix-socket-error-errno c)]) e #f)]))

(define (bound-datagram-socket name)
  (let ([s (make-unix-socket (unix-socket-type datagram))])
    (unix-socket-bind! s (in-folder name))
    s))

(test "datagrams: each send is one message, received whole with its sender's path"
  (let ([a (bound-datagram-socket "a")] [b (bound-datagram-socket "b")])
    (unix-socket-send a (string->utf8 "one") (in-folder "b"))
    (unix-socket-send a (string->utf8 "two") (in-folder "b"))
    (let-values ([(data sender) (unix-socket-receive-from b 100)])
      (check-equal? (string->utf8 "one") data)
      (check-equal? (in-folder "a") sender))
    (check-equal? (string->utf8 "two") (unix-socket-receive b 100))
    (unix-socket-close! a)
    (unix-socket-close! b)
    (delete-file (in-folder "a"))
    (delete-file (in-folder "b"))))

(test "a datagram longer than the size asked for loses its tail; an empty datagram is an empty bytevector"
  (let ([a (bound-datagram-socket "c")] [b (bound-datagram-socket "d")])
    (unix-socket-send a (string->utf8 "abcdef") (in-folder "d"))
    (check-equal? (string->utf8 "abc") (unix-socket-receive b 3))
    (unix-socket-send a (bytevector) (in-folder "d"))
    (check-equal? (bytevector) (unix-socket-receive b 3))
    (check-equal? #f (unix-socket-wait-input b 0))
    (unix-socket-close! a)
    (unix-socket-close! b)
    (delete-file (in-folder "c"))
    (delete-file (in-folder "d"))))

(test "a connected datagram socket sends without an address; an unbound sender is received as #f"
  (let ([b (bound-datagram-socket "e")] [a (make-unix-socket (unix-socket-type datagram))])
    (unix-socket-connect! a (in-folder "e"))
    (unix-socket-send a (bytevector 5))
    (let-values ([(data sender) (unix-socket-receive-from b 10)])
      (check-equal? (bytevector 5) data)
      (check-equal? #f sender))
    (check-equal? (in-folder "e") (unix-socket-peer-address a))
    (unix-socket-close! a)
    (unix-socket-close! b)
    (delete-file (in-folder "e"))))

(test "sending a datagram to a path with no socket raises does-not-exist naming the path"
  (let ([a (make-unix-socket (unix-socket-type datagram))])
    (let ([c (guard (c [#t c]) (unix-socket-send a (bytevector 1) (in-folder "nobody")))])
      (check (i/o-file-does-not-exist-error? c))
      (check-equal? (in-folder "nobody") (i/o-error-filename c))
      (check-equal? 'enoent (unix-socket-error-errno c)))
    ;; Linux says the socket is not connected; macOS that it has no address
    ;; to send to.
    (check (memq (errno-raised (unix-socket-send a (bytevector 1))) '(enotconn edestaddrreq)))
    (unix-socket-close! a)))

(test "a datagram pair keeps message boundaries in both directions"
  (let-values ([(a b) (unix-socket-pair (unix-socket-type datagram))])
    (unix-socket-send a (bytevector 1 2))
    (unix-socket-send a (bytevector 3))
    (unix-socket-send b (bytevector 4))
    (check-equal? (bytevector 1 2) (unix-socket-receive b 10))
    (check-equal? (bytevector 3) (unix-socket-receive b 10))
    (check-equal? (bytevector 4) (unix-socket-receive a 10))
    (unix-socket-close! a)
    (unix-socket-close! b)))

(test-with (seqpacket) "seqpacket: a listener accepts connections that keep message boundaries and end with end of file"
  (let* ([path (in-folder "packets")] [server (make-unix-socket (unix-socket-type seqpacket))])
    (unix-socket-bind! server path)
    (unix-socket-listen! server)
    (let ([client (make-unix-socket (unix-socket-type seqpacket))])
      (unix-socket-connect! client path)
      (let ([served (unix-socket-accept server)])
        (unix-socket-send client (bytevector 1 2 3))
        (unix-socket-send client (bytevector 4))
        (check-equal? (bytevector 1 2 3) (unix-socket-receive served 10))
        (check-equal? (bytevector 4) (unix-socket-receive served 10))
        (unix-socket-close! client)
        (check (eof-object? (unix-socket-receive served 10)))
        (unix-socket-close! served)))
    (unix-socket-close! server)
    (delete-file path)))

(define (read-file path) (call-with-input-file path get-string-all))

(load-shared-object #f)
(define fcntl (foreign-procedure (__varargs_after 2) "fcntl" (int int int) int))
(define (close-on-exec? fd) (= 1 (fxand 1 (fcntl fd 1 0))))

(define (receive-message s size)
  (let ([m (unix-socket-receive-message s size)])
    (values (unix-message-data m) (unix-message-descriptors m))))

(test "descriptors pass over a stream pair with their bytes; the received copies are close-on-exec"
  (let-values ([(a b) (unix-socket-pair (unix-socket-type stream))])
    (let* ([path (in-folder "passed.txt")]
           [file (open-file-output-port path (file-options no-fail) (buffer-mode none))]
           [other (open-file-output-port (in-folder "other.txt") (file-options no-fail) (buffer-mode none))])
      (unix-socket-send-message a (string->utf8 "files")
        (list (port-file-descriptor file) (port-file-descriptor other)))
      (close-port file)
      (close-port other)
      (let ([m (unix-socket-receive-message b 100)])
        (check-equal? (string->utf8 "files") (unix-message-data m))
        (check-equal? #f (unix-message-sender m))
        (check-equal? #f (unix-message-credentials m))
        (check-equal? #f (unix-message-truncated? m))
        (let ([fds (unix-message-descriptors m)])
          (check-equal? 2 (length fds))
          (check (for-all close-on-exec? fds))
          (let ([out (open-fd-output-port (car fds) (buffer-mode block) (native-transcoder))])
            (put-string out "written through a passed descriptor")
            (close-port out))
          (close-port (open-fd-output-port (cadr fds)))))
      (check-equal? "written through a passed descriptor" (read-file path))
      (delete-file path)
      (delete-file (in-folder "other.txt")))
    (unix-socket-send-message a (bytevector 1) '())
    (let-values ([(data fds) (receive-message b 10)])
      (check-equal? (bytevector 1) data)
      (check-equal? '() fds))
    (unix-socket-close! a)
    (let-values ([(data fds) (receive-message b 10)])
      (check (eof-object? data))
      (check-equal? '() fds))
    (unix-socket-close! b)))

(test "a socket passed as a descriptor is adopted with descriptor->unix-socket and keeps its type"
  (let-values ([(a b) (unix-socket-pair (unix-socket-type stream))]
               [(x y) (unix-socket-pair (unix-socket-type datagram))])
    (unix-socket-send-message a (bytevector 0) (list (unix-socket-descriptor x)))
    (unix-socket-close! x)
    (let-values ([(data fds) (receive-message b 1)])
      (let ([adopted (descriptor->unix-socket (car fds))])
        (unix-socket-send adopted (bytevector 1 2))
        (unix-socket-send adopted (bytevector 3))
        (check-equal? (bytevector 1 2) (unix-socket-receive y 10))
        (check-equal? (bytevector 3) (unix-socket-receive y 10))
        (check (string=? "#<unix-socket datagram" (substring (format "~a" adopted) 0 22)))
        (unix-socket-close! adopted)))
    (for-each unix-socket-close! (list a b y))))

(test "an adopted descriptor becomes close-on-exec, as every descriptor the library makes"
  (let-values ([(a b) (unix-socket-pair (unix-socket-type stream))])
    (let ([plain ((foreign-procedure "dup" (int) int) (unix-socket-descriptor a))])
      (check (not (close-on-exec? plain)))
      (let ([adopted (descriptor->unix-socket plain)])
        (check (close-on-exec? (unix-socket-descriptor adopted)))
        (unix-socket-close! adopted)))
    (unix-socket-close! a)
    (unix-socket-close! b)))

(test "descriptors sent with a megabyte on a stream arrive with its first bytes; the rest follows"
  (let-values ([(a b) (unix-socket-pair (unix-socket-type stream))])
    (let* ([size (* 1024 1024)]
           [data (make-bytevector size 42)]
           [file (open-file-output-port (in-folder "big.txt") (file-options no-fail))]
           [sender (fork-thread
                     (lambda ()
                       (unix-socket-send-message a data (list (port-file-descriptor file)))
                       (unix-socket-shutdown-output! a)))])
      (let-values ([(first fds) (receive-message b size)])
        (let loop ([total (bytevector-length first)])
          (let ([piece (unix-socket-receive b 65536)])
            (if (eof-object? piece)
                (check-equal? size total)
                (loop (+ total (bytevector-length piece))))))
        (check-equal? 1 (length fds))
        (close-port (open-fd-output-port (car fds))))
      (thread-join sender)
      (close-port file)
      (delete-file (in-folder "big.txt")))
    (unix-socket-close! a)
    (unix-socket-close! b)))

(test "a datagram may carry descriptors with no bytes; a stream may not"
  (let-values ([(a b) (unix-socket-pair (unix-socket-type datagram))])
    (let ([file (open-file-output-port (in-folder "empty.txt") (file-options no-fail))])
      (unix-socket-send-message a (bytevector) (list (port-file-descriptor file)))
      (let-values ([(data fds) (receive-message b 10)])
        (check-equal? (bytevector) data)
        (check-equal? 1 (length fds))
        (close-port (open-fd-output-port (car fds))))
      (close-port file)
      (delete-file (in-folder "empty.txt")))
    (unix-socket-close! a)
    (unix-socket-close! b))
  (let-values ([(a b) (unix-socket-pair (unix-socket-type stream))])
    (check-raises assertion-violation? (unix-socket-send-message a (bytevector) (list 0)))
    (check-raises assertion-violation? (unix-socket-send-message a (bytevector 1) (list -1)))
    (check-raises assertion-violation? (unix-socket-send-message a (bytevector 1) (iota 254)))
    (check-raises assertion-violation? (unix-socket-send-message a (bytevector 1) '() ""))
    (check-equal? 'ebadf (errno-raised (unix-socket-send-message a (bytevector 1) (list 9999))))
    (unix-socket-close! a)
    (unix-socket-close! b)))

(test "a message sent to an address reaches that datagram socket with descriptors and the sender's path"
  (let ([a (bound-datagram-socket "message-a")] [b (bound-datagram-socket "message-b")]
        [file (open-file-output-port (in-folder "addressed.txt") (file-options no-fail))])
    (unix-socket-send-message a (bytevector 1 2) (list (port-file-descriptor file)) (in-folder "message-b"))
    (let ([m (unix-socket-receive-message b 10)])
      (check-equal? (bytevector 1 2) (unix-message-data m))
      (check-equal? (in-folder "message-a") (unix-message-sender m))
      (check-equal? 1 (length (unix-message-descriptors m)))
      (close-port (open-fd-output-port (car (unix-message-descriptors m)))))
    (check (i/o-file-does-not-exist-error?
             (guard (c [#t c]) (unix-socket-send-message a (bytevector 1) '() (in-folder "nobody")))))
    (close-port file)
    (for-each unix-socket-close! (list a b))
    (for-each (lambda (name) (delete-file (in-folder name))) '("message-a" "message-b" "addressed.txt"))))

(test "unix-socket-receive-message reports a datagram cut short to the size asked for"
  (let-values ([(a b) (unix-socket-pair (unix-socket-type datagram))])
    (unix-socket-send a (make-bytevector 100 7))
    (let ([m (unix-socket-receive-message b 10)])
      (check-equal? (make-bytevector 10 7) (unix-message-data m))
      (check-equal? #t (unix-message-truncated? m)))
    (unix-socket-send a (make-bytevector 10 7))
    (check-equal? #f (unix-message-truncated? (unix-socket-receive-message b 10)))
    (unix-socket-close! a)
    (unix-socket-close! b)))

(define getuid (foreign-procedure "getuid" () unsigned-32))
(define getgid (foreign-procedure "getgid" () unsigned-32))

(define (credentials->list c)
  (list (unix-credentials-pid c) (unix-credentials-uid c) (unix-credentials-gid c)))

(test-with (credentials-passing) "a datagram socket that passes credentials learns each sender's process, user and group"
  (let ([b (bound-datagram-socket "passcred")] [a (make-unix-socket (unix-socket-type datagram))])
    (check-equal? #f (unix-socket-pass-credentials? b))
    (unix-socket-pass-credentials-set! b #t)
    (check-equal? #t (unix-socket-pass-credentials? b))
    (unix-socket-send a (bytevector 3) (in-folder "passcred"))
    (let ([m (unix-socket-receive-message b 10)])
      (check-equal? (bytevector 3) (unix-message-data m))
      (check-equal? (list (get-process-id) (getuid) (getgid)) (credentials->list (unix-message-credentials m))))
    (unix-socket-pass-credentials-set! b #f)
    (unix-socket-send a (bytevector 4) (in-folder "passcred"))
    (check-equal? #f (unix-message-credentials (unix-socket-receive-message b 10)))
    (check-raises assertion-violation? (unix-socket-pass-credentials-set! b 1))
    (unix-socket-close! a)
    (unix-socket-close! b)
    (delete-file (in-folder "passcred"))))

(test "peer credentials: a datagram pair answers where the system gives it any, else raises ENOTCONN; a connected datagram socket has none"
  (let-values ([(a b) (unix-socket-pair (unix-socket-type datagram))])
    ;; macOS gives a datagram socket no peer credentials.
    (check (member (guard (c [(unix-socket-error? c) (unix-socket-error-errno c)])
                     (credentials->list (unix-socket-peer-credentials a)))
                   (list (list (get-process-id) (getuid) (getgid)) 'enotconn)))
    (unix-socket-close! a)
    (unix-socket-close! b))
  (let ([b (bound-datagram-socket "creds")] [a (make-unix-socket (unix-socket-type datagram))])
    (unix-socket-connect! a (in-folder "creds"))
    (check-equal? 'enotconn (errno-raised (unix-socket-peer-credentials a)))
    (unix-socket-close! a)
    (unix-socket-close! b)
    (delete-file (in-folder "creds"))))

(test-with (abstract-names) "an empty address binds a datagram socket to an unused abstract name, to which replies come"
  (let ([client (make-unix-socket (unix-socket-type datagram))] [server (bound-datagram-socket "replies")])
    (unix-socket-bind! client "")
    (let ([name (unix-socket-address client)])
      (check (bytevector? name))
      (check-equal? 0 (bytevector-u8-ref name 0))
      (check (> (bytevector-length name) 1))
      (unix-socket-send client (bytevector 1) (in-folder "replies"))
      (let-values ([(data sender) (unix-socket-receive-from server 10)])
        (check-equal? name sender)
        (unix-socket-send server (bytevector 2) sender))
      (check-equal? (bytevector 2) (unix-socket-receive client 10)))
    (let ([other (make-unix-socket (unix-socket-type datagram))])
      (unix-socket-bind! other (bytevector))
      (check (not (equal? (unix-socket-address client) (unix-socket-address other))))
      (unix-socket-close! other))
    (check-raises assertion-violation? (unix-connect ""))
    (check-raises assertion-violation? (unix-socket-send client (bytevector 1) ""))
    (unix-socket-close! client)
    (unix-socket-close! server)
    (delete-file (in-folder "replies"))))

(test "buffer sizes: at least the size set, which Linux doubles; a datagram larger than the default send buffer needs a larger one"
  (let-values ([(a b) (unix-socket-pair (unix-socket-type datagram))])
    (let ([big (make-bytevector 300000 1)])
      (check-equal? 'emsgsize (errno-raised (unix-socket-send a big)))
      (unix-socket-send-buffer-size-set! a 400000)
      (check (>= (unix-socket-send-buffer-size a) 400000))
      (unix-socket-receive-buffer-size-set! b 400000)
      (check (>= (unix-socket-receive-buffer-size b) 400000))
      (unix-socket-send a big)
      (check-equal? big (unix-socket-receive b 400000)))
    (unix-socket-send-buffer-size-set! a 8192)
    (check (memv (unix-socket-send-buffer-size a) '(8192 16384)))
    (check-raises assertion-violation? (unix-socket-send-buffer-size-set! a 0))
    (check-raises assertion-violation? (unix-socket-receive-buffer-size-set! a #x40000000))
    (unix-socket-close! a)
    (unix-socket-close! b)))

(test-with (credentials-passing) "end of file on a stream socket that passes credentials is the end-of-file object, with no credentials"
  (let-values ([(a b) (unix-socket-pair (unix-socket-type stream))])
    (unix-socket-pass-credentials-set! b #t)
    (unix-socket-send a (bytevector 5))
    (unix-socket-close! a)
    (let ([m (unix-socket-receive-message b 10)])
      (check-equal? (bytevector 5) (unix-message-data m))
      (check-equal? (list (get-process-id) (getuid) (getgid)) (credentials->list (unix-message-credentials m))))
    (let ([m (unix-socket-receive-message b 10)])
      (check (eof-object? (unix-message-data m)))
      (check-equal? #f (unix-message-credentials m)))
    (unix-socket-close! b)))

(test-with (seqpacket credentials-passing) "a seqpacket socket that passes credentials tells an empty message from end of file"
  (let-values ([(a b) (unix-socket-pair (unix-socket-type seqpacket))])
    (unix-socket-pass-credentials-set! b #t)
    (unix-socket-send a (bytevector))
    (unix-socket-close! a)
    (let ([m (unix-socket-receive-message b 10)])
      (check-equal? (bytevector) (unix-message-data m))
      (check-equal? (get-process-id) (unix-credentials-pid (unix-message-credentials m))))
    (let ([m (unix-socket-receive-message b 10)])
      (check (eof-object? (unix-message-data m)))
      (check-equal? #f (unix-message-credentials m)))
    (unix-socket-close! b)))

(define pthread-self (foreign-procedure "pthread_self" () unsigned-long))
(define pthread-kill (foreign-procedure "pthread_kill" (unsigned-long int) int))
;; SIGUSR2 is 12 on Linux and 31 on macOS.
(define sigusr2 (if (memq (machine-type) '(ta6osx tarm64osx)) 31 12))
(define (open-descriptor-count) (length (directory-list "/dev/fd")))

;; The README's remedy for the window in which an escaping handler can lose
;; received descriptors: receive inside the caller's own section.
(test "a receive inside the caller's with-interrupts-disabled keeps every descriptor when a handler escapes"
  (register-signal-handler sigusr2 (lambda (signal) (raise 'stop)))
  (let ([main (pthread-self)] [before (open-descriptor-count)])
    (do ([i 0 (fx+ i 1)]) ((fx= i 20))
      (let-values ([(a b) (unix-socket-pair (unix-socket-type stream))])
        (let* ([file (open-file-output-port (in-folder "kept.txt") (file-options no-fail))]
               [received #f]
               [sender (fork-thread
                         (lambda ()
                           (sleep (make-time 'time-duration 20000000 0))
                           (unix-socket-send-message a (bytevector 1) (list (port-file-descriptor file)))
                           (pthread-kill main sigusr2)))])
          (check-equal? 'stop
            (guard (c [(eq? c 'stop) c])
              (with-interrupts-disabled
                (set! received (unix-socket-receive-message b 10)))
              ;; A slow machine may take a while to deliver the signal.
              (let wait ([tries 0])
                (when (fx< tries 500)
                  (sleep (make-time 'time-duration 10000000 0))
                  (wait (fx+ tries 1))))
              'no-signal))
          (thread-join sender)
          (check (unix-message? received))
          (for-each (lambda (fd) (close-port (open-fd-output-port fd))) (unix-message-descriptors received))
          (close-port file))
        (unix-socket-close! a)
        (unix-socket-close! b)))
    (delete-file (in-folder "kept.txt"))
    (check-equal? before (open-descriptor-count))))

(delete-directory folder)
