(library (unix-socket)
  (export unix-socket-type make-unix-socket unix-socket-pair unix-socket?
          unix-socket-bind! unix-socket-listen! unix-socket-accept unix-socket-connect!
          unix-listen unix-connect
          unix-socket-input-port unix-socket-output-port
          unix-socket-send unix-socket-receive unix-socket-receive-from
          unix-socket-send-message unix-socket-receive-message
          unix-message? unix-message-data unix-message-descriptors unix-message-sender
          unix-message-credentials unix-message-truncated?
          unix-socket-wait-input unix-socket-wait-output
          unix-socket-shutdown! unix-socket-shutdown-input! unix-socket-shutdown-output!
          unix-socket-close!
          unix-socket-address unix-socket-peer-address unix-socket-peer-credentials
          unix-credentials? unix-credentials-pid unix-credentials-uid unix-credentials-gid
          unix-socket-send-buffer-size unix-socket-send-buffer-size-set!
          unix-socket-receive-buffer-size unix-socket-receive-buffer-size-set!
          unix-socket-pass-credentials? unix-socket-pass-credentials-set!
          unix-socket-descriptor descriptor->unix-socket
          unix-socket-path-limit unix-socket-feature unix-socket-features unix-socket-supported?
          &unix-socket-error unix-socket-error? unix-socket-error-errno)
  (import (chezscheme))

  (include "build/unix-socket/layout.ss")

  (define-enumeration unix-socket-type (stream datagram seqpacket) unix-socket-types)

  (define-enumeration unix-socket-feature (seqpacket abstract-names credentials-passing) unix-socket-features)

  (define (unix-socket-supported? feature)
    (unless (enum-set-member? feature (enum-set-universe (unix-socket-features)))
      (assertion-violation 'unix-socket-supported? "not a Unix socket feature" feature))
    (and (memq feature features) #t))

  (define (unix-socket-path-limit) (fx- sockaddr-path-size 1))

  (define-condition-type &unix-socket-error &i/o
    make-unix-socket-error unix-socket-error?
    (errno unix-socket-error-errno))

;; A listener's wake is a pipe that unix-socket-shutdown! writes to, and
  ;; that unix-socket-accept waits on with the socket: macOS refuses to shut
  ;; a listener down, which on Linux returns a thread blocked in accept.
  (define-record-type descriptor-cell
    (sealed #t)
    (fields descriptor (mutable open?) (mutable wake) (mutable listening?))
    (protocol (lambda (new) (lambda (descriptor open?) (new descriptor open? #f #f)))))

  (define-record-type (unix-socket make-socket unix-socket?)
    (sealed #t)
    (fields (immutable cell socket-cell) (immutable type socket-type)))

  (define-record-type (unix-credentials make-credentials unix-credentials?)
    (sealed #t)
    (fields pid uid gid))

  (define-record-type (unix-message make-message unix-message?)
    (sealed #t)
    (fields data descriptors sender credentials truncated?))

  (define (socket-descriptor s) (descriptor-cell-descriptor (socket-cell s)))
  (define (socket-open? s) (descriptor-cell-open? (socket-cell s)))

  (define c-socket
    (begin
      (load-shared-object #f)
      (foreign-procedure __errno "socket" (int int int) int)))
  (define c-socketpair (foreign-procedure __errno "socketpair" (int int int u8*) int))
  (define c-listen (foreign-procedure __errno "listen" (int int) int))
  (define c-shutdown (foreign-procedure __errno "shutdown" (int int) int))
  (define c-close (foreign-procedure "close" (int) int))
  (define c-fcntl (foreign-procedure __errno (__varargs_after 2) "fcntl" (int int int) int))
  (define c-getsockopt (foreign-procedure __errno "getsockopt" (int int int u8* u8*) int))
  (define c-setsockopt (foreign-procedure __errno "setsockopt" (int int int u8* unsigned-32) int))
  (define c-getsockname (foreign-procedure __errno "getsockname" (int u8* u8*) int))
  (define c-getpeername (foreign-procedure __errno "getpeername" (int u8* u8*) int))
  (define c-strerror (foreign-procedure "strerror" (int) string))
  (define c-pipe (foreign-procedure __errno "pipe" (u8*) int))
  (define c-write (foreign-procedure "write" (int u8* size_t) ssize_t))
  ;; These can wait, on a peer or on a slow file system, so other threads
  ;; may collect meanwhile; they take only integers and locked bytevectors.
  (define c-bind (foreign-procedure __collect_safe __errno "bind" (int uptr unsigned-32) int))
  (define c-accept
    (if sock-cloexec
        (let ([accept4 (foreign-procedure __collect_safe __errno "accept4" (int uptr uptr int) int)])
          (lambda (fd) (accept4 fd 0 0 sock-cloexec)))
        (let ([accept (foreign-procedure __collect_safe __errno "accept" (int uptr uptr) int)])
          (lambda (fd) (accept fd 0 0)))))
  (define c-connect (foreign-procedure __collect_safe __errno "connect" (int uptr unsigned-32) int))
  (define c-sendto
    (foreign-procedure __collect_safe __errno "sendto" (int uptr size_t int uptr unsigned-32) ssize_t))
  (define c-recvfrom
    (foreign-procedure __collect_safe __errno "recvfrom" (int uptr size_t int uptr uptr) ssize_t))
  (define c-sendmsg (foreign-procedure __collect_safe __errno "sendmsg" (int uptr int) ssize_t))
  (define c-recvmsg (foreign-procedure __collect_safe __errno "recvmsg" (int uptr int) ssize_t))
  (define c-poll (foreign-procedure __collect_safe __errno "poll" (uptr unsigned-long int) int))

  ;; The system lowers any larger backlog to its limit, whatever it is set to.
  (define largest-backlog #x7FFFFFFF)
  (define no-credentials #xFFFFFFFF)
  ;; Linux's limit of descriptors in one message; macOS takes more.
  (define max-descriptors 253)
  (define msghdr-size (ftype-sizeof msghdr))
  (define iovec-size (ftype-sizeof iovec))

  (define (cmsg-align n) (fxlogand (fx+ n (fx- cmsg-alignment 1)) (fxlognot (fx- cmsg-alignment 1))))

  ;; Room for the kernel's limit of descriptors in one message and a
  ;; credentials message besides, so the kernel never closes descriptors
  ;; for lack of room.
  (define receive-control-size
    (fx+ (cmsg-align (fx+ cmsg-data-offset (fx* 4 max-descriptors)))
         (if (fxzero? credentials-size) 0 (cmsg-align (fx+ cmsg-data-offset credentials-size)))))

  (define type-codes `((stream . ,sock-stream) (datagram . ,sock-dgram) (seqpacket . ,sock-seqpacket)))

  (define (type->code type) (cdr (assq type type-codes)))

  (define (code->type code)
    (let ([entry (find (lambda (e) (fx= (cdr e) code)) type-codes)])
      (and entry (car entry))))

  (define (errno-name errno)
    (or (and (fx< 0 errno (vector-length errno-names)) (vector-ref errno-names errno))
        (string->symbol (format "errno-~a" errno))))

  (define (system-error who errno irritants)
    (raise (condition (make-unix-socket-error (errno-name errno)) (make-who-condition who)
                      (make-message-condition (c-strerror errno)) (make-irritants-condition irritants))))

  (define (address-error who address errno)
    (raise (condition (cond
                        [(fx= errno enoent) (make-i/o-file-does-not-exist-error address)]
                        [(or (fx= errno eacces) (fx= errno eperm)) (make-i/o-file-protection-error address)]
                        [(fx= errno eaddrinuse) (make-i/o-file-already-exists-error address)]
                        [else (make-i/o-filename-error address)])
                      (make-unix-socket-error (errno-name errno))
                      (make-who-condition who)
                      (make-message-condition (c-strerror errno))
                      (make-irritants-condition (list address)))))

  (define (check-open who s)
    (unless (unix-socket? s)
      (assertion-violation who "not a Unix socket" s))
    (unless (socket-open? s)
      (assertion-violation who "the Unix socket is closed" s)))

  (define (check-type who type)
    (unless (assq type type-codes)
      (assertion-violation who "not a Unix socket type" type)))

  (define (check-bytevector who bv)
    (unless (bytevector? bv)
      (assertion-violation who "not a bytevector" bv)))

  (define (check-size who size)
    (unless (and (fixnum? size) (fx> size 0))
      (assertion-violation who "not a positive size" size)))

  (define (check-descriptor who fd)
    (unless (and (fixnum? fd) (fx>= fd 0))
      (assertion-violation who "not a file descriptor" fd)))

  (define (check-seconds who seconds)
    (unless (or (not seconds) (and (real? seconds) (>= seconds 0) (not (infinite? seconds))))
      (assertion-violation who "not a number of seconds" seconds)))

  ;; A socket is registered with its cell as the representative, so the
  ;; guardian keeps only the descriptor, never the socket, reachable.
  (define socket-guardian (make-guardian))
  (define guardian-mutex (make-mutex))

  ;; Callers run this with interrupts disabled, from the call that made the
  ;; descriptor, so no escaping handler can come between and leak it.
  (define (own-descriptor fd type)
    (let* ([cell (make-descriptor-cell fd #t)] [s (make-socket cell type)])
      (socket-guardian s cell)
      s))

  (define (close-cell! cell)
    (when (descriptor-cell-open? cell)
      (descriptor-cell-open?-set! cell #f)
      (c-close (descriptor-cell-descriptor cell))
      (let ([wake (descriptor-cell-wake cell)])
        (when wake
          (c-close (car wake))
          (c-close (cdr wake))))))

  (define wake-mutex (make-mutex))

  ;; The pipe is made once, by the first listen or accept, with interrupts
  ;; off so an escaping handler cannot leak it.
  (define (cell-wake who cell)
    (let-values ([(wake errno)
                  (with-interrupts-disabled
                    (with-mutex wake-mutex
                      (if (descriptor-cell-wake cell)
                          (values (descriptor-cell-wake cell) 0)
                          (let ([fds (make-bytevector 8)])
                            (let-values ([(result errno) (c-pipe fds)])
                              (if (fx< result 0)
                                  (values #f errno)
                                  (let ([wake (cons (bytevector-s32-native-ref fds 0) (bytevector-s32-native-ref fds 4))])
                                    (c-fcntl (car wake) f-setfd fd-cloexec)
                                    (c-fcntl (cdr wake) f-setfd fd-cloexec)
                                    (let-values ([(flags errno) (c-fcntl (cdr wake) f-getfl 0)])
                                      (c-fcntl (cdr wake) f-setfl (fxior flags o-nonblock)))
                                    (descriptor-cell-wake-set! cell wake)
                                    (values wake 0))))))))])
      (unless wake (system-error who errno '()))
      wake))

  (define (wake-acceptors! s)
    (let ([wake (descriptor-cell-wake (socket-cell s))])
      (when wake (c-write (cdr wake) (bytevector 1) 1))))

  ;; Taking from a guardian is not atomic, so one thread drains at a time;
  ;; a thread that finds another draining skips it. Interrupts stay off so
  ;; an escaping handler cannot leave the mutex held.
  (define (close-dropped-sockets!)
    (with-interrupts-disabled
      (when (mutex-acquire guardian-mutex #f)
        (let loop ()
          (let ([cell (socket-guardian)])
            (when cell
              (close-cell! cell)
              (loop))))
        (mutex-release guardian-mutex))))

  ;; A bytevector handed to a __collect_safe call must not move while the
  ;; call runs. Interrupts stay off from the lock to the unlock, so an
  ;; escaping handler cannot leave a bytevector locked for good.
  (define-syntax with-locked
    (lambda (x)
      (syntax-case x ()
        [(_ ([address bv] ...) body1 body2 ...)
         (for-all identifier? #'(bv ...))
         #'(with-interrupts-disabled
             (dynamic-wind
               (lambda () (lock-object bv) ...)
               (lambda () (let ([address (object->reference-address bv)] ...) body1 body2 ...))
               (lambda () (unlock-object bv) ...)))])))

  ;; Each attempt is its own section, so between attempts interrupts are on
  ;; and a handler due, such as a keyboard interrupt, runs before the retry.
  (define (call-retrying-interrupted attempt)
    (let retry ()
      (let-values ([(result errno) (attempt)])
        (if (and (or (not result) (and (fixnum? result) (fx< result 0))) (fx= errno eintr))
            (retry)
            (values result errno)))))

  (define (empty-address? address)
    (or (equal? address "") (equal? address #vu8())))

  (define (address->bytes who address)
    (let ([bytes (cond
                   [(string? address)
                    (when (memv #\nul (string->list address))
                      (assertion-violation who "a path holds a NUL character" address))
                    (string->utf8 address)]
                   [(bytevector? address) address]
                   [else (assertion-violation who "not a Unix socket address" address)])])
      (when (fxzero? (bytevector-length bytes))
        (assertion-violation who "an empty Unix socket address" address))
      (let ([abstract? (fxzero? (bytevector-u8-ref bytes 0))])
        (when (and abstract? (not (unix-socket-supported? (unix-socket-feature abstract-names))))
          (address-error who address eprotonosupport))
        (when (fx> (bytevector-length bytes) (if abstract? sockaddr-path-size (unix-socket-path-limit)))
          (address-error who address enametoolong))
        bytes)))

  ;; A path's length counts its terminating NUL; an abstract name's NULs are
  ;; part of the name, so its length is exact. A sockaddr of the family
  ;; alone asks Linux to bind an unused abstract name.
  (define (address->sockaddr who address)
    (let ([sa (make-bytevector sockaddr-size 0)])
      (define (sockaddr length)
        (bytevector-uint-set! sa sockaddr-family af-unix (native-endianness) sockaddr-family-size)
        (when sockaddr-length (bytevector-u8-set! sa sockaddr-length length))
        (values sa length))
      (if (empty-address? address)
          (begin
            (unless (unix-socket-supported? (unix-socket-feature abstract-names))
              (address-error who address eprotonosupport))
            (sockaddr sockaddr-path))
          (let* ([bytes (address->bytes who address)] [n (bytevector-length bytes)])
            (bytevector-copy! bytes 0 sa sockaddr-path n)
            (sockaddr (fx+ sockaddr-path n (if (fxzero? (bytevector-u8-ref bytes 0)) 0 1)))))))

  (define (valid-utf8? bytes)
    (bytevector=? bytes (string->utf8 (utf8->string bytes))))

  (define (sockaddr->address sa sa-length)
    (let ([n (fx- (fxmin sa-length sockaddr-size) sockaddr-path)])
      (and (fx> n 0)
           (if (fxzero? (bytevector-u8-ref sa sockaddr-path))
               (and (unix-socket-supported? (unix-socket-feature abstract-names))
                    (let ([name (make-bytevector n)])
                      (bytevector-copy! sa sockaddr-path name 0 n)
                      name))
               (let* ([end (let loop ([end n])
                             (if (and (fx> end 0) (fxzero? (bytevector-u8-ref sa (fx+ sockaddr-path end -1))))
                                 (loop (fx- end 1))
                                 end))]
                      [path (make-bytevector end)])
                 (bytevector-copy! sa sockaddr-path path 0 end)
                 (if (valid-utf8? path) (utf8->string path) path))))))

  (define (make-length-cell n)
    (let ([cell (make-bytevector 4)])
      (bytevector-u32-native-set! cell 0 n)
      cell))

  ;; Where the call that makes a descriptor cannot make it close-on-exec,
  ;; or a send cannot be kept from raising SIGPIPE, the descriptor is set
  ;; so as soon as it is made. Neither call fails on a new socket.
  (define (prepare-descriptor! fd)
    (unless sock-cloexec (c-fcntl fd f-setfd fd-cloexec))
    (when so-nosigpipe
      (let ([one (make-bytevector 4)])
        (bytevector-s32-native-set! one 0 1)
        (c-setsockopt fd sol-socket so-nosigpipe one 4))))

  (define creation-flags (or sock-cloexec 0))

  (define (open-socket who type)
    (close-dropped-sockets!)
    (let-values ([(s errno) (with-interrupts-disabled
                              (let-values ([(fd errno) (c-socket af-unix (fxior (type->code type) creation-flags) 0)])
                                (values (and (fx>= fd 0) (begin (prepare-descriptor! fd) (own-descriptor fd type))) errno)))])
      (unless s (system-error who errno '()))
      s))

  (define (call-closing-on-failure s proc)
    (let ([done? #f])
      (dynamic-wind
        void
        (lambda () (let ([v (proc s)]) (set! done? #t) v))
        (lambda () (unless done? (unix-socket-close! s))))))

  (define (make-unix-socket type)
    (check-type 'make-unix-socket type)
    (open-socket 'make-unix-socket type))

  (define (unix-socket-pair type)
    (check-type 'unix-socket-pair type)
    (close-dropped-sockets!)
    (let ([fds (make-bytevector 8)])
      (let-values ([(a b errno)
                    (with-interrupts-disabled
                      (let-values ([(result errno)
                                    (c-socketpair af-unix (fxior (type->code type) creation-flags) 0 fds)])
                        (if (fx< result 0)
                            (values #f #f errno)
                            (let ([a (bytevector-s32-native-ref fds 0)] [b (bytevector-s32-native-ref fds 4)])
                              (prepare-descriptor! a)
                              (prepare-descriptor! b)
                              (values (own-descriptor a type) (own-descriptor b type) 0)))))])
        (unless a (system-error 'unix-socket-pair errno '()))
        (values a b))))

  (define (unix-socket-bind! s address)
    (check-open 'unix-socket-bind! s)
    (let-values ([(sa sa-length) (address->sockaddr 'unix-socket-bind! address)])
      (let-values ([(result errno) (with-locked ([sa-address sa])
                                     (c-bind (socket-descriptor s) sa-address sa-length))])
        (when (fx< result 0) (address-error 'unix-socket-bind! address errno)))))

  (define unix-socket-listen!
    (case-lambda
      [(s) (unix-socket-listen! s largest-backlog)]
      [(s backlog)
       (check-open 'unix-socket-listen! s)
       (unless (and (fixnum? backlog) (fx<= 0 backlog largest-backlog))
         (assertion-violation 'unix-socket-listen! "not a backlog" backlog))
       (let-values ([(result errno) (c-listen (socket-descriptor s) backlog)])
         (when (fx< result 0) (system-error 'unix-socket-listen! errno (list s))))
       (cell-wake 'unix-socket-listen! (socket-cell s))
       (descriptor-cell-listening?-set! (socket-cell s) #t)]))

  ;; macOS answers SO_ACCEPTCONN for no Unix socket, so a socket this
  ;; library made listen is known by its cell.
  (define (listening? s)
    (or (descriptor-cell-listening? (socket-cell s))
        (let ([value (make-bytevector 4 0)] [value-length (make-length-cell 4)])
          (let-values ([(result errno) (c-getsockopt (socket-descriptor s) sol-socket so-acceptconn value value-length)])
            (and (fx= result 0) (fx= 1 (bytevector-s32-native-ref value 0)))))))

  ;; A socket that is not listening is handed to accept at once, which
  ;; refuses it.
  (define (wait-to-accept s)
    (when (listening? s)
      (let ([wake (cell-wake 'unix-socket-accept (socket-cell s))] [fds (make-bytevector 16 0)])
        (bytevector-s32-native-set! fds 0 (socket-descriptor s))
        (bytevector-s16-native-set! fds 4 pollin)
        (bytevector-s32-native-set! fds 8 (car wake))
        (bytevector-s16-native-set! fds 12 pollin)
        (let-values ([(n errno) (call-retrying-interrupted
                                  (lambda () (with-locked ([address fds]) (c-poll address 2 -1))))])
          (when (fx< n 0) (system-error 'unix-socket-accept errno (list s)))
          (unless (fxzero? (bytevector-s16-native-ref fds 14))
            (system-error 'unix-socket-accept einval (list s)))))))

  ;; The wait and the socket's registration are one section with interrupts
  ;; off, so an escaping handler cannot drop an accepted descriptor; the
  ;; thread still lets others collect while it waits.
  (define (unix-socket-accept s)
    (check-open 'unix-socket-accept s)
    (close-dropped-sockets!)
    (wait-to-accept s)
    (let-values ([(accepted errno)
                  (call-retrying-interrupted
                    (lambda ()
                      (with-interrupts-disabled
                        (let-values ([(fd errno) (c-accept (socket-descriptor s))])
                          (values (and (fx>= fd 0) (begin (prepare-descriptor! fd) (own-descriptor fd (socket-type s))))
                                  errno)))))])
      (unless accepted (system-error 'unix-socket-accept errno (list s)))
      accepted))

  (define (unix-socket-connect! s address)
    (check-open 'unix-socket-connect! s)
    (let-values ([(sa sa-length) (address->sockaddr 'unix-socket-connect! (check-address 'unix-socket-connect! address))])
      (let-values ([(result errno) (call-retrying-interrupted
                                     (lambda ()
                                       (with-locked ([sa-address sa])
                                         (c-connect (socket-descriptor s) sa-address sa-length))))])
        (when (fx< result 0) (address-error 'unix-socket-connect! address errno)))))

  (define (check-address who address)
    (when (empty-address? address)
      (assertion-violation who "an empty Unix socket address" address))
    address)

  (define unix-listen
    (case-lambda
      [(address) (unix-listen address largest-backlog)]
      [(address backlog)
       (call-closing-on-failure (make-unix-socket 'stream)
         (lambda (s)
           (unix-socket-bind! s address)
           (unix-socket-listen! s backlog)
           s))]))

  (define (unix-connect address)
    (call-closing-on-failure (make-unix-socket 'stream)
      (lambda (s)
        (unix-socket-connect! s address)
        s)))

  ;; The copy is made and handed to its port in one section with interrupts
  ;; off, so the port, which Chez closes when it is closed or collected, is
  ;; its only holder.
  (define (open-port who open s b-mode transcoder)
    (check-open who s)
    (unless (buffer-mode? b-mode)
      (assertion-violation who "not a buffer mode" b-mode))
    (unless (or (not transcoder) (transcoder? transcoder))
      (assertion-violation who "not a transcoder" transcoder))
    (let-values ([(port errno)
                  (with-interrupts-disabled
                    (let-values ([(copy errno) (c-fcntl (socket-descriptor s) f-dupfd-cloexec 0)])
                      (if (fx< copy 0)
                          (values #f errno)
                          (let ([done? #f])
                            (dynamic-wind
                              void
                              (lambda () (let ([p (open copy b-mode transcoder)]) (set! done? #t) (values p 0)))
                              (lambda () (unless done? (c-close copy))))))))])
      (unless port (system-error who errno (list s)))
      port))

  (define unix-socket-input-port
    (case-lambda
      [(s) (unix-socket-input-port s (buffer-mode block) #f)]
      [(s b-mode) (unix-socket-input-port s b-mode #f)]
      [(s b-mode transcoder) (open-port 'unix-socket-input-port open-fd-input-port s b-mode transcoder)]))

  (define unix-socket-output-port
    (case-lambda
      [(s) (unix-socket-output-port s (buffer-mode block) #f)]
      [(s b-mode) (unix-socket-output-port s b-mode #f)]
      [(s b-mode transcoder) (open-port 'unix-socket-output-port open-fd-output-port s b-mode transcoder)]))

  (define (send-bytes who s bv start sa sa-length address)
    (let ([count (bytevector-length bv)] [no-address (make-bytevector 0)])
      (let loop ([sent start])
        (let-values ([(n errno)
                      (let ([sa (or sa no-address)])
                        (call-retrying-interrupted
                          (lambda ()
                            (with-locked ([base bv] [sa-address sa])
                              (c-sendto (socket-descriptor s) (fx+ base sent) (fx- count sent) msg-nosignal
                                        (if (fxzero? sa-length) 0 sa-address) sa-length)))))])
          (cond
            [(fx< n 0) (if address
                           (address-error who address errno)
                           (system-error who errno (list s)))]
            [(fx< (fx+ sent n) count) (loop (fx+ sent n))])))))

  (define unix-socket-send
    (case-lambda
      [(s bv)
       (check-open 'unix-socket-send s)
       (check-bytevector 'unix-socket-send bv)
       (send-bytes 'unix-socket-send s bv 0 #f 0 #f)]
      [(s bv address)
       (check-open 'unix-socket-send s)
       (check-bytevector 'unix-socket-send bv)
       (let-values ([(sa sa-length) (address->sockaddr 'unix-socket-send (check-address 'unix-socket-send address))])
         (send-bytes 'unix-socket-send s bv 0 sa sa-length address))]))

  (define (filled bv n)
    (if (fx= n (bytevector-length bv)) bv (bytevector-truncate! bv n)))

  (define (received s bv n)
    (if (and (fxzero? n) (not (eq? (socket-type s) 'datagram)))
        (eof-object)
        (filled bv n)))

  (define (receive-into who s size)
    (let ([bv (make-bytevector size)] [sa (make-bytevector sockaddr-size)] [sa-length (make-length-cell sockaddr-size)])
      (let-values ([(n errno) (call-retrying-interrupted
                                (lambda ()
                                  (with-locked ([base bv] [sa-address sa] [length-address sa-length])
                                    (c-recvfrom (socket-descriptor s) base size 0 sa-address length-address))))])
        (when (fx< n 0) (system-error who errno (list s)))
        (values (received s bv n) (sockaddr->address sa (bytevector-u32-native-ref sa-length 0))))))

  (define (unix-socket-receive s size)
    (check-open 'unix-socket-receive s)
    (check-size 'unix-socket-receive size)
    (let-values ([(data sender) (receive-into 'unix-socket-receive s size)])
      data))

  (define (unix-socket-receive-from s size)
    (check-open 'unix-socket-receive-from s)
    (check-size 'unix-socket-receive-from size)
    (receive-into 'unix-socket-receive-from s size))

  ;; One bytevector holds the msghdr, its iovec, the control buffer and the
  ;; sender's address, so one lock covers every pointer the call follows.
  (define (message-buffer control-size)
    (make-bytevector (fx+ msghdr-size iovec-size control-size sockaddr-size) 0))

  (define control-offset (fx+ msghdr-size iovec-size))

  (define (name-offset control-size) (fx+ msghdr-size iovec-size control-size))

  (define (fill-message! base data-address data-length control-size name-length)
    (let ([message (make-ftype-pointer msghdr base)]
          [iov (make-ftype-pointer iovec (fx+ base msghdr-size))])
      (ftype-set! iovec (base) iov data-address)
      (ftype-set! iovec (length) iov data-length)
      (ftype-set! msghdr (name) message (if (fxzero? name-length) 0 (fx+ base (name-offset control-size))))
      (ftype-set! msghdr (name-length) message name-length)
      (ftype-set! msghdr (iov) message (fx+ base msghdr-size))
      (ftype-set! msghdr (iov-length) message 1)
      (ftype-set! msghdr (control) message (if (fxzero? control-size) 0 (fx+ base control-offset)))
      (ftype-set! msghdr (control-length) message control-size)
      (ftype-set! msghdr (flags) message 0)))

  (define unix-socket-send-message
    (case-lambda
      [(s bv descriptors) (send-message s bv descriptors #f)]
      [(s bv descriptors address) (send-message s bv descriptors (check-address 'unix-socket-send-message address))]))

  (define (send-message s bv descriptors address)
    (define who 'unix-socket-send-message)
    (check-open who s)
    (check-bytevector who bv)
    (unless (and (list? descriptors) (for-all (lambda (fd) (and (fixnum? fd) (fx>= fd 0))) descriptors))
      (assertion-violation who "not a list of file descriptors" descriptors))
    (unless (fx<= (length descriptors) max-descriptors)
      (assertion-violation who "more than 253 descriptors" descriptors))
    ;; A stream socket sends no control message with no data.
    (when (and (eq? (socket-type s) 'stream) (fxzero? (bytevector-length bv)) (pair? descriptors))
      (assertion-violation who "a stream socket needs at least one byte to carry descriptors" bv))
    (let*-values ([(sa sa-length) (if address (address->sockaddr who address) (values #f 0))]
                  [(data-length) (fx* 4 (length descriptors))]
                  [(control-size) (if (null? descriptors) 0 (cmsg-align (fx+ cmsg-data-offset data-length)))]
                  [(message) (message-buffer control-size)])
      (when sa (bytevector-copy! sa 0 message (name-offset control-size) sockaddr-size))
      (unless (null? descriptors)
        (let ([at control-offset])
          (bytevector-uint-set! message (fx+ at cmsg-length) (fx+ cmsg-data-offset data-length) (native-endianness)
            cmsg-length-size)
          (bytevector-s32-native-set! message (fx+ at cmsg-level) sol-socket)
          (bytevector-s32-native-set! message (fx+ at cmsg-type) scm-rights)
          (let loop ([fds descriptors] [at (fx+ at cmsg-data-offset)])
            (unless (null? fds)
              (bytevector-s32-native-set! message at (car fds))
              (loop (cdr fds) (fx+ at 4))))))
      (let-values ([(n errno) (call-retrying-interrupted
                                (lambda ()
                                  (with-locked ([base message] [data-address bv])
                                    (fill-message! base data-address (bytevector-length bv) control-size sa-length)
                                    (c-sendmsg (socket-descriptor s) base msg-nosignal))))])
        (when (fx< n 0)
          (if address (address-error who address errno) (system-error who errno (list s))))
        (when (fx< n (bytevector-length bv))
          (send-bytes who s bv n sa sa-length address)))))

  (define (control-messages message control-length)
    (let loop ([at control-offset] [fds '()] [credentials #f])
      (let ([end (fx+ control-offset control-length)])
        (if (fx> (fx+ at cmsg-data-offset) end)
            (values (reverse fds) credentials)
            (let ([length (bytevector-uint-ref message (fx+ at cmsg-length) (native-endianness) cmsg-length-size)]
                  [level (bytevector-s32-native-ref message (fx+ at cmsg-level))]
                  [type (bytevector-s32-native-ref message (fx+ at cmsg-type))]
                  [data (fx+ at cmsg-data-offset)])
              (cond
                [(fx< length cmsg-data-offset) (values (reverse fds) credentials)]
                [(and (fx= level sol-socket) (fx= type scm-rights))
                 (loop (fx+ at (cmsg-align length))
                       (let next ([i 0] [fds fds])
                         (if (fx= i (fxquotient (fx- length cmsg-data-offset) 4))
                             fds
                             (next (fx+ i 1) (cons (bytevector-s32-native-ref message (fx+ data (fx* 4 i))) fds))))
                       credentials)]
                [(and scm-credentials (fx= level sol-socket) (fx= type scm-credentials))
                 (loop (fx+ at (cmsg-align length)) fds
                       (make-credentials (bytevector-s32-native-ref message data)
                                         (bytevector-u32-native-ref message (fx+ data 4))
                                         (bytevector-u32-native-ref message (fx+ data 8))))]
                [else (loop (fx+ at (cmsg-align length)) fds credentials)]))))))

  ;; Linux attaches credentials, all zero, to a stream's end of file, so on a
  ;; stream no byte means the end whatever came with it. A seqpacket end
  ;; carries nothing, which tells it from an empty message.
  (define (end-of-message-stream? s n fds credentials)
    (and (fxzero? n)
         (case (socket-type s)
           [(stream) #t]
           [(seqpacket) (and (null? fds) (not credentials))]
           [else #f])))

  ;; The call and the reading of the descriptors it delivers are one section
  ;; with interrupts off, so an escaping handler cannot drop them inside the
  ;; library. A handler that escapes as the section ends can still lose the
  ;; returned message and its descriptors, as any raw value on its way to a
  ;; caller; a caller that must not lose them receives inside its own
  ;; with-interrupts-disabled.
  (define (receive-message-once s bv message)
    (with-interrupts-disabled
      (let-values ([(n errno control-length name-length flags)
                    (with-locked ([base message] [data-address bv])
                      (fill-message! base data-address (bytevector-length bv) receive-control-size sockaddr-size)
                      (let-values ([(n errno) (c-recvmsg (socket-descriptor s) base msg-cmsg-cloexec)]
                                   [(header) (make-ftype-pointer msghdr base)])
                        (values n errno
                                (ftype-ref msghdr (control-length) header)
                                (ftype-ref msghdr (name-length) header)
                                (ftype-ref msghdr (flags) header))))])
        (if (fx< n 0)
            (values #f errno)
            (let*-values ([(fds credentials) (control-messages message control-length)]
                          [(end?) (end-of-message-stream? s n fds credentials)])
              (when (fxzero? msg-cmsg-cloexec)
                (for-each (lambda (fd) (c-fcntl fd f-setfd fd-cloexec)) fds))
              (values
                (make-message
                  (if end? (eof-object) (filled bv n))
                  fds
                  (let ([sa (make-bytevector sockaddr-size)])
                    (bytevector-copy! message (name-offset receive-control-size) sa 0 sockaddr-size)
                    (sockaddr->address sa name-length))
                  (and (not end?) credentials)
                  (fxlogtest flags msg-trunc))
                0))))))

  (define (unix-socket-receive-message s size)
    (define who 'unix-socket-receive-message)
    (check-open who s)
    (check-size who size)
    (let ([bv (make-bytevector size)] [message (message-buffer receive-control-size)])
      (let-values ([(result errno) (call-retrying-interrupted
                                     (lambda () (receive-message-once s bv message)))])
        (unless result (system-error who errno (list s)))
        result)))

  (define (milliseconds-until deadline)
    (let ([left (time-difference deadline (current-time 'time-monotonic))])
      (if (< (time-second left) 0)
          0
          (exact (min #x7FFFFFFF (ceiling (+ (* (time-second left) 1000) (/ (time-nanosecond left) 1000000))))))))

  (define (seconds->deadline seconds)
    (let* ([nanoseconds (exact (ceiling (* seconds 1000000000)))]
           [duration (make-time 'time-duration (remainder nanoseconds 1000000000) (quotient nanoseconds 1000000000))])
      (add-duration (current-time 'time-monotonic) duration)))

  ;; Linux never restarts poll after a signal handler runs, so the wait
  ;; starts again with the time left.
  (define (wait who s seconds events)
    (check-open who s)
    (check-seconds who seconds)
    (let ([deadline (and seconds (seconds->deadline seconds))] [fds (make-bytevector 8 0)])
      (bytevector-s32-native-set! fds 0 (socket-descriptor s))
      (bytevector-s16-native-set! fds 4 events)
      (let retry ()
        (let-values ([(n errno) (with-locked ([address fds])
                                  (c-poll address 1 (if deadline (milliseconds-until deadline) -1)))])
          (cond
            [(fx> n 0) #t]
            [(fxzero? n) #f]
            [(fx= errno eintr) (retry)]
            [else (system-error who errno (list s))])))))

  (define (unix-socket-wait-input s seconds) (wait 'unix-socket-wait-input s seconds pollin))
  (define (unix-socket-wait-output s seconds) (wait 'unix-socket-wait-output s seconds pollout))

  ;; A connection already gone is shut down: macOS refuses to shut down a
  ;; listener, or a socket whose peer has shut the connection down, with
  ;; ENOTCONN, where Linux does it.
  (define (shutdown who s how)
    (check-open who s)
    (let-values ([(result errno) (c-shutdown (socket-descriptor s) how)])
      (unless (fx= how shut-wr) (wake-acceptors! s))
      (when (and (fx< result 0) (not (fx= errno enotconn)))
        (system-error who errno (list s)))))

  (define (unix-socket-shutdown! s) (shutdown 'unix-socket-shutdown! s shut-rdwr))
  (define (unix-socket-shutdown-input! s) (shutdown 'unix-socket-shutdown-input! s shut-rd))
  (define (unix-socket-shutdown-output! s) (shutdown 'unix-socket-shutdown-output! s shut-wr))

  (define (unix-socket-close! s)
    (unless (unix-socket? s)
      (assertion-violation 'unix-socket-close! "not a Unix socket" s))
    (with-interrupts-disabled (close-cell! (socket-cell s))))

  (define (read-name who s get-name)
    (check-open who s)
    (let ([sa (make-bytevector sockaddr-size)] [sa-length (make-length-cell sockaddr-size)])
      (let-values ([(result errno) (get-name (socket-descriptor s) sa sa-length)])
        (when (fx< result 0) (system-error who errno (list s)))
        (sockaddr->address sa (bytevector-u32-native-ref sa-length 0)))))

  (define (unix-socket-address s) (read-name 'unix-socket-address s c-getsockname))

  (define (descriptor-family who fd)
    (let ([sa (make-bytevector sockaddr-size 0)] [sa-length (make-length-cell sockaddr-size)])
      (let-values ([(result errno) (c-getsockname fd sa sa-length)])
        (when (fx< result 0) (system-error who errno (list fd)))
        (bytevector-uint-ref sa sockaddr-family (native-endianness) sockaddr-family-size))))
  (define (unix-socket-peer-address s) (read-name 'unix-socket-peer-address s c-getpeername))

  (define (get-option who fd level option size)
    (let ([value (make-bytevector size 0)] [value-length (make-length-cell size)])
      (let-values ([(result errno) (c-getsockopt fd level option value value-length)])
        (when (fx< result 0) (system-error who errno (list fd)))
        value)))

  (define (int-option who fd option)
    (bytevector-s32-native-ref (get-option who fd sol-socket option 4) 0))

  (define (set-int-option! who s option n)
    (let ([value (make-bytevector 4)])
      (bytevector-s32-native-set! value 0 n)
      (let-values ([(result errno) (c-setsockopt (socket-descriptor s) sol-socket option value 4)])
        (when (fx< result 0) (system-error who errno (list s n))))))

  ;; Linux answers for a socket with no peer too: a listener gets its own
  ;; credentials from listen, and an unconnected socket or a datagram socket
  ;; given a default address gets user -1, which an unmapped user never
  ;; reads as (it reads as the overflow id). macOS refuses the option, with
  ;; EINVAL, on a socket that has no peer credentials, such as a datagram
  ;; socket.
  (define (unix-socket-peer-credentials s)
    (define who 'unix-socket-peer-credentials)
    (check-open who s)
    (let ([fd (socket-descriptor s)]
          [value (make-bytevector peer-credentials-size 0)]
          [value-length (make-length-cell peer-credentials-size)])
      (let-values ([(result errno)
                    (c-getsockopt fd peer-credentials-level peer-credentials-option value value-length)])
        (when (fx< result 0) (system-error who (if (fx= errno einval) enotconn errno) (list s))))
      (when (or (= (bytevector-u32-native-ref value peer-credentials-uid) no-credentials) (listening? s))
        (system-error who enotconn (list s)))
      (make-credentials (if peer-credentials-pid
                            (bytevector-s32-native-ref value peer-credentials-pid)
                            (bytevector-s32-native-ref (get-option who fd peer-credentials-level peer-pid-option 4) 0))
                        (bytevector-u32-native-ref value peer-credentials-uid)
                        (bytevector-u32-native-ref value peer-credentials-gid))))

  (define (buffer-size who s option)
    (check-open who s)
    (int-option who (socket-descriptor s) option))

  (define (buffer-size-set! who s option size)
    (check-open who s)
    (unless (and (fixnum? size) (fx< 0 size #x40000000))
      (assertion-violation who "not a buffer size" size))
    (set-int-option! who s option size))

  (define (unix-socket-send-buffer-size s)
    (buffer-size 'unix-socket-send-buffer-size s so-sndbuf))
  (define (unix-socket-send-buffer-size-set! s size)
    (buffer-size-set! 'unix-socket-send-buffer-size-set! s so-sndbuf size))
  (define (unix-socket-receive-buffer-size s)
    (buffer-size 'unix-socket-receive-buffer-size s so-rcvbuf))
  (define (unix-socket-receive-buffer-size-set! s size)
    (buffer-size-set! 'unix-socket-receive-buffer-size-set! s so-rcvbuf size))

  (define (check-passing-credentials who s)
    (unless so-passcred (system-error who enoprotoopt (list s))))

  (define (unix-socket-pass-credentials? s)
    (check-open 'unix-socket-pass-credentials? s)
    (check-passing-credentials 'unix-socket-pass-credentials? s)
    (not (fxzero? (int-option 'unix-socket-pass-credentials? (socket-descriptor s) so-passcred))))

  (define (unix-socket-pass-credentials-set! s pass?)
    (check-open 'unix-socket-pass-credentials-set! s)
    (unless (boolean? pass?)
      (assertion-violation 'unix-socket-pass-credentials-set! "not a boolean" pass?))
    (check-passing-credentials 'unix-socket-pass-credentials-set! s)
    (set-int-option! 'unix-socket-pass-credentials-set! s so-passcred (if pass? 1 0)))

  (define (unix-socket-descriptor s)
    (check-open 'unix-socket-descriptor s)
    (socket-descriptor s))

  ;; The family is read from the socket's own address: macOS has no
  ;; SO_DOMAIN.
  (define (descriptor->unix-socket fd)
    (define who 'descriptor->unix-socket)
    (check-descriptor who fd)
    (unless (fx= (descriptor-family who fd) af-unix)
      (assertion-violation who "not a Unix socket" fd))
    (let ([type (code->type (int-option who fd so-type))])
      (unless type
        (assertion-violation who "not a stream, datagram or seqpacket socket" fd))
      (let-values ([(result errno) (c-fcntl fd f-setfd fd-cloexec)])
        (when (fx< result 0) (system-error who errno (list fd))))
      (prepare-descriptor! fd)
      (close-dropped-sockets!)
      (with-interrupts-disabled (own-descriptor fd type))))

  (record-writer (record-type-descriptor unix-socket)
    (lambda (s p wr)
      (if (socket-open? s)
          (fprintf p "#<unix-socket ~a ~a>" (socket-type s) (socket-descriptor s))
          (fprintf p "#<unix-socket ~a closed>" (socket-type s)))))

  (record-writer (record-type-descriptor unix-credentials)
    (lambda (c p wr)
      (fprintf p "#<unix-credentials pid ~a uid ~a gid ~a>"
        (unix-credentials-pid c) (unix-credentials-uid c) (unix-credentials-gid c)))))
