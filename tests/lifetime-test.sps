(import (chezscheme) (test) (unix-socket))

(define (open-descriptor-count) (length (directory-list "/proc/self/fd")))

;; Only the main thread runs here, which a full collection requires.
(define (collect-everything) (collect (collect-maximum-generation)))

(test "sockets dropped without a close have their descriptors closed after a collection"
  (let ([before (open-descriptor-count)])
    (do ([i 0 (fx+ i 1)]) ((fx= i 200)) (unix-socket-pair (unix-socket-type stream)))
    (collect-everything)
    (unix-socket-close! (make-unix-socket (unix-socket-type stream)))
    (check-equal? before (open-descriptor-count))))

(test "a socket dropped with its ports closed ends the connection for its peer"
  (let ([b (let-values ([(a b) (unix-socket-pair (unix-socket-type stream))])
             (close-port (unix-socket-input-port a))
             (close-port (unix-socket-output-port a))
             b)])
    (collect-everything)
    (unix-socket-close! (make-unix-socket (unix-socket-type stream)))
    (check-equal? #t (unix-socket-wait b 1))
    (check (eof-object? (unix-socket-receive b 10)))
    (unix-socket-close! b)))
