(import (chezscheme) (test) (unix-socket))

(define folder
  (let ([f (format "~a/chez-unix-socket-stream-~a" (or (getenv "TMPDIR") "/tmp") (get-process-id))])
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

(define text (make-transcoder (utf-8-codec) (eol-style lf)))

(define (text-ports s)
  (values (unix-socket-input-port s (buffer-mode block) text)
          (unix-socket-output-port s (buffer-mode block) text)))

(define (say! out line) (put-string out line) (newline out) (flush-output-port out))

(define (bytevector-append . parts)
  (let ([whole (make-bytevector (fold-left + 0 (map bytevector-length parts)))])
    (fold-left (lambda (at part)
                 (bytevector-copy! part 0 whole at (bytevector-length part))
                 (+ at (bytevector-length part)))
               0 parts)
    whole))

(define (errno-of c) (and (unix-socket-error? c) (unix-socket-error-errno c)))

(define-syntax errno-raised
  (syntax-rules ()
    [(_ e) (guard (c [(unix-socket-error? c) (unix-socket-error-errno c)]) e #f)]))

(define (elapsed thunk)
  (let ([start (current-time 'time-monotonic)])
    (thunk)
    (let ([d (time-difference (current-time 'time-monotonic) start)])
      (+ (time-second d) (/ (time-nanosecond d) 1e9)))))

;; Lets a thread reach its blocking call before the test acts on it.
(define (pause) (sleep (make-time 'time-duration 100000000 0)))

(test "unix-listen and unix-connect: lines go both ways through textual ports"
  (let* ([path (in-folder "echo")] [server (unix-listen path)] [client (unix-connect path)]
         [served (unix-socket-accept server)])
    (let-values ([(client-in client-out) (text-ports client)] [(served-in served-out) (text-ports served)])
      (say! client-out "hello")
      (check-equal? "hello" (get-line served-in))
      (say! served-out "héllo back")
      (check-equal? "héllo back" (get-line client-in))
      (for-each close-port (list client-in client-out served-in served-out)))
    (for-each unix-socket-close! (list client served server))
    (delete-file path)))

(test "unix-socket-address names the listener's and the accepted socket's path; the client is unnamed"
  (let* ([path (in-folder "names")] [server (unix-listen path)] [client (unix-connect path)]
         [served (unix-socket-accept server)])
    (check-equal? path (unix-socket-address server))
    (check-equal? path (unix-socket-address served))
    (check-equal? #f (unix-socket-address client))
    (check-equal? path (unix-socket-peer-address client))
    (check-equal? #f (unix-socket-peer-address served))
    (check-equal? 'enotconn (errno-raised (unix-socket-peer-address server)))
    (for-each unix-socket-close! (list client served server))
    (delete-file path)))

(define getuid (begin (load-shared-object #f) (foreign-procedure "getuid" () unsigned-32)))
(define getgid (foreign-procedure "getgid" () unsigned-32))

(define (credentials->list c)
  (list (unix-credentials-pid c) (unix-credentials-uid c) (unix-credentials-gid c)))

(test "peer credentials give this process's id, user and group at both ends of a connection and of a pair; a listener has no peer"
  (let* ([path (in-folder "credentials")] [server (unix-listen path)] [client (unix-connect path)]
         [served (unix-socket-accept server)])
    (check-equal? (list (get-process-id) (getuid) (getgid))
      (credentials->list (unix-socket-peer-credentials served)))
    (check-equal? (list (get-process-id) (getuid) (getgid))
      (credentials->list (unix-socket-peer-credentials client)))
    (check-equal? 'enotconn (errno-raised (unix-socket-peer-credentials server)))
    (for-each unix-socket-close! (list client served server))
    (delete-file path))
  (let-values ([(a b) (unix-socket-pair (unix-socket-type stream))])
    (check-equal? (list (get-process-id) (getuid) (getgid))
      (credentials->list (unix-socket-peer-credentials b)))
    (unix-socket-close! a)
    (unix-socket-close! b)))

(test "a server thread accepts clients from eight threads and answers each on a thread of its own"
  (let* ([path (in-folder "many")] [server (unix-listen path)] [clients 8])
    (define (serve s)
      (let-values ([(in out) (text-ports s)])
        (say! out (string-upcase (get-line in)))
        (close-port in)
        (close-port out)
        (unix-socket-close! s)))
    (define (ask n)
      (let ([s (unix-connect path)])
        (let-values ([(in out) (text-ports s)])
          (say! out (format "client ~a" n))
          (let ([answer (get-line in)])
            (close-port in)
            (close-port out)
            (unix-socket-close! s)
            answer))))
    (let* ([acceptor (fork-thread
                       (lambda ()
                         (let loop ([n 0] [handlers '()])
                           (if (= n clients)
                               (for-each thread-join handlers)
                               (let ([s (unix-socket-accept server)])
                                 (loop (+ n 1) (cons (fork-thread (lambda () (serve s))) handlers)))))))]
           [answers (make-vector clients #f)]
           [askers (map (lambda (n) (fork-thread (lambda () (vector-set! answers n (ask n)))))
                        (iota clients))])
      (for-each thread-join askers)
      (thread-join acceptor)
      (check-equal? (list->vector (map (lambda (n) (format "CLIENT ~a" n)) (iota clients))) answers))
    (unix-socket-close! server)
    (delete-file path)))

(test "two threads talk over a pair: a hundred pings, each answered in order"
  (let-values ([(a b) (unix-socket-pair (unix-socket-type stream))])
    (let ([ponger (fork-thread
                    (lambda ()
                      (let-values ([(in out) (text-ports b)])
                        (let loop ()
                          (let ([line (get-line in)])
                            (unless (eof-object? line)
                              (say! out (string-append "pong" (substring line 4 (string-length line))))
                              (loop))))
                        (close-port in)
                        (close-port out)
                        (unix-socket-close! b))))])
      (let-values ([(in out) (text-ports a)])
        (check-equal? (map (lambda (n) (format "pong ~a" n)) (iota 100))
          (map (lambda (n) (say! out (format "ping ~a" n)) (get-line in)) (iota 100)))
        (close-port out)
        (unix-socket-shutdown-output! a)
        (thread-join ponger)
        (check (eof-object? (get-line in)))
        (close-port in)))
    (unix-socket-close! a)))

(test "a closed peer: reading gives end of file; sending raises EPIPE; a port's write raises an i/o error"
  (let-values ([(a b) (unix-socket-pair (unix-socket-type stream))])
    (unix-socket-close! b)
    (check (eof-object? (unix-socket-receive a 10)))
    (let ([in (unix-socket-input-port a)])
      (check (eof-object? (get-u8 in)))
      (close-port in))
    (check-equal? 'epipe (errno-raised (unix-socket-send a (bytevector 1 2 3))))
    (let ([out (unix-socket-output-port a)])
      (put-bytevector out (bytevector 1 2 3))
      (check-raises i/o-error? (flush-output-port out))
      (guard (c [(i/o-error? c) #t]) (close-port out)))
    (unix-socket-close! a)))

(test "the socket and its ports each hold the connection: the peer sees the end only when all are closed"
  (let-values ([(a b) (unix-socket-pair (unix-socket-type stream))])
    (let ([out (unix-socket-output-port a)])
      (unix-socket-close! a)
      (check-equal? #f (unix-socket-wait-input b 0.05))
      (put-bytevector out (bytevector 7))
      (flush-output-port out)
      (check-equal? (bytevector 7) (unix-socket-receive b 10))
      (close-port out)
      (check (eof-object? (unix-socket-receive b 10))))
    (unix-socket-close! b)))

(test "shutting down the output ends the peer's input while the peer can still answer"
  (let-values ([(a b) (unix-socket-pair (unix-socket-type stream))])
    (unix-socket-send a (string->utf8 "question"))
    (unix-socket-shutdown-output! a)
    (let ([in (unix-socket-input-port b)])
      (check-equal? (string->utf8 "question") (get-bytevector-all in))
      (close-port in))
    (unix-socket-send b (string->utf8 "answer"))
    (check-equal? (string->utf8 "answer") (unix-socket-receive a 100))
    (check-equal? 'epipe (errno-raised (unix-socket-send a (bytevector 1))))
    (unix-socket-close! a)
    (unix-socket-close! b)))

(test "shutting down the input makes the socket's own reads end"
  (let-values ([(a b) (unix-socket-pair (unix-socket-type stream))])
    (unix-socket-shutdown-input! a)
    (check (eof-object? (unix-socket-receive a 10)))
    (unix-socket-send a (bytevector 1))
    (check-equal? (bytevector 1) (unix-socket-receive b 10))
    (unix-socket-close! a)
    (unix-socket-close! b)))

(test "unix-socket-shutdown! from another thread wakes a thread blocked in accept and one blocked in a port read"
  (let* ([path (in-folder "wake")] [server (unix-listen path)] [accept-result #f])
    (let ([acceptor (fork-thread
                      (lambda ()
                        (set! accept-result (errno-raised (unix-socket-accept server)))))])
      (pause)
      (unix-socket-shutdown! server)
      (thread-join acceptor)
      (check-equal? 'einval accept-result))
    (unix-socket-close! server)
    (delete-file path))
  (let-values ([(a b) (unix-socket-pair (unix-socket-type stream))])
    (let* ([read-result #f]
           [reader (fork-thread
                     (lambda ()
                       (let ([in (unix-socket-input-port a)])
                         (set! read-result (get-u8 in))
                         (close-port in))))])
      (pause)
      (unix-socket-shutdown! a)
      (thread-join reader)
      (check (eof-object? read-result)))
    (unix-socket-close! a)
    (unix-socket-close! b)))

(test "unix-socket-shutdown! wakes a thread blocked in a send to a peer that reads nothing"
  (let-values ([(a b) (unix-socket-pair (unix-socket-type stream))])
    (let* ([result #f]
           [sender (fork-thread
                     (lambda ()
                       (set! result (errno-raised (unix-socket-send a (make-bytevector (* 8 1024 1024) 1))))))])
      (pause)
      (check-equal? #f result)
      (unix-socket-shutdown! a)
      (thread-join sender)
      (check-equal? 'epipe result))
    (unix-socket-close! a)
    (unix-socket-close! b)))

(test "threads blocked in accept, a port read, a receive and a wait do not hold up a collection"
  (let* ([path (in-folder "collect")] [server (unix-listen path)])
    (let-values ([(a b) (unix-socket-pair (unix-socket-type stream))]
                 [(x y) (unix-socket-pair (unix-socket-type datagram))])
      (let ([blocked (list (fork-thread (lambda () (errno-raised (unix-socket-accept server))))
                           (fork-thread (lambda () (let ([in (unix-socket-input-port a)]) (get-u8 in) (close-port in))))
                           (fork-thread (lambda () (unix-socket-receive b 10)))
                           (fork-thread (lambda () (unix-socket-wait-input x #f))))])
        (pause)
        (check (< (elapsed (lambda () (collect-rendezvous) (collect-rendezvous))) 0.5))
        (unix-socket-shutdown! server)
        (unix-socket-shutdown! a)
        (unix-socket-shutdown! b)
        (unix-socket-send y (bytevector 1))
        (for-each thread-join blocked))
      (for-each unix-socket-close! (list a b x y)))
    (unix-socket-close! server)
    (delete-file path)))

(test "unix-socket-wait-input: #f after its time with nothing ready; #t for a client to accept and for bytes to read"
  (let* ([path (in-folder "wait")] [server (unix-listen path)])
    (check-equal? #f (unix-socket-wait-input server 0.05))
    (let ([client (unix-connect path)])
      (check-equal? #t (unix-socket-wait-input server #f))
      (let ([served (unix-socket-accept server)])
        (check-equal? #f (unix-socket-wait-input served 0))
        (unix-socket-send client (bytevector 1))
        (check-equal? #t (unix-socket-wait-input served 5))
        (unix-socket-close! served))
      (unix-socket-close! client))
    (unix-socket-close! server)
    (delete-file path)))

(test "unix-socket-wait-input sees the socket, not a port's buffer: input-port-ready? does"
  (let-values ([(a b) (unix-socket-pair (unix-socket-type stream))])
    (unix-socket-send b (string->utf8 "one\ntwo\n"))
    (let ([in (unix-socket-input-port a (buffer-mode block) text)])
      (check-equal? "one" (get-line in))
      (check-equal? #f (unix-socket-wait-input a 0))
      (check (input-port-ready? in))
      (check-equal? "two" (get-line in))
      (close-port in))
    (unix-socket-close! a)
    (unix-socket-close! b)))

(test "unix-socket-send writes a whole large bytevector to a stream; unix-socket-receive reads it in pieces"
  (let-values ([(a b) (unix-socket-pair (unix-socket-type stream))])
    (let* ([size (* 4 1024 1024)]
           [data (let ([bv (make-bytevector size)])
                   (do ([i 0 (fx+ i 1)]) ((fx= i size) bv) (bytevector-u8-set! bv i (fxand i 255))))]
           [sender (fork-thread (lambda () (unix-socket-send a data) (unix-socket-shutdown-output! a)))]
           [received (let loop ([pieces '()])
                       (let ([piece (unix-socket-receive b 65536)])
                         (if (eof-object? piece)
                             (apply bytevector-append (reverse pieces))
                             (loop (cons piece pieces)))))])
      (thread-join sender)
      (check (bytevector=? data received)))
    (unix-socket-close! a)
    (unix-socket-close! b)))

(test "the socket file stays after close: connecting is refused, binding again finds it, deleting it frees the path"
  (let* ([path (in-folder "stale")] [server (unix-listen path)])
    (unix-socket-close! server)
    (check (file-exists? path))
    (let ([c (guard (c [#t c]) (unix-connect path))])
      (check (i/o-filename-error? c))
      (check-equal? path (i/o-error-filename c))
      (check-equal? 'econnrefused (errno-of c)))
    (let ([c (guard (c [#t c]) (unix-listen path))])
      (check (i/o-file-already-exists-error? c))
      (check-equal? 'eaddrinuse (errno-of c)))
    (delete-file path)
    (let ([again (unix-listen path)])
      (unix-socket-close! again))
    (delete-file path)))

(test "an unlinked path: new clients find nothing, while connections already made carry on"
  (let* ([path (in-folder "unlinked")] [server (unix-listen path)] [client (unix-connect path)]
         [served (unix-socket-accept server)])
    (delete-file path)
    (check-raises i/o-file-does-not-exist-error? (unix-connect path))
    (check-equal? 'enoent (errno-raised (unix-connect path)))
    (unix-socket-send client (bytevector 1 2))
    (check-equal? (bytevector 1 2) (unix-socket-receive served 10))
    (check-equal? path (unix-socket-address server))
    (for-each unix-socket-close! (list client served server))))

(test "binding, setting the mode, then listening: the file is private before any client can connect"
  (let* ([path (in-folder "private")] [s (make-unix-socket (unix-socket-type stream))])
    (unix-socket-bind! s path)
    (check-equal? 'econnrefused (errno-raised (unix-connect path)))
    (chmod path #o600)
    (unix-socket-listen! s 1)
    (check-equal? #o600 (fxand (get-mode path) #o777))
    (let ([client (unix-connect path)])
      (unix-socket-close! (unix-socket-accept s))
      (unix-socket-close! client))
    (chmod path #o000)
    (let ([c (guard (c [#t c]) (unix-connect path))])
      (check (i/o-file-protection-error? c))
      (check-equal? 'eacces (errno-of c)))
    (unix-socket-close! s)
    (delete-file path)))

(test-with (abstract-names) "the abstract namespace: a name starting with byte 0 listens and connects with no file, and reads back as that bytevector"
  (let* ([name (bytevector-append (bytevector 0) (string->utf8 (format "chez-unix-socket-~a" (get-process-id))))]
         [server (unix-listen name)]
         [client (unix-connect name)]
         [served (unix-socket-accept server)])
    (check-equal? name (unix-socket-address server))
    (check-equal? name (unix-socket-peer-address client))
    (unix-socket-send client (bytevector 9))
    (check-equal? (bytevector 9) (unix-socket-receive served 1))
    (check-equal? 'eaddrinuse (errno-raised (unix-listen name)))
    (for-each unix-socket-close! (list client served server))
    (check-equal? 'econnrefused (errno-raised (unix-connect name)))))

(define unlink (foreign-procedure "unlink" (u8*) int))

(define raw-path (bytevector-append (string->utf8 (in-folder "raw-")) (bytevector #xff)))

;; APFS, macOS's file system, takes only UTF-8 names.
(if (eq? 'eilseq (errno-raised (unix-socket-close! (unix-listen raw-path))))
    (display "skipped, this file system takes only UTF-8 names: a path given as a bytevector\n")
    (test "a path given as a bytevector is a path in any encoding, read back as a bytevector when it is not UTF-8"
      (unlink (bytevector-append raw-path (bytevector 0)))
      (let ([server (unix-listen raw-path)])
        (check-equal? raw-path (unix-socket-address server))
        (unix-socket-close! server)
        (let ([client (guard (c [#t c]) (unix-connect raw-path))])
          (check-equal? 'econnrefused (errno-of client)))
        (check-equal? 0 (unlink (bytevector-append raw-path (bytevector 0)))))))

(load-shared-object #f)
(define fcntl (foreign-procedure (__varargs_after 2) "fcntl" (int int int) int))
(define (close-on-exec? fd) (= 1 (fxand 1 (fcntl fd 1 0))))

(test "every descriptor the library makes is close-on-exec: sockets, accepted sockets, pairs and port copies"
  (let* ([path (in-folder "cloexec")] [server (unix-listen path)] [client (unix-connect path)]
         [served (unix-socket-accept server)])
    (let-values ([(a b) (unix-socket-pair (unix-socket-type datagram))])
      (let ([in (unix-socket-input-port served)] [out (unix-socket-output-port client)])
        (check (for-all close-on-exec?
                 (list (unix-socket-descriptor server) (unix-socket-descriptor client)
                       (unix-socket-descriptor served) (unix-socket-descriptor a) (unix-socket-descriptor b)
                       (port-file-descriptor in) (port-file-descriptor out))))
        (check (not (= (port-file-descriptor in) (unix-socket-descriptor served))))
        (close-port in)
        (close-port out))
      (unix-socket-close! a)
      (unix-socket-close! b))
    (for-each unix-socket-close! (list client served server))
    (delete-file path)))

(test "unix-socket-wait-output: #f while the peer reads nothing and the buffer is full, #t once it reads"
  (let-values ([(a b) (unix-socket-pair (unix-socket-type stream))])
    (check-equal? #t (unix-socket-wait-output a 0))
    (unix-socket-send-buffer-size-set! a 4096)
    (let loop ([sent 0])
      (when (and (< sent 10000000) (unix-socket-wait-output a 0))
        (unix-socket-send a (make-bytevector 512 1))
        (loop (+ sent 512))))
    (check-equal? #f (unix-socket-wait-output a 0.05))
    (let loop ()
      (when (unix-socket-wait-input b 0)
        (unix-socket-receive b 65536)
        (loop)))
    (check-equal? #t (unix-socket-wait-output a 1))
    (unix-socket-close! a)
    (unix-socket-close! b)))

(define (this-scheme) (getenv "SCHEME"))

(define (library-path)
  (fold-right (lambda (entry rest)
                (string-append (car entry) "::" (cdr entry) (if (string=? rest "") "" ":") rest))
              "" (library-directories)))

(test "peer credentials name another process that connects: its own process id, and this user"
  (let* ([path (in-folder "other-process")] [script (in-folder "client.ss")] [server (unix-listen path)])
    (call-with-output-file script
      (lambda (p)
        (write `(import (chezscheme) (unix-socket)) p)
        (write `(let ([s (unix-connect ,path)])
                  (unix-socket-send s (string->utf8 (number->string (get-process-id))))
                  (unix-socket-receive s 1)
                  (unix-socket-close! s))
               p)))
    (let-values ([(from-child to-child pid)
                  (apply values (process (format "exec ~a -q --libdirs '~a' --script ~a"
                                           (this-scheme) (library-path) script)))])
      (let* ([served (unix-socket-accept server)]
             [said (string->number (utf8->string (unix-socket-receive served 32)))]
             [credentials (unix-socket-peer-credentials served)])
        (check-equal? said (unix-credentials-pid credentials))
        (check-equal? pid (unix-credentials-pid credentials))
        (check (not (= (get-process-id) (unix-credentials-pid credentials))))
        (check-equal? (list (getuid) (getgid))
          (list (unix-credentials-uid credentials) (unix-credentials-gid credentials)))
        (unix-socket-send served (bytevector 0))
        (check (eof-object? (unix-socket-receive served 1)))
        (unix-socket-close! served))
      (close-port from-child)
      (close-port to-child))
    (unix-socket-close! server)
    (delete-file path)
    (delete-file script)))

(define pthread-self (foreign-procedure "pthread_self" () unsigned-long))
(define pthread-kill (foreign-procedure "pthread_kill" (unsigned-long int) int))
;; SIGUSR1 is 10 on Linux and 30 on macOS.
(define sigusr1 (if (memq (machine-type) '(ta6osx tarm64osx)) 30 10))

(test "a signal reaching a thread in unix-socket-wait-input or unix-socket-receive does not end the call"
  (register-signal-handler sigusr1 (lambda (signal) (void)))
  (let-values ([(a b) (unix-socket-pair (unix-socket-type stream))])
    (let* ([thread-id #f] [result 'waiting]
           [waiter (fork-thread
                     (lambda ()
                       (set! thread-id (pthread-self))
                       (set! result (unix-socket-wait-input a #f))))])
      (pause)
      (check-equal? 0 (pthread-kill thread-id sigusr1))
      (pause)
      (check-equal? 'waiting result)
      (unix-socket-send b (bytevector 1))
      (thread-join waiter)
      (check-equal? #t result))
    (unix-socket-receive a 1)
    (let* ([thread-id #f] [result 'waiting]
           [receiver (fork-thread
                       (lambda ()
                         (set! thread-id (pthread-self))
                         (set! result (unix-socket-receive a 10))))])
      (pause)
      (check-equal? 0 (pthread-kill thread-id sigusr1))
      (pause)
      (check-equal? 'waiting result)
      (unix-socket-send b (bytevector 2))
      (thread-join receiver)
      (check-equal? (bytevector 2) result))
    (unix-socket-close! a)
    (unix-socket-close! b)))

;; Copied from the README, so this file tests the example the README gives.
(define (stale? path)
  (guard (c [(and (unix-socket-error? c) (eq? 'econnrefused (unix-socket-error-errno c))) #t])
    (unix-socket-close! (unix-connect path))
    #f))

(test "the README's stale-file idiom: a file nobody listens on is stale and replaced; a live one is not"
  (let* ([path (in-folder "stale-idiom")] [first (unix-listen path)])
    (check-equal? #f (stale? path))
    (unix-socket-close! (unix-socket-accept first))
    (unix-socket-close! first)
    (check-equal? #t (stale? path))
    (when (and (file-exists? path) (stale? path)) (delete-file path))
    (let ([second (unix-listen path)])
      (check-equal? #f (stale? path))
      (unix-socket-close! (unix-socket-accept second))
      (unix-socket-close! second))
    (delete-file path)))

(delete-directory folder)
