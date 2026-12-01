(library (unix-socket)
  (export unix-socket-type make-unix-socket unix-socket-pair unix-socket?
          unix-socket-bind! unix-socket-listen! unix-socket-accept unix-socket-connect!
          unix-listen unix-connect
          unix-socket-input-port unix-socket-output-port
          unix-socket-send unix-socket-receive unix-socket-receive-from
          unix-socket-send-descriptors unix-socket-receive-descriptors
          unix-socket-wait
          unix-socket-shutdown! unix-socket-shutdown-input! unix-socket-shutdown-output!
          unix-socket-close!
          unix-socket-address unix-socket-peer-address unix-socket-peer-credentials
          unix-socket-descriptor descriptor->unix-socket
          &unix-socket-error unix-socket-error? unix-socket-error-errno)
  (import (chezscheme))

  (define-enumeration unix-socket-type (stream datagram seqpacket) unix-socket-types)

  (define-condition-type &unix-socket-error &i/o
    make-unix-socket-error unix-socket-error?
    (errno unix-socket-error-errno))

  (define-record-type (unix-socket make-socket unix-socket?)
    (sealed #t)
    (fields (immutable descriptor socket-descriptor)
            (immutable type socket-type)
            (mutable open? socket-open? socket-open?-set!)))

  (define-ftype sockaddr-un
    (struct [family unsigned-short] [path (array 108 unsigned-8)]))
  (define-ftype ucred
    (struct [pid int] [uid unsigned-32] [gid unsigned-32]))
  (define-ftype iovec
    (struct [base uptr] [length size_t]))
  (define-ftype msghdr
    (struct [name uptr] [name-length unsigned-32] [iov uptr] [iov-length size_t]
            [control uptr] [control-length size_t] [flags int]))
  (define-ftype cmsghdr
    (struct [length size_t] [level int] [type int]))

  (define c-socket
    (begin
      (load-shared-object #f)
      (foreign-procedure __errno "socket" (int int int) int)))
  (define c-socketpair (foreign-procedure __errno "socketpair" (int int int uptr) int))
  (define c-bind (foreign-procedure __errno "bind" (int uptr unsigned-32) int))
  (define c-listen (foreign-procedure __errno "listen" (int int) int))
  (define c-shutdown (foreign-procedure __errno "shutdown" (int int) int))
  (define c-close (foreign-procedure "close" (int) int))
  (define c-fcntl (foreign-procedure __errno (__varargs_after 2) "fcntl" (int int int) int))
  (define c-getsockopt (foreign-procedure __errno "getsockopt" (int int int uptr uptr) int))
  (define c-getsockname (foreign-procedure __errno "getsockname" (int uptr uptr) int))
  (define c-getpeername (foreign-procedure __errno "getpeername" (int uptr uptr) int))
  (define c-strerror (foreign-procedure "strerror" (int) string))
  ;; These wait, so other threads may collect meanwhile; they take only
  ;; integers, foreign memory and locked bytevectors.
  (define c-accept4 (foreign-procedure __collect_safe __errno "accept4" (int uptr uptr int) int))
  (define c-connect (foreign-procedure __collect_safe __errno "connect" (int uptr unsigned-32) int))
  (define c-sendto
    (foreign-procedure __collect_safe __errno "sendto" (int uptr size_t int uptr unsigned-32) ssize_t))
  (define c-recvfrom
    (foreign-procedure __collect_safe __errno "recvfrom" (int uptr size_t int uptr uptr) ssize_t))
  (define c-sendmsg (foreign-procedure __collect_safe __errno "sendmsg" (int uptr int) ssize_t))
  (define c-recvmsg (foreign-procedure __collect_safe __errno "recvmsg" (int uptr int) ssize_t))
  (define c-poll (foreign-procedure __collect_safe __errno "poll" (uptr unsigned-long int) int))

  (define af-unix 1)
  (define sock-cloexec #o2000000)
  (define sol-socket 1)
  (define so-type 3)
  (define so-peercred 17)
  (define so-domain 39)
  (define scm-rights 1)
  (define msg-nosignal #x4000)
  (define msg-cmsg-cloexec #x40000000)
  (define dupfd-cloexec 1030)
  (define shut-rd 0)
  (define shut-wr 1)
  (define shut-rdwr 2)
  (define pollin 1)
  (define somaxconn 4096)
  (define eintr 4)
  (define eperm 1)
  (define enoent 2)
  (define eacces 13)
  (define eaddrinuse 98)
  (define enametoolong 36)
  (define enotconn 107)
  (define sockaddr-size (ftype-sizeof sockaddr-un))
  (define path-offset 2)
  (define max-descriptors 253)
  (define cmsg-header-size (ftype-sizeof cmsghdr))

  (define (cmsg-align n) (fxlogand (fx+ n 7) (fxlognot 7)))

  ;; Room for the kernel's limit of descriptors in one message and a
  ;; credentials message besides, so the kernel never closes descriptors
  ;; for lack of room.
  (define control-size
    (fx+ (cmsg-align (fx+ cmsg-header-size (fx* 4 max-descriptors)))
         (cmsg-align (fx+ cmsg-header-size 12))))

  (define type-codes '((stream . 1) (datagram . 2) (seqpacket . 5)))

  (define (type->code type) (cdr (assq type type-codes)))

  (define (code->type code)
    (let ([entry (find (lambda (e) (fx= (cdr e) code)) type-codes)])
      (and entry (car entry))))

  (define errno-names
    '#(#f eperm enoent esrch eintr eio enxio e2big enoexec ebadf echild eagain enomem eacces efault
       enotblk ebusy eexist exdev enodev enotdir eisdir einval enfile emfile enotty etxtbsy efbig
       enospc espipe erofs emlink epipe edom erange edeadlk enametoolong enolck enosys enotempty
       eloop #f enomsg eidrm echrng el2nsync el3hlt el3rst elnrng eunatch enocsi el2hlt ebade ebadr
       exfull enoano ebadrqc ebadslt #f ebfont enostr enodata etime enosr enonet enopkg eremote
       enolink eadv esrmnt ecomm eproto emultihop edotdot ebadmsg eoverflow enotuniq ebadfd eremchg
       elibacc elibbad elibscn elibmax elibexec eilseq erestart estrpipe eusers enotsock
       edestaddrreq emsgsize eprototype enoprotoopt eprotonosupport esocktnosupport eopnotsupp
       epfnosupport eafnosupport eaddrinuse eaddrnotavail enetdown enetunreach enetreset
       econnaborted econnreset enobufs eisconn enotconn eshutdown etoomanyrefs etimedout
       econnrefused ehostdown ehostunreach ealready einprogress estale euclean enotnam enavail
       eisnam eremoteio edquot enomedium emediumtype ecanceled enokey ekeyexpired ekeyrevoked
       ekeyrejected eownerdead enotrecoverable erfkill ehwpoison))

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

  (define (call-with-foreign size proc)
    (let ([p (foreign-alloc size)])
      (dynamic-wind
        void
        (lambda () (proc p))
        (lambda () (foreign-free p)))))

  ;; The address is taken after locking, so the collector cannot move the
  ;; bytevector while a __collect_safe call writes into it.
  (define (call-with-locked bv proc)
    (dynamic-wind
      (lambda () (lock-object bv))
      (lambda () (proc (object->reference-address bv)))
      (lambda () (unlock-object bv))))

  (define (call-retrying-interrupted thunk)
    (let retry ()
      (let-values ([(result errno) (thunk)])
        (if (and (fx< result 0) (fx= errno eintr))
            (retry)
            (values result errno)))))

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
        (when (fx> (bytevector-length bytes) (if abstract? 108 107))
          (address-error who address enametoolong))
        bytes)))

  ;; A path's length counts its terminating NUL; an abstract name's NULs are
  ;; part of the name, so its length is exact.
  (define (call-with-sockaddr who address proc)
    (let ([bytes (address->bytes who address)])
      (call-with-foreign sockaddr-size
        (lambda (p)
          (let ([sa (make-ftype-pointer sockaddr-un p)] [n (bytevector-length bytes)])
            (ftype-set! sockaddr-un (family) sa af-unix)
            (do ([i 0 (fx+ i 1)]) ((fx= i 108))
              (ftype-set! sockaddr-un (path i) sa (if (fx< i n) (bytevector-u8-ref bytes i) 0)))
            (proc p (fx+ path-offset n (if (fxzero? (bytevector-u8-ref bytes 0)) 0 1))))))))

  (define (valid-utf8? bytes)
    (bytevector=? bytes (string->utf8 (utf8->string bytes))))

  (define (sockaddr->address p sa-length)
    (let ([n (fx- (fxmin sa-length sockaddr-size) path-offset)])
      (and (fx> n 0)
           (let ([bytes (make-bytevector n)])
             (do ([i 0 (fx+ i 1)]) ((fx= i n))
               (bytevector-u8-set! bytes i (foreign-ref 'unsigned-8 p (fx+ path-offset i))))
             (if (fxzero? (bytevector-u8-ref bytes 0))
                 bytes
                 (let* ([end (let loop ([end n])
                               (if (and (fx> end 0) (fxzero? (bytevector-u8-ref bytes (fx- end 1))))
                                   (loop (fx- end 1))
                                   end))]
                        [path (if (fx= end n) bytes (bytevector-truncate! bytes end))])
                   (if (valid-utf8? path) (utf8->string path) path)))))))

  (define (call-reading-sockaddr proc)
    (call-with-foreign (fx+ sockaddr-size 4)
      (lambda (p)
        (let ([length-p (fx+ p sockaddr-size)])
          (foreign-set! 'unsigned-32 length-p 0 sockaddr-size)
          (proc p length-p)))))

  (define (open-descriptor who type)
    (let-values ([(fd errno) (c-socket af-unix (fxior (type->code type) sock-cloexec) 0)])
      (when (fx< fd 0) (system-error who errno '()))
      fd))

  (define (call-closing-on-failure s proc)
    (let ([done? #f])
      (dynamic-wind
        void
        (lambda () (let ([v (proc s)]) (set! done? #t) v))
        (lambda () (unless done? (unix-socket-close! s))))))

  (define (make-unix-socket type)
    (check-type 'make-unix-socket type)
    (make-socket (open-descriptor 'make-unix-socket type) type #t))

  (define (unix-socket-pair type)
    (check-type 'unix-socket-pair type)
    (call-with-foreign 8
      (lambda (fds)
        (let-values ([(result errno) (c-socketpair af-unix (fxior (type->code type) sock-cloexec) 0 fds)])
          (when (fx< result 0) (system-error 'unix-socket-pair errno '()))
          (values (make-socket (foreign-ref 'int fds 0) type #t)
                  (make-socket (foreign-ref 'int fds 4) type #t))))))

  (define (unix-socket-bind! s address)
    (check-open 'unix-socket-bind! s)
    (call-with-sockaddr 'unix-socket-bind! address
      (lambda (sa sa-length)
        (let-values ([(result errno) (c-bind (socket-descriptor s) sa sa-length)])
          (when (fx< result 0) (address-error 'unix-socket-bind! address errno))))))

  (define unix-socket-listen!
    (case-lambda
      [(s) (unix-socket-listen! s somaxconn)]
      [(s backlog)
       (check-open 'unix-socket-listen! s)
       (unless (and (fixnum? backlog) (fx>= backlog 0))
         (assertion-violation 'unix-socket-listen! "not a backlog" backlog))
       (let-values ([(result errno) (c-listen (socket-descriptor s) backlog)])
         (when (fx< result 0) (system-error 'unix-socket-listen! errno (list s))))]))

  (define (unix-socket-accept s)
    (check-open 'unix-socket-accept s)
    (let-values ([(fd errno) (call-retrying-interrupted
                               (lambda () (c-accept4 (socket-descriptor s) 0 0 sock-cloexec)))])
      (when (fx< fd 0) (system-error 'unix-socket-accept errno (list s)))
      (make-socket fd (socket-type s) #t)))

  (define (unix-socket-connect! s address)
    (check-open 'unix-socket-connect! s)
    (call-with-sockaddr 'unix-socket-connect! address
      (lambda (sa sa-length)
        (let-values ([(result errno) (call-retrying-interrupted
                                       (lambda () (c-connect (socket-descriptor s) sa sa-length)))])
          (when (fx< result 0) (address-error 'unix-socket-connect! address errno))))))

  (define unix-listen
    (case-lambda
      [(address) (unix-listen address somaxconn)]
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

  (define (duplicate who s)
    (let-values ([(copy errno) (c-fcntl (socket-descriptor s) dupfd-cloexec 0)])
      (when (fx< copy 0) (system-error who errno (list s)))
      copy))

  (define (open-port who open s b-mode transcoder)
    (check-open who s)
    (unless (buffer-mode? b-mode)
      (assertion-violation who "not a buffer mode" b-mode))
    (unless (or (not transcoder) (transcoder? transcoder))
      (assertion-violation who "not a transcoder" transcoder))
    (let* ([fd (duplicate who s)] [done? #f])
      (dynamic-wind
        void
        (lambda () (let ([p (open fd b-mode transcoder)]) (set! done? #t) p))
        (lambda () (unless done? (c-close fd))))))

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

  (define (stream? s) (eq? (socket-type s) 'stream))

  (define (send-bytes who s bv start sa sa-length address)
    (let ([count (bytevector-length bv)])
      (call-with-locked bv
        (lambda (base)
          (let loop ([sent start])
            (let-values ([(n errno) (call-retrying-interrupted
                                      (lambda ()
                                        (c-sendto (socket-descriptor s) (fx+ base sent) (fx- count sent)
                                                  msg-nosignal sa sa-length)))])
              (cond
                [(fx< n 0) (if address
                               (address-error who address errno)
                               (system-error who errno (list s)))]
                [(fx< (fx+ sent n) count) (loop (fx+ sent n))])))))))

  (define unix-socket-send
    (case-lambda
      [(s bv)
       (check-open 'unix-socket-send s)
       (check-bytevector 'unix-socket-send bv)
       (send-bytes 'unix-socket-send s bv 0 0 0 #f)]
      [(s bv address)
       (check-open 'unix-socket-send s)
       (check-bytevector 'unix-socket-send bv)
       (call-with-sockaddr 'unix-socket-send address
         (lambda (sa sa-length) (send-bytes 'unix-socket-send s bv 0 sa sa-length address)))]))

  (define (filled bv n)
    (if (fx= n (bytevector-length bv)) bv (bytevector-truncate! bv n)))

  (define (received s bv n)
    (if (and (fxzero? n) (not (eq? (socket-type s) 'datagram)))
        (eof-object)
        (filled bv n)))

  (define (receive-into who s size sa length-p)
    (let ([bv (make-bytevector size)])
      (let-values ([(n errno) (call-with-locked bv
                                (lambda (base)
                                  (call-retrying-interrupted
                                    (lambda () (c-recvfrom (socket-descriptor s) base size 0 sa length-p)))))])
        (when (fx< n 0) (system-error who errno (list s)))
        (received s bv n))))

  (define (unix-socket-receive s size)
    (check-open 'unix-socket-receive s)
    (check-size 'unix-socket-receive size)
    (receive-into 'unix-socket-receive s size 0 0))

  (define (unix-socket-receive-from s size)
    (check-open 'unix-socket-receive-from s)
    (check-size 'unix-socket-receive-from size)
    (call-reading-sockaddr
      (lambda (sa length-p)
        (let ([data (receive-into 'unix-socket-receive-from s size sa length-p)])
          (values data (sockaddr->address sa (foreign-ref 'unsigned-32 length-p 0)))))))

  (define (call-with-message bv control-length proc)
    (call-with-foreign (fx+ (ftype-sizeof msghdr) (ftype-sizeof iovec) control-length)
      (lambda (p)
        (call-with-locked bv
          (lambda (base)
            (let* ([iov-p (fx+ p (ftype-sizeof msghdr))]
                   [control-p (fx+ iov-p (ftype-sizeof iovec))]
                   [message (make-ftype-pointer msghdr p)]
                   [iov (make-ftype-pointer iovec iov-p)])
              (ftype-set! iovec (base) iov base)
              (ftype-set! iovec (length) iov (bytevector-length bv))
              (ftype-set! msghdr (name) message 0)
              (ftype-set! msghdr (name-length) message 0)
              (ftype-set! msghdr (iov) message iov-p)
              (ftype-set! msghdr (iov-length) message 1)
              (ftype-set! msghdr (control) message control-p)
              (ftype-set! msghdr (control-length) message control-length)
              (ftype-set! msghdr (flags) message 0)
              (proc message control-p)))))))

  (define (unix-socket-send-descriptors s bv descriptors)
    (check-open 'unix-socket-send-descriptors s)
    (check-bytevector 'unix-socket-send-descriptors bv)
    (unless (and (list? descriptors) (for-all (lambda (fd) (and (fixnum? fd) (fx>= fd 0))) descriptors))
      (assertion-violation 'unix-socket-send-descriptors "not a list of file descriptors" descriptors))
    (unless (fx<= 1 (length descriptors) max-descriptors)
      (assertion-violation 'unix-socket-send-descriptors "not 1 to 253 descriptors" descriptors))
    ;; A stream socket sends no control message with no data.
    (when (and (stream? s) (fxzero? (bytevector-length bv)))
      (assertion-violation 'unix-socket-send-descriptors "a stream socket needs at least one byte" bv))
    (let* ([count (length descriptors)]
           [data-length (fx* 4 count)])
      (call-with-message bv (cmsg-align (fx+ cmsg-header-size data-length))
        (lambda (message control-p)
          (let ([header (make-ftype-pointer cmsghdr control-p)])
            (ftype-set! cmsghdr (length) header (fx+ cmsg-header-size data-length))
            (ftype-set! cmsghdr (level) header sol-socket)
            (ftype-set! cmsghdr (type) header scm-rights)
            (let loop ([fds descriptors] [at (fx+ control-p cmsg-header-size)])
              (unless (null? fds)
                (foreign-set! 'int at 0 (car fds))
                (loop (cdr fds) (fx+ at 4)))))
          (let-values ([(n errno) (call-retrying-interrupted
                                    (lambda () (c-sendmsg (socket-descriptor s) (ftype-pointer-address message)
                                                          msg-nosignal)))])
            (when (fx< n 0) (system-error 'unix-socket-send-descriptors errno (list s)))
            (when (fx< n (bytevector-length bv))
              (send-bytes 'unix-socket-send-descriptors s bv n 0 0 #f)))))))

  (define (control-descriptors control-p control-length)
    (let loop ([at control-p] [fds '()])
      (if (fx> (fx+ at cmsg-header-size) (fx+ control-p control-length))
          (reverse fds)
          (let* ([header (make-ftype-pointer cmsghdr at)]
                 [cmsg-length (ftype-ref cmsghdr (length) header)])
            (if (fx< cmsg-length cmsg-header-size)
                (reverse fds)
                (loop (fx+ at (cmsg-align cmsg-length))
                      (if (and (fx= (ftype-ref cmsghdr (level) header) sol-socket)
                               (fx= (ftype-ref cmsghdr (type) header) scm-rights))
                          (let collect ([i 0] [fds fds])
                            (if (fx= i (fxquotient (fx- cmsg-length cmsg-header-size) 4))
                                fds
                                (collect (fx+ i 1)
                                         (cons (foreign-ref 'int at (fx+ cmsg-header-size (fx* 4 i))) fds))))
                          fds)))))))

  (define (unix-socket-receive-descriptors s size)
    (check-open 'unix-socket-receive-descriptors s)
    (check-size 'unix-socket-receive-descriptors size)
    (let ([bv (make-bytevector size)])
      (call-with-message bv control-size
        (lambda (message control-p)
          (let-values ([(n errno) (call-retrying-interrupted
                                    (lambda () (c-recvmsg (socket-descriptor s) (ftype-pointer-address message)
                                                          msg-cmsg-cloexec)))])
            (when (fx< n 0) (system-error 'unix-socket-receive-descriptors errno (list s)))
            (let ([fds (control-descriptors control-p (ftype-ref msghdr (control-length) message))])
              (values (if (null? fds) (received s bv n) (filled bv n)) fds)))))))

  (define (seconds->milliseconds seconds)
    (exact (min #x7FFFFFFF (ceiling (* seconds 1000)))))

  (define (unix-socket-wait s seconds)
    (check-open 'unix-socket-wait s)
    (unless (or (not seconds) (and (real? seconds) (>= seconds 0)))
      (assertion-violation 'unix-socket-wait "not a number of seconds" seconds))
    (call-with-foreign 8
      (lambda (fds)
        (foreign-set! 'int fds 0 (socket-descriptor s))
        (foreign-set! 'short fds 4 pollin)
        (foreign-set! 'short fds 6 0)
        (let-values ([(n errno) (c-poll fds 1 (if seconds (seconds->milliseconds seconds) -1))])
          (cond
            [(fx> n 0) #t]
            [(or (fxzero? n) (fx= errno eintr)) #f]
            [else (system-error 'unix-socket-wait errno (list s))])))))

  (define (shutdown who s how)
    (check-open who s)
    (let-values ([(result errno) (c-shutdown (socket-descriptor s) how)])
      (when (fx< result 0) (system-error who errno (list s)))))

  (define (unix-socket-shutdown! s) (shutdown 'unix-socket-shutdown! s shut-rdwr))
  (define (unix-socket-shutdown-input! s) (shutdown 'unix-socket-shutdown-input! s shut-rd))
  (define (unix-socket-shutdown-output! s) (shutdown 'unix-socket-shutdown-output! s shut-wr))

  (define (unix-socket-close! s)
    (unless (unix-socket? s)
      (assertion-violation 'unix-socket-close! "not a Unix socket" s))
    (when (socket-open? s)
      (socket-open?-set! s #f)
      (c-close (socket-descriptor s))))

  (define (read-name who s get-name)
    (check-open who s)
    (call-reading-sockaddr
      (lambda (sa length-p)
        (let-values ([(result errno) (get-name (socket-descriptor s) sa length-p)])
          (when (fx< result 0) (system-error who errno (list s)))
          (sockaddr->address sa (foreign-ref 'unsigned-32 length-p 0))))))

  (define (unix-socket-address s) (read-name 'unix-socket-address s c-getsockname))
  (define (unix-socket-peer-address s) (read-name 'unix-socket-peer-address s c-getpeername))

  (define (int-option who fd option)
    (call-with-foreign 8
      (lambda (p)
        (let ([length-p (fx+ p 4)])
          (foreign-set! 'unsigned-32 length-p 0 4)
          (let-values ([(result errno) (c-getsockopt fd sol-socket option p length-p)])
            (when (fx< result 0) (system-error who errno (list fd)))
            (foreign-ref 'int p 0))))))

  ;; Linux answers SO_PEERCRED on a socket with no peer too, with process
  ;; id 0, which a peer in another pid namespace also gives; getpeername
  ;; tells the two apart.
  (define (unix-socket-peer-credentials s)
    (read-name 'unix-socket-peer-credentials s c-getpeername)
    (call-with-foreign (fx+ (ftype-sizeof ucred) 4)
      (lambda (p)
        (let ([length-p (fx+ p (ftype-sizeof ucred))] [credentials (make-ftype-pointer ucred p)])
          (foreign-set! 'unsigned-32 length-p 0 (ftype-sizeof ucred))
          (let-values ([(result errno) (c-getsockopt (socket-descriptor s) sol-socket so-peercred p length-p)])
            (when (fx< result 0) (system-error 'unix-socket-peer-credentials errno (list s)))
            (values (ftype-ref ucred (pid) credentials)
                    (ftype-ref ucred (uid) credentials)
                    (ftype-ref ucred (gid) credentials)))))))

  (define (unix-socket-descriptor s)
    (check-open 'unix-socket-descriptor s)
    (socket-descriptor s))

  (define (descriptor->unix-socket fd)
    (check-descriptor 'descriptor->unix-socket fd)
    (unless (fx= (int-option 'descriptor->unix-socket fd so-domain) af-unix)
      (assertion-violation 'descriptor->unix-socket "not a Unix socket" fd))
    (let ([type (code->type (int-option 'descriptor->unix-socket fd so-type))])
      (unless type
        (assertion-violation 'descriptor->unix-socket "not a stream, datagram or seqpacket socket" fd))
      (make-socket fd type #t)))

  (record-writer (record-type-descriptor unix-socket)
    (lambda (s p wr)
      (if (socket-open? s)
          (fprintf p "#<unix-socket ~a ~a>" (socket-type s) (socket-descriptor s))
          (fprintf p "#<unix-socket ~a closed>" (socket-type s))))))
