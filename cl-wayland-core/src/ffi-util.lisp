;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The syscall edge: Unix sockets, sendmsg/recvmsg with SCM_RIGHTS, errno,
;;;; descriptors, clocks, poll, and the eventfd/timerfd/signalfd trio.
;;;;
;;;; Everything here calls libc directly; libwayland never appears.  Every
;;;; constant is a Linux value, and the C struct layouts are asserted at load
;;;; time: a wrong MSG_CMSG_CLOEXEC or a mismatched msghdr is a silent
;;;; descriptor leak, the class of bug that surfaces only after a compositor has
;;;; run for days.
;;;;
;;;; The 64-bit assumption is deliberate and checked.  A 32-bit build needs
;;;; different struct layouts, and failing loudly at load time is better than
;;;; corrupting a msghdr at run time.

(in-package #:wayland.ffi)

;;; ---------------------------------------------------------------------------
;;; Linux constants
;;; ---------------------------------------------------------------------------

(defconstant +af-unix+ 1)
(defconstant +sock-stream+ 1)
(defconstant +sock-nonblock+ #x800)     ; O_NONBLOCK
(defconstant +sock-cloexec+ #x80000)    ; O_CLOEXEC

(defconstant +sol-socket+ 1)
(defconstant +scm-rights+ 1)

(defconstant +msg-nosignal+ #x4000)
(defconstant +msg-cmsg-cloexec+ #x40000000)
(defconstant +msg-ctrunc+ #x8)
(defconstant +msg-dontwait+ #x40)

(defconstant +f-getfd+ 1)
(defconstant +f-setfd+ 2)
(defconstant +f-getfl+ 3)
(defconstant +f-setfl+ 4)
(defconstant +fd-cloexec+ 1)
(defconstant +o-nonblock+ #x800)

(defconstant +mfd-cloexec+ 1)

(defconstant +unix-path-max+ 108
  "sizeof(sun_path) in struct sockaddr_un on Linux, including the NUL.")

(defconstant +eintr+ 4)
(defconstant +ebadf+ 9)
(defconstant +eagain+ 11)
(defconstant +epipe+ 32)
(defconstant +emsgsize+ 90)
(defconstant +econnreset+ 104)
(defconstant +enametoolong+ 36)
(defconstant +enoent+ 2)
(defconstant +eperm+ 1)
(defconstant +eacces+ 13)
(defconstant +eexist+ 17)
(defconstant +einval+ 22)
(defconstant +enotdir+ 20)
(defconstant +eisdir+ 21)
(defconstant +enotsock+ 88)
(defconstant +eopnotsupp+ 95)
(defconstant +eaddrinuse+ 98)
(defconstant +econnaborted+ 103)
(defconstant +enotsup+ 95)
;; libseat's no-op backend answers ENOSYS when no provider took the seat, which
;; is how "this session belongs to another compositor" reaches a caller.
(defconstant +enosys+ 38)
;; EBUSY is how a card says somebody else is driving it, which is a different
;; answer from "not allowed" and from "not there".
(defconstant +ebusy+ 16)
;; ENOSPC is what an atomic commit answers when the driver had no VRAM or IOMMU
;; space to pin the framebuffer for the flip.  The DRM documentation names it as
;; the refinement of ENOMEM for exactly that case.  It is a fact about the
;; card's memory at that moment, not about the buffer's layout.
(defconstant +enospc+ 28)

;; poll(2) events.  A caller asks for POLLIN or POLLOUT; the rest only ever
;; appear in REVENTS.
(defconstant +poll-in+ #x1)
(defconstant +poll-out+ #x4)
(defconstant +poll-err+ #x8)
(defconstant +poll-hup+ #x10)
(defconstant +poll-nval+ #x20)

;; open(2) and fcntl(2) values a server needs: a lock file kept open for the
;; lifetime of the socket, and the listening socket itself.  The read-only,
;; write-only and read-write directions are for OPEN-PATH, because a device
;; node is opened for a direction rather than for a lock.
(defconstant +o-rdonly+ 0)
(defconstant +o-wronly+ 1)
(defconstant +o-rdwr+ 2)
(defconstant +o-creat+ #x40)
(defconstant +o-excl+ #x80)
(defconstant +o-cloexec+ #x80000)
;; flock(2): LOCK_EX | LOCK_NB.  The lock is advisory and belongs to the open
;; file description, so two servers in one image (a nested compositor, a test
;; harness) conflict correctly; POSIX record locks belong to the process and
;; would not.
(defconstant +lock-ex+ 2)
(defconstant +lock-nb+ 4)

;; getsockopt(SO_PEERCRED): who owns the other end of the connection.
(defconstant +so-peercred+ 17)

;; mmap(2).  A wl_shm pool is read-only shared memory: the client writes, the
;; compositor reads.
(defconstant +prot-read+ 1)
(defconstant +prot-write+ 2)
(defconstant +map-shared+ 1)
(defconstant +map-private+ 2)

;;; ---------------------------------------------------------------------------
;;; C structures
;;; ---------------------------------------------------------------------------

(cffi:defcstruct (iovec :conc-name iovec-)
  (base :pointer)
  (length :size))

;; struct msghdr, linux/socket.h.  CFFI inserts the same padding the C compiler
;; does, and the load-time check below catches a field list that has drifted.
(cffi:defcstruct (msghdr :conc-name msghdr-)
  (name :pointer)
  (namelen :unsigned-int)
  (iov :pointer)
  (iovlen :size)
  (control :pointer)
  (controllen :size)
  (flags :int))

;; struct cmsghdr: size_t cmsg_len, int cmsg_level, int cmsg_type.
(cffi:defcstruct (cmsghdr :conc-name cmsghdr-)
  (len :size)
  (level :int)
  (type :int))

;; struct sockaddr_un: sa_family_t sun_family, then char sun_path[108].
(cffi:defcstruct (sockaddr-un :conc-name sockaddr-un-)
  (family :unsigned-short)
  (path (:array :char 108)))

;; struct sigaction, as libc lays it out on 64-bit Linux: handler, mask, flags
;; and restorer, 152 octets including the padding the compiler inserts.
(cffi:defcstruct (sigaction :conc-name sigaction-)
  (handler :pointer)
  (mask (:array :unsigned-long 16))
  (flags :int)
  (restorer :pointer))

;; struct ucred, linux/socket.h: the pid, uid and gid SO_PEERCRED reports.
(cffi:defcstruct (ucred :conc-name ucred-)
  (pid :int)
  (uid :unsigned-int)
  (gid :unsigned-int))


(defconstant +cmsghdr-size+ 16
  "sizeof(struct cmsghdr) on 64-bit Linux: 8 + 4 + 4, no tail padding.")

(defun cmsg-align (length)
  "CMSG_ALIGN: round LENGTH up to the alignment of size_t."
  (let ((alignment (cffi:foreign-type-size :size)))
    (logand (+ length (1- alignment)) (lognot (1- alignment)))))

(defun cmsg-space (length)
  "CMSG_SPACE: bytes needed for one control message carrying LENGTH bytes."
  (+ +cmsghdr-size+ (cmsg-align length)))

(defun check-abi ()
  "Fail loudly at load time when C layouts differ from the ones assumed here.

SBCL constant-folds the comparisons and deletes the ERROR branch when they hold,
which is the proof this file wants; other implementations simply run the check.
Returns no useful value."
  (unless (and (= 8 (cffi:foreign-type-size :pointer))
               (= 8 (cffi:foreign-type-size :size))
               (= 16 (cffi:foreign-type-size '(:struct cmsghdr)))
               (= 16 (cffi:foreign-type-size '(:struct iovec)))
               (= 56 (cffi:foreign-type-size '(:struct msghdr)))
               (= 110 (cffi:foreign-type-size '(:struct sockaddr-un)))
               (= 12 (cffi:foreign-type-size '(:struct ucred)))
               (= 152 (cffi:foreign-type-size '(:struct sigaction))))
    (error "wayland.ffi: unexpected ABI (pointer ~D, size_t ~D, cmsghdr ~D, iovec ~D, msghdr ~D, sockaddr_un ~D, ucred ~D); check the struct layouts against linux/socket.h"
           (cffi:foreign-type-size :pointer)
           (cffi:foreign-type-size :size)
           (cffi:foreign-type-size '(:struct cmsghdr))
           (cffi:foreign-type-size '(:struct iovec))
           (cffi:foreign-type-size '(:struct msghdr))
           (cffi:foreign-type-size '(:struct sockaddr-un))
           (cffi:foreign-type-size '(:struct ucred))
           (cffi:foreign-type-size '(:struct sigaction)))))

(eval-when (:load-toplevel :execute)
  (check-abi))

;;; ---------------------------------------------------------------------------
;;; libc
;;; ---------------------------------------------------------------------------

(cffi:defcfun ("socketpair" %socketpair) :int
  (domain :int) (type :int) (protocol :int) (pair :pointer))

(cffi:defcfun ("sendmsg" %sendmsg) :ssize
  (fd :int) (message :pointer) (flags :int))

(cffi:defcfun ("recvmsg" %recvmsg) :ssize
  (fd :int) (message :pointer) (flags :int))

(cffi:defcfun ("socket" %socket) :int
  (domain :int) (type :int) (protocol :int))

(cffi:defcfun ("connect" %connect) :int
  (fd :int) (address :pointer) (length :unsigned-int))

(cffi:defcfun ("close" %close) :int
  (fd :int))

(cffi:defcfun ("fcntl" %fcntl) :int
  (fd :int) (command :int) (argument :int))

(cffi:defcfun ("flock" %flock) :int
  (fd :int) (operation :int))

(cffi:defcfun ("memfd_create" %memfd-create) :int
  (name :string) (flags :unsigned-int))

(cffi:defcfun ("bind" %bind) :int
  (fd :int) (address :pointer) (length :unsigned-int))

(cffi:defcfun ("listen" %listen) :int
  (fd :int) (backlog :int))

(cffi:defcfun ("accept4" %accept4) :int
  (fd :int) (address :pointer) (length :pointer) (flags :int))

(cffi:defcfun ("getsockopt" %getsockopt) :int
  (fd :int) (level :int) (name :int) (value :pointer) (length :pointer))

(cffi:defcfun ("open" %open) :int
  (path :string) (flags :int) (mode :unsigned-int))

(cffi:defcfun ("chmod" %chmod) :int
  (path :string) (mode :unsigned-int))

(cffi:defcfun ("ftruncate" %ftruncate) :int
  (fd :int) (length :long))

;; statx(2) rather than stat(3): the struct is the kernel's own, with the same
;; layout on every architecture (linux/stat.h), so the fields this project needs
;; do not depend on a libc's struct stat.  DEVICE-NUMBER reads only the two
;; fields at a fixed offset.
(cffi:defcfun ("statx" %statx) :int
  (dirfd :int) (path :string) (flags :int) (mask :unsigned-int) (buffer :pointer))

(cffi:defcfun ("lseek" %lseek) :long
  (fd :int) (offset :long) (whence :int))

(cffi:defcfun ("mmap" %mmap) :pointer
  (address :pointer) (length :size) (protection :int) (flags :int)
  (fd :int) (offset :long))

(cffi:defcfun ("munmap" %munmap) :int
  (address :pointer) (length :size))

(cffi:defcfun ("dup" %dup) :int
  (fd :int))

(cffi:defcfun ("getpid" %getpid) :int)

(cffi:defcfun ("geteuid" %geteuid) :unsigned-int)

(cffi:defcfun ("sigaction" %sigaction) :int
  (signal :int) (action :pointer) (old-action :pointer))

(cffi:defcfun ("__errno_location" %errno-location) :pointer)

(cffi:defcfun ("strerror" %strerror) :string
  (error-number :int))

(cffi:defcfun ("strlen" %strlen) :size
  (string :pointer))

(defun errno ()
  "The calling thread's errno, read through glibc's __errno_location."
  (cffi:mem-ref (%errno-location) :int))

(defun strerror (error-number)
  (%strerror error-number))

;;; ---------------------------------------------------------------------------
;;; Conditions
;;; ---------------------------------------------------------------------------

(define-condition io-error (error)
  ((operation :initarg :operation :reader io-error-operation)
   (error-number :initarg :errno :reader io-error-errno))
  (:report (lambda (condition stream)
             (format stream "~A failed: ~A (errno ~D)"
                     (io-error-operation condition)
                     (strerror (io-error-errno condition))
                     (io-error-errno condition)))))

(define-condition connection-closed (io-error) ()
  (:report (lambda (condition stream)
             (format stream "~A: peer closed the connection (errno ~D, ~A)"
                     (io-error-operation condition)
                     (io-error-errno condition)
                     (strerror (io-error-errno condition))))))

(defun syscall-failed (operation error-number)
  "Signal the condition for a failed syscall.

OPERATION names the failed call in the report and ERROR-NUMBER is the errno.
EPIPE and ECONNRESET mean the peer is gone, so they signal CONNECTION-CLOSED;
every other errno signals IO-ERROR."
  (error (if (member error-number (list +epipe+ +econnreset+))
             'connection-closed
             'io-error)
         :operation operation
         :errno error-number))

(defun %retry-on-eintr (thunk)
  (loop for result = (funcall thunk)
        unless (and (minusp result) (= (errno) +eintr+))
          return result))

;;; ---------------------------------------------------------------------------
;;; Descriptors
;;; ---------------------------------------------------------------------------

(defun make-socket-pair (&key (nonblocking t) (cloexec t))
  "Return the two ends of a connected AF_UNIX stream socket pair.

NONBLOCKING and CLOEXEC both default to true and are passed to socketpair(2)
itself, so the flags are set at creation and never raced.  Returns the two
descriptors as two values."
  (let ((type (logior +sock-stream+
                      (if nonblocking +sock-nonblock+ 0)
                      (if cloexec +sock-cloexec+ 0))))
    (cffi:with-foreign-object (pair :int 2)
      (let ((result (%retry-on-eintr
                     (lambda () (%socketpair +af-unix+ type 0 pair)))))
        (when (minusp result)
          (syscall-failed 'socketpair (errno))))
      (values (cffi:mem-aref pair :int 0)
              (cffi:mem-aref pair :int 1)))))

(defun close-fd (fd)
  "Close FD and return NIL.

A NIL FD is a no-op, and errors from close(2) are ignored: closing twice is a
bug, but not one worth a debugger entry in a teardown path."
  (when fd
    (%retry-on-eintr (lambda () (%close fd))))
  nil)

(defun fd-open-p (fd)
  (and (integerp fd)
       (>= (%fcntl fd +f-getfd+ 0) 0)))

(defun fd-cloexec-p (fd)
  "True when FD carries FD_CLOEXEC, so it does not leak into a child."
  (let ((flags (%fcntl fd +f-getfd+ 0)))
    (and (>= flags 0) (logtest flags +fd-cloexec+))))

(defun set-fd-nonblocking (fd)
  (let ((flags (%fcntl fd +f-getfl+ 0)))
    (when (minusp flags)
      (syscall-failed 'fcntl (errno)))
    (when (minusp (%fcntl fd +f-setfl+ (logior flags +o-nonblock+)))
      (syscall-failed 'fcntl (errno))))
  fd)

(defun memfd-create (name &key (cloexec t))
  "Create an anonymous file for a wl_shm pool and return its descriptor.

NAME is only a label, visible in /proc/self/fd and in debugging output.
CLOEXEC defaults to true and passes MFD_CLOEXEC, so a pool can never leak into
Xwayland or a spawned client."
  (let ((fd (%retry-on-eintr
             (lambda () (%memfd-create name (if cloexec +mfd-cloexec+ 0))))))
    (when (minusp fd)
      (syscall-failed 'memfd-create (errno)))
    fd))

;;; ---------------------------------------------------------------------------
;;; Connecting
;;; ---------------------------------------------------------------------------

(defun fill-sockaddr-un (address path operation &key abstract)
  "Write PATH into ADDRESS as an AF_UNIX address and return the address length.

ADDRESS points at a struct sockaddr_un.  OPERATION names the caller in the
condition report.  With ABSTRACT true PATH is an abstract name and the address
length is the family field plus the leading NUL and the name; otherwise PATH is
a filesystem path and the length is the whole struct.  Signals IO-ERROR with
ENAMETOOLONG when PATH does not fit in sun_path."
  (let ((path-field (cffi:foreign-slot-pointer address '(:struct sockaddr-un) 'path))
        (octets-length 0))
    (setf (cffi:foreign-slot-value address '(:struct sockaddr-un) 'family) +af-unix+)
    (cffi:with-foreign-string (octets path)
      (setf octets-length (%strlen octets))
      (when (>= (+ octets-length (if abstract 1 0)) +unix-path-max+)
        (error 'io-error :operation operation :errno +enametoolong+))
      ;; A byte loop rather than memcpy: at most 108 octets, and the NUL
      ;; must be copied too, because WITH-FOREIGN-OBJECT does not zero the
      ;; path array.  An abstract name starts with a NUL of its own.
      (when abstract
        (setf (cffi:mem-aref path-field :char 0) 0))
      (loop for index from 0 to octets-length
            do (setf (cffi:mem-aref path-field :char (+ index (if abstract 1 0)))
                     (cffi:mem-aref octets :char index))))
    (if abstract
        (+ (cffi:foreign-slot-offset '(:struct sockaddr-un) 'path)
           1 octets-length)
        (cffi:foreign-type-size '(:struct sockaddr-un)))))

(defun connect-unix-socket (path &key (nonblocking t))
  "Connect to the AF_UNIX stream socket at PATH; return a close-on-exec
descriptor.

The connect itself blocks, which is what a client wants: a Unix stream
connection either succeeds immediately or fails with a reason worth reporting.
NONBLOCKING (default true) is applied afterwards with fcntl(2), so the client
never has to distinguish EINPROGRESS from a broken socket.  Signals IO-ERROR on
failure; a PATH too long for sun_path is ENAMETOOLONG."
  (when (>= (length path) +unix-path-max+)
    (error 'io-error :operation 'connect :errno +enametoolong+))
  (let ((fd (%retry-on-eintr
             (lambda () (%socket +af-unix+ (logior +sock-stream+ +sock-cloexec+) 0)))))
    (when (minusp fd)
      (syscall-failed 'socket (errno)))
    (cffi:with-foreign-object (address '(:struct sockaddr-un))
      (let ((length (fill-sockaddr-un address path 'connect)))
        (when (minusp (%retry-on-eintr (lambda () (%connect fd address length))))
          (let ((error-number (errno)))
            (close-fd fd)
            (syscall-failed 'connect error-number))))
      (when nonblocking
        (set-fd-nonblocking fd))
      fd)))

;;; ---------------------------------------------------------------------------
;;; Listening, accepting, locking
;;; ---------------------------------------------------------------------------

(defun chmod-path (path mode)
  "Set the permission bits of PATH to MODE with chmod(2) and return PATH.

Signals IO-ERROR on failure.  UIOP has no chmod, and the socket-file permission
is part of the protocol's security story (docs/protocol-layer.md §5), so it
stays at the syscall edge.  Deleting files is a different matter: call sites
use UIOP:DELETE-FILE-IF-EXISTS, which already treats a missing file as success."
  (when (minusp (%chmod path mode))
    (syscall-failed 'chmod (errno)))
  path)

(defun listen-unix-socket (path &key (backlog 32) (mode #o700) abstract)
  "Create a listening AF_UNIX stream socket at PATH and return its descriptor.

BACKLOG (default 32) is passed to listen(2).  The descriptor is non-blocking
and close-on-exec from the moment it exists, so neither accept nor exec can leak
it.  MODE (default #o700) is applied to the socket file with chmod(2), as
libwayland does: fchmod does not work on sockets, and the runtime directory is a
per-user 0700 directory, which is what makes the by-path call safe.  When
ABSTRACT is true PATH names an abstract socket and no file is created, so MODE
is ignored.  On any failure the descriptor is closed before the condition is
signalled."
  (let ((fd (%retry-on-eintr
             (lambda () (%socket +af-unix+
                                 (logior +sock-stream+ +sock-cloexec+ +sock-nonblock+)
                                 0)))))
    (when (minusp fd)
      (syscall-failed 'socket (errno)))
    (handler-case
        (progn
          (cffi:with-foreign-object (address '(:struct sockaddr-un))
            (let ((length (fill-sockaddr-un address path 'bind :abstract abstract)))
              (when (minusp (%retry-on-eintr (lambda () (%bind fd address length))))
                (syscall-failed 'bind (errno)))))
          (when (minusp (%listen fd backlog))
            (syscall-failed 'listen (errno)))
          (unless abstract
            (chmod-path path mode))
          fd)
      (error (condition)
        (close-fd fd)
        (error condition)))))

(defun accept-unix-socket (listening-fd)
  "Accept one connection on LISTENING-FD and return it with its peer
credentials.

Returns four values: the descriptor, the peer's pid, uid and gid.  Returns NIL
when no connection is waiting (EAGAIN) or when a connection died before accept
(ECONNABORTED).

The accepted descriptor is non-blocking and close-on-exec by construction
(accept4).  The peer's credentials are read immediately, because they are
needed for the log line and the policy check and nothing can ask for them
later."
  (let ((fd (%retry-on-eintr
             (lambda () (%accept4 listening-fd (cffi:null-pointer) (cffi:null-pointer)
                                 (logior +sock-cloexec+ +sock-nonblock+))))))
    (cond
      ((>= fd 0)
       (multiple-value-bind (pid uid gid) (unix-socket-peer-credentials fd)
         (values fd pid uid gid)))
      ;; A connection that died before accept is not worth reporting, and
      ;; neither is an interrupted accept.
      ((member (errno) (list +eagain+ +econnaborted+)) nil)
      (t (syscall-failed 'accept (errno))))))

(defun unix-socket-peer-credentials (fd)
  "Return the pid, uid and gid of the process at the other end of FD.

Reads them with getsockopt(2) SO_PEERCRED and returns three values.  Signals
IO-ERROR on failure."
  (cffi:with-foreign-object (credential '(:struct ucred))
    (cffi:with-foreign-object (length :unsigned-int)
      (setf (cffi:mem-ref length :unsigned-int)
            (cffi:foreign-type-size '(:struct ucred)))
      (when (minusp (%getsockopt fd +sol-socket+ +so-peercred+ credential length))
        (syscall-failed 'getsockopt (errno)))
      (values (ucred-pid credential)
              (ucred-uid credential)
              (ucred-gid credential)))))

(defun effective-uid ()
  "This process's effective uid, for the SO_PEERCRED policy check."
  (%geteuid))

(defun dup-fd (fd &key (cloexec t))
  "Return a duplicate of FD, close-on-exec unless CLOEXEC is false.

Pools duplicate the descriptor the client sent, so that closing the received
one cannot pull the mapping out from under them.  Setting CLOEXEC false is for
a descriptor a child is meant to inherit -- a listening socket passed to
Xwayland -- and the flag is cleared explicitly because dup(2) does not promise
it either way."
  (let ((copy (%retry-on-eintr (lambda () (%dup fd)))))
    (when (minusp copy)
      (syscall-failed 'dup (errno)))
    ;; F_DUPFD_CLOEXEC would set the flag atomically; F_SETFD is the portable
    ;; pair and this is not a hot path.
    (when (minusp (%fcntl copy +f-setfd+ (if cloexec +fd-cloexec+ 0)))
      (let ((error-number (errno)))
        (close-fd copy)
        (syscall-failed 'fcntl error-number)))
    copy))

(defun set-fd-blocking (fd)
  "Clear O_NONBLOCK on FD and return FD.

The listening sockets the compositor watches are non-blocking so epoll never
blocks on them; a duplicate handed to Xwayland is made blocking again, because
the X server accepts on it as it would on any listener it created itself."
  (let ((flags (%fcntl fd +f-getfl+ 0)))
    (when (minusp flags)
      (syscall-failed 'fcntl (errno)))
    (when (minusp (%fcntl fd +f-setfl+ (logand flags (lognot +o-nonblock+))))
      (syscall-failed 'fcntl (errno))))
  fd)

(defun create-exclusive-file (path text &key (mode #o444))
  "Create PATH with O_CREAT|O_EXCL and write TEXT; return true or NIL if it exists.

This is the atomic name claim an X display lock needs: two servers racing for
one display both call this, one creates the file and the other is answered NIL.
MODE (default #o444) is applied with chmod(2) after writing, and the file is
removed again if the write fails so a failed claim does not look taken."
  (let ((fd (%retry-on-eintr
             (lambda () (%open path (logior +o-wronly+ +o-creat+ +o-excl+
                                              +o-cloexec+)
                               mode)))))
    (cond
      ((>= fd 0)
       (handler-case
           (progn
             (cffi:with-foreign-string (buffer text)
               (let ((length (length text)))
                 (let ((written (write-from-pointer fd buffer length)))
                   (unless (= written length)
                     (syscall-failed 'write +eagain+)))))
             (close-fd fd)
             (chmod-path path mode)
             t)
         (error (condition)
           (close-fd fd)
           (ignore-errors (uiop:delete-file-if-exists path))
           (error condition))))
      ((= (errno) +eexist+) nil)
      (t (syscall-failed 'open (errno))))))

(defun map-file (fd length &key (offset 0) (protection +prot-read+) (private nil))
  "Map LENGTH octets of FD and return the foreign pointer.

OFFSET (default 0) is the file offset, PROTECTION (default +PROT-READ+) the
protection bits, and PRIVATE selects MAP_PRIVATE (a copy) instead of
MAP_SHARED.  A wl_shm pool must be shared, because the client keeps writing
into it.  Signals IO-ERROR on failure."
  (let ((pointer (%mmap (cffi:null-pointer) length protection
                        (if private +map-private+ +map-shared+)
                        fd offset)))
    (when (= #xFFFFFFFFFFFFFFFF (cffi:pointer-address pointer))
      (syscall-failed 'mmap (errno)))
    pointer))

(defun unmap-file (pointer length)
  (when (and pointer (plusp length))
    (when (minusp (%munmap pointer length))
      (syscall-failed 'munmap (errno))))
  nil)

(defun pointer+ (pointer offset)
  "Return POINTER advanced by OFFSET octets.

A subrange of a pool is one of these."
  (cffi:inc-pointer pointer offset))

(defconstant +seek-set+ 0)
(defconstant +seek-end+ 2)

(defun file-size (fd)
  "Return the size of the file behind FD in octets, measured with lseek(2).

The file offset is left at the start.  Its one use is checking a wl_shm pool's
file before mapping a new, larger range: mmap succeeds past the end of a file
and the failure arrives later as SIGBUS, so asking first turns a crash into a
protocol error."
  (let ((size (%lseek fd 0 +seek-end+)))
    (when (minusp size)
      (syscall-failed 'lseek (errno)))
    (when (minusp (%lseek fd 0 +seek-set+))
      (syscall-failed 'lseek (errno)))
    size))

(defun set-file-size (fd size)
  "Set the file behind FD to SIZE octets with ftruncate(2) and return FD.

A memfd needs a size before it is mapped."
  (when (minusp (%ftruncate fd size))
    (syscall-failed 'ftruncate (errno)))
  fd)

;;; ---------------------------------------------------------------------------
;;; Device numbers
;;; ---------------------------------------------------------------------------

(defconstant +at-fdcwd+ -100 "AT_FDCWD: a path relative to the working directory.")
(defconstant +statx-basic-stats+ #x7ff
  "STATX_BASIC_STATS: the fields stat(2) always fills, rdev among them.")

;; struct statx is fixed by linux/stat.h for every architecture, and these are
;; the offsets it names: stx_rdev_major at 128, stx_rdev_minor at 132.  The
;; buffer is read only there, so nothing else about the layout has to be right,
;; and a wrong struct stat (which differs between libcs and architectures)
;; cannot enter into it.
(defconstant +statx-rdev-major-offset+ 128)
(defconstant +statx-rdev-minor-offset+ 132)
(defconstant +statx-size+ 256)

(defun device-number (path)
  "Return the dev_t of the device node at PATH, or NIL.

NIL means PATH is not a device node or statx(2) could not stat it.  A Wayland
compositor needs the number for one thing: linux-dmabuf's feedback objects
carry a dev_t so a client can match the device the compositor samples on and
the device its plane scans against the DRM nodes it can open.  statx(2)'s
buffer has the kernel's constant layout, so this answers without assuming
anything about struct stat."
  (cffi:with-foreign-object (buffer :unsigned-char +statx-size+)
    (dotimes (index +statx-size+)
      (setf (cffi:mem-aref buffer :unsigned-char index) 0))
    (when (minusp (%statx +at-fdcwd+ path 0 +statx-basic-stats+ buffer))
      (return-from device-number nil))
    (let ((major (cffi:mem-aref buffer :unsigned-int (/ +statx-rdev-major-offset+ 4)))
          (minor (cffi:mem-aref buffer :unsigned-int (/ +statx-rdev-minor-offset+ 4))))
      (unless (and (zerop major) (zerop minor))
        (make-dev-t major minor)))))

(defun make-dev-t (major minor)
  "Return glibc's gnu_dev_makedev encoding of MAJOR and MINOR.

This is the 64-bit value a client compares against st_rdev.  libwayland hands
the array's bytes to a client that memcpy's them into a dev_t, so the number
has to be spelled the way a C program spells it: the kernel's own encoding, not
a number that merely round-trips inside this image."
  (let ((major (logand major #xFFFFFFFF))
        (minor (logand minor #xFFFFFFFF)))
    (logior (ash (logand major #xFFF) 8)
            (logand minor #xFF)
            (ash (logand major (lognot #xFFF)) 32)
            (ash (logand minor (lognot #xFF)) 12))))

(defun dev-t-major (device)
  "Return the major number encoded in DEVICE, the inverse of MAKE-DEV-T."
  (logior (logand (ash device -8) #xFFF)
          (logand (ash device -32) (lognot #xFFF))))

(defun dev-t-minor (device)
  "Return the minor number encoded in DEVICE, the inverse of MAKE-DEV-T."
  (logior (logand device #xFF)
          (logand (ash device -12) (lognot #xFF))))

(defun write-mapped-octets (pointer offset octets)
  "Copy OCTETS to POINTER plus OFFSET and return OCTETS.

For tests and for filling the compositor's own shm targets, never for the
render path."
  (dotimes (index (length octets) octets)
    (setf (cffi:mem-aref pointer :unsigned-char (+ offset index))
          (aref octets index))))

(defun mapped-octets (pointer offset count)
  "Return a fresh vector of COUNT octets copied from POINTER plus OFFSET.

For tests and readback, not for the render path, which hands pixman the
pointer."
  (let ((octets (make-array count :element-type '(unsigned-byte 8))))
    (dotimes (index count octets)
      (setf (aref octets index) (cffi:mem-aref pointer :unsigned-char (+ offset index))))))

(defun copy-octets-to-pointer (octets start pointer count)
  "Copy COUNT octets of OCTETS, from START, to foreign memory at POINTER.

A copy rather than a fill: it is how a row of a composited frame reaches a
buffer the compositor is writing for a client, where a byte loop over eight
million pixels would turn a screenshot into a stall.  START and COUNT must lie
inside OCTETS and the memory must be writable for COUNT octets.  Returns
POINTER."
  (check-type octets (simple-array (unsigned-byte 8) (*)))
  (cffi:with-pointer-to-vector-data (source octets)
    (cffi:foreign-funcall "memcpy"
                          :pointer pointer
                          :pointer (cffi:inc-pointer source start)
                          :size count
                          :pointer)))

(defun process-id ()
  "Return this process's pid.  Servers write it into the socket lock file."
  (%getpid))

(defun signal-disposition (signal)
  "Return the handler currently installed for SIGNAL, as a foreign pointer.

SIG_DFL is a null pointer and SIG_IGN is 1, so anything else is a handler.
Used to check that a requested handler is really installed: a silently ignored
SIGTERM is otherwise indistinguishable from a handler that never fires until
someone tries to stop the process."
  (cffi:with-foreign-object (old '(:struct sigaction))
    (when (minusp (%sigaction signal (cffi:null-pointer) old))
      (syscall-failed 'sigaction (errno)))
    (cffi:foreign-slot-value old '(:struct sigaction) 'handler)))

(defun signal-handler-installed-p (signal)
  "True when SIGNAL has a real handler rather than SIG_DFL or SIG_IGN."
  (let ((handler (signal-disposition signal)))
    (not (or (cffi:null-pointer-p handler)
             (= 1 (cffi:pointer-address handler))))))

(defun open-path (path &key (direction :io) nonblock)
  "Open PATH and return the descriptor, close-on-exec.

DIRECTION is :input, :output or :io (the default).  NONBLOCK, when true, adds
O_NONBLOCK, which a device a library reads asynchronously needs: libinput's
interface asks for it, and dispatch is edge-triggered by the caller's poll.
Close-on-exec is set atomically at open rather than afterwards, because a
descriptor a forked child inherits is a leak with a delay fuse, and a
compositor forks clients.

Failure is IO-ERROR carrying the errno, because the errno is the answer.
EACCES on a device node separates a machine with no card from a session that
was not given this card, and a caller that prints either one without the errno
is lying about what happened."
  (let* ((flags (ecase direction
                  (:input +o-rdonly+)
                  (:output +o-wronly+)
                  (:io +o-rdwr+)))
         (flags (if nonblock (logior flags +o-nonblock+) flags))
         (fd (%retry-on-eintr
              (lambda () (%open path (logior flags +o-cloexec+) 0)))))
    (when (minusp fd)
      (syscall-failed 'open (errno)))
    fd))

(defun open-lock-file (path &key (mode #o600))
  "Create and exclusively lock PATH, truncate it, and write this process's pid.

MODE (default #o600) is the file permission.  Returns the descriptor that holds
the lock: closing it releases the lock, so the caller keeps it open for as long
as the socket exists.  A lock already held is an IO-ERROR with errno EAGAIN.

flock(2) rather than POSIX record locks: a record lock belongs to the process,
so two servers in the same image would both think they owned the name.  flock
belongs to the open file description, so a nested compositor or a test harness
gets the same answer a second process would."
  (let ((fd (%retry-on-eintr
             (lambda () (%open path (logior +o-rdwr+ +o-creat+ +o-cloexec+) mode)))))
    (when (minusp fd)
      (syscall-failed 'open (errno)))
    (handler-case
        (progn
          (when (minusp (%retry-on-eintr
                         (lambda () (%flock fd (logior +lock-ex+ +lock-nb+)))))
            (let ((error-number (errno)))
              (close-fd fd)
              (syscall-failed 'lock error-number)))
          (when (minusp (%ftruncate fd 0))
            (syscall-failed 'ftruncate (errno)))
          (let ((text (format nil "~10D~%" (%getpid))))
            (cffi:with-foreign-string (buffer text)
              (let ((written (write-from-pointer fd buffer (length text))))
                (unless (= written (length text))
                  (syscall-failed 'write +eagain+)))))
          (chmod-path path mode)
          fd)
      (error (condition)
        (close-fd fd)
        (error condition)))))

;;; ---------------------------------------------------------------------------
;;; sendmsg / recvmsg
;;; ---------------------------------------------------------------------------

(defun send-with-ancillary (fd octets start end fds &key (flags +msg-nosignal+))
  "Send OCTETS[START:END] on FD with FDS attached as SCM_RIGHTS.

FLAGS (default +MSG-NOSIGNAL+) go to sendmsg(2), so a dead peer is an EPIPE the
caller handles rather than a SIGPIPE that kills the image.  Returns the number
of octets written.  An empty range writes nothing and returns zero.  EAGAIN
also returns zero: nothing was written and the descriptors are still the
caller's.  EINTR is retried, and a short write is normal: the descriptors
travel with the octets that did go out, which is exactly where the peer expects
them.  Signals IO-ERROR on any other failure."
  (when (= start end)
    (return-from send-with-ancillary 0))
  (let* ((count (length fds))
         (data-size (* 4 count))
         (control-size (if (plusp count) (cmsg-space data-size) 0))
         (control (if (plusp control-size)
                      (cffi:foreign-alloc :char :count control-size)
                      (cffi:null-pointer))))
    (unwind-protect
         (cffi:with-foreign-object (iov '(:struct iovec))
           (cffi:with-foreign-object (message '(:struct msghdr))
             (cffi:with-pointer-to-vector-data (data octets)
               (setf (iovec-base iov) (cffi:inc-pointer data start)
                     (iovec-length iov) (- end start))
               (setf (msghdr-name message) (cffi:null-pointer)
                     (msghdr-namelen message) 0
                     (msghdr-iov message) iov
                     (msghdr-iovlen message) 1
                     (msghdr-control message) control
                     (msghdr-controllen message) control-size
                     (msghdr-flags message) 0)
               (when (plusp count)
                 ;; One cmsghdr holding COUNT ints.
                 (setf (cffi:mem-ref control :size 0) (+ +cmsghdr-size+ data-size)
                       (cffi:mem-ref control :int 8) +sol-socket+
                       (cffi:mem-ref control :int 12) +scm-rights+)
                 (loop for descriptor in fds
                       for index from 0
                       do (setf (cffi:mem-ref control
                                             :int (+ +cmsghdr-size+ (* 4 index)))
                                descriptor)))
               (let ((result (%retry-on-eintr
                              (lambda () (%sendmsg fd message flags)))))
                 (cond ((>= result 0) result)
                       ((= (errno) +eagain+) 0)
                       (t (syscall-failed 'sendmsg (errno))))))))
      (unless (cffi:null-pointer-p control)
        (cffi:foreign-free control)))))

(defun receive-with-ancillary (fd octets start end
                               &key (fds-max 28) (flags +msg-cmsg-cloexec+))
  "Receive into OCTETS[START:END] on FD and collect any SCM_RIGHTS descriptors.

FDS-MAX (default 28) bounds how many descriptors one message can carry, and
FLAGS (default +MSG-CMSG-CLOEXEC+) go to recvmsg(2), so received descriptors
never leak into a child.  Returns four values: the octet count, the descriptor
list, TRUNCATED-P and EOF-P.

TRUNCATED-P means the kernel had to drop descriptors: the ones returned are
still valid and the caller must close them, but the dropped ones are gone
forever, so the connection has to die.  EOF-P means no octets arrived, which
on a stream is the peer's close."
  (let ((control (cffi:foreign-alloc :char :count (cmsg-space (* 4 fds-max)))))
    (unwind-protect
         (cffi:with-foreign-object (iov '(:struct iovec))
           (cffi:with-foreign-object (message '(:struct msghdr))
             (cffi:with-pointer-to-vector-data (data octets)
               (setf (iovec-base iov) (cffi:inc-pointer data start)
                     (iovec-length iov) (- end start))
               (setf (msghdr-name message) (cffi:null-pointer)
                     (msghdr-namelen message) 0
                     (msghdr-iov message) iov
                     (msghdr-iovlen message) 1
                     (msghdr-control message) control
                     (msghdr-controllen message) (cmsg-space (* 4 fds-max))
                     (msghdr-flags message) 0)
               (loop
                 for result = (%recvmsg fd message flags)
                 do (cond
                      ((>= result 0)
                       (return (parse-control control
                                              (msghdr-controllen message)
                                              (msghdr-flags message)
                                              result)))
                      ((= (errno) +eintr+))          ; retry
                      ((= (errno) +eagain+)
                       (return (values 0 nil nil nil)))
                      (t (syscall-failed 'recvmsg (errno))))))))
      (cffi:foreign-free control))))

(defun parse-control (control controllen msg-flags octets-read)
  "Collect the SCM_RIGHTS descriptors from CONTROL and return the recvmsg
results.

CONTROL is the control buffer and CONTROLLEN the length recvmsg(2) reported;
MSG-FLAGS is its msghdr flags, whose MSG_CTRUNC bit becomes TRUNCATED-P.
OCTETS-READ is passed through unchanged.  Returns four values: OCTETS-READ,
the descriptors in arrival order, TRUNCATED-P, and EOF-P (true when no octet
arrived)."
  (let ((fds '())
        (offset 0)
        (truncated (logtest msg-flags +msg-ctrunc+)))
    (loop
      while (<= (+ offset +cmsghdr-size+) controllen)
      do (let ((length (cffi:mem-ref control :size offset)))
           (when (< length +cmsghdr-size+)
             (return))
           (let ((level (cffi:mem-ref control :int (+ offset 8)))
                 (kind (cffi:mem-ref control :int (+ offset 12))))
             (when (and (= level +sol-socket+) (= kind +scm-rights+))
               (let* ((data-start (+ offset +cmsghdr-size+))
                      (data-end (min (+ offset length) controllen))
                      (count (max 0 (floor (- data-end data-start) 4))))
                 (dotimes (index count)
                   (push (cffi:mem-ref control :int (+ data-start (* 4 index)))
                         fds)))))
           (let ((next (+ offset (cmsg-align length))))
             (when (<= next offset)
               (return))
             (setf offset next))))
    (values octets-read
            (nreverse fds)
            truncated
            (zerop octets-read))))

;;; ---------------------------------------------------------------------------
;;; Clocks and plain byte streams
;;; ---------------------------------------------------------------------------

(cffi:defcstruct (timespec :conc-name timespec-)
  (seconds :long)
  (nanoseconds :long))

(cffi:defcfun ("clock_gettime" %clock-gettime) :int
  (clock-id :int) (time :pointer))

(defconstant +clock-monotonic+ 1)
(defconstant +clock-boottime+ 7
  "CLOCK_BOOTTIME: the monotonic clock, plus the time the machine spent
suspended.")

(defun monotonic-seconds ()
  "Return CLOCK_MONOTONIC as seconds.

The clock is monotonic, so a deadline built on it does not jump when the wall
clock is adjusted."
  (cffi:with-foreign-object (time '(:struct timespec))
    (when (minusp (%clock-gettime +clock-monotonic+ time))
      (syscall-failed 'clock-gettime (errno)))
    (+ (timespec-seconds time)
       (/ (timespec-nanoseconds time) 1d9))))

(defun boottime-seconds ()
  "Return CLOCK_BOOTTIME as seconds: monotonic, and it keeps counting while the
machine is suspended.

The difference between this and MONOTONIC-SECONDS is the only thing a program
with no D-Bus client can ask about a suspend: it does not move for an NTP step
(neither clock does), and it moves by exactly the time the machine was asleep.
A compositor compares it with the previous iteration of its own loop and treats
a jump as a resume."
  (cffi:with-foreign-object (time '(:struct timespec))
    (when (minusp (%clock-gettime +clock-boottime+ time))
      (syscall-failed 'clock-gettime (errno)))
    (+ (timespec-seconds time)
       (/ (timespec-nanoseconds time) 1d9))))

(cffi:defcfun ("read" %read) :ssize
  (fd :int) (buffer :pointer) (count :size))

(cffi:defcfun ("write" %write) :ssize
  (fd :int) (buffer :pointer) (count :size))

(defun read-into-pointer (fd pointer length)
  "Read up to LENGTH octets from FD into foreign memory at POINTER.

Returns two values: the octet count and EOF-P.  EAGAIN returns zero and no
EOF; a zero return with LENGTH above zero is end of stream.  EINTR is retried
and any other failure signals IO-ERROR."
  (loop
    (let ((result (%read fd pointer length)))
      (cond ((>= result 0)
             (return (values result (and (plusp length) (zerop result)))))
            ((= (errno) +eintr+))
            ((= (errno) +eagain+) (return (values 0 nil)))
            (t (syscall-failed 'read (errno)))))))

(defun read-into (fd octets start end)
  "Read into OCTETS[START:END] from FD.

Returns two values: the octet count and EOF-P, as READ-INTO-POINTER does."
  (cffi:with-pointer-to-vector-data (data octets)
    (read-into-pointer fd (cffi:inc-pointer data start) (- end start))))

(defun write-octets (fd octets &key (start 0) (end (length octets)))
  "Write OCTETS[START:END] to FD and return the octets written.

Zero means EAGAIN, and a short write means the rest is still the caller's to send; EINTR
is retried and any other failure signals IO-ERROR, as WRITE-FROM-POINTER does.  OCTETS
must be a simple array, because the pointer handed to write(2) is the vector's own."
  (cffi:with-pointer-to-vector-data (data octets)
    (write-from-pointer fd (cffi:inc-pointer data start) (- end start))))

(defun write-from-pointer (fd pointer length)
  "Write LENGTH octets from POINTER to FD and return the octets written.

Zero means EAGAIN.  EINTR is retried; any other failure signals IO-ERROR."
  (loop
    (let ((result (%write fd pointer length)))
      (cond ((>= result 0) (return result))
            ((= (errno) +eintr+))
            ((= (errno) +eagain+) (return 0))
            (t (syscall-failed 'write (errno)))))))

;;; ---------------------------------------------------------------------------
;;; Waiting on one descriptor
;;; ---------------------------------------------------------------------------
;;
;; One descriptor, one timeout, one answer.  The reactor is the right tool for a
;; compositor's event loop; this is the right tool for the narrower question of
;; whether the kernel's answer is there yet: a page-flip completion, a device
;; that has begun to say something.  Keeping it here means a caller that needs a
;; bounded wait does not have to own an epoll instance to get one.

(cffi:defcstruct (pollfd :conc-name pollfd-)
  (fd :int)
  (events :short)
  (revents :short))

(cffi:defcfun ("poll" %poll) :int
  (fds :pointer) (count :unsigned-long) (timeout :int))

(defun poll-fd (fd &key (events :read) (timeout-ms -1))
  "Wait on FD for EVENTS and return one keyword describing the outcome.

EVENTS is :READ (the default), :WRITE or :READ-WRITE; any other value is an
error.  TIMEOUT-MS is the bound in milliseconds: -1 (the default) waits forever
and 0 does not wait at all.  Returns :READ, :WRITE, :TIMEOUT, :ERROR, :HUNG-UP
or :INVALID, exactly one keyword, because a caller that has to ask two
questions about one descriptor will forget the second one.  EINTR restarts the
wait with the full timeout: the signal arrived before the deadline, so the
deadline has not passed."
  (unless (member events '(:read :write :read-write))
    (error "poll-fd does not poll ~S" events))
  (cffi:with-foreign-object (descriptor '(:struct pollfd))
    (setf (pollfd-fd descriptor) fd
          (pollfd-events descriptor)
          (ecase events
            (:read +poll-in+)
            (:write +poll-out+)
            (:read-write (logior +poll-in+ +poll-out+)))
          (pollfd-revents descriptor) 0)
    (loop
      (let ((result (%poll descriptor 1 timeout-ms)))
        (cond ((plusp result)
               (let ((revents (pollfd-revents descriptor)))
                 (cond ((logtest revents +poll-nval+) (return :invalid))
                       ((logtest revents +poll-err+) (return :error))
                       ((logtest revents +poll-hup+) (return :hung-up))
                       ((logtest revents +poll-in+) (return :read))
                       ((logtest revents +poll-out+) (return :write))
                       (t (return :error)))))
              ((zerop result) (return :timeout))
              ((= (errno) +eintr+))
              (t (syscall-failed 'poll (errno))))))))

;;; ---------------------------------------------------------------------------
;;; eventfd, timerfd, signalfd
;;; ---------------------------------------------------------------------------
;;;
;;; These three exist to feed epoll, which is why they live at the syscall edge
;;; and not in the reactor: the reactor decides *when* to arm a timer, and this
;;; file only knows how.

(defconstant +efd-nonblock+ #x800)
(defconstant +efd-cloexec+ #x80000)
(defconstant +tfd-nonblock+ #x800)
(defconstant +tfd-cloexec+ #x80000)
(defconstant +tfd-timer-abstime+ 1)
(defconstant +sfd-nonblock+ #x800)
(defconstant +sfd-cloexec+ #x80000)

(defconstant +sig-block+ 0)
(defconstant +sig-unblock+ 1)
(defconstant +sigmask-size+ 128
  "sizeof(sigset_t) on 64-bit Linux: 16 unsigned longs.")
(defconstant +signalfd-siginfo-size+ 128
  "sizeof(struct signalfd_siginfo); ssi_signo is the first u32.")
(defconstant +itimerspec-size+ 32
  "sizeof(struct itimerspec): interval and value, two timespecs of two longs.")
(defconstant +sig-ign+ 1
  "SIG_IGN as a handler pointer.")

(defconstant +sighup+ 1)
(defconstant +sigint+ 2)
(defconstant +sigusr1+ 10)
(defconstant +sigpipe+ 13)
(defconstant +sigterm+ 15)
(defconstant +sigchld+ 17)

(cffi:defcfun ("eventfd" %eventfd) :int
  (initial-value :unsigned-int) (flags :int))

(cffi:defcfun ("timerfd_create" %timerfd-create) :int
  (clock-id :int) (flags :int))

(cffi:defcfun ("timerfd_settime" %timerfd-settime) :int
  (fd :int) (flags :int) (new-value :pointer) (old-value :pointer))

(cffi:defcfun ("signalfd" %signalfd) :int
  (fd :int) (mask :pointer) (flags :int))

(cffi:defcfun ("sigemptyset" %sigemptyset) :int (set :pointer))
(cffi:defcfun ("sigaddset" %sigaddset) :int (set :pointer) (signal :int))
(cffi:defcfun ("pthread_sigmask" %pthread-sigmask) :int
  (how :int) (set :pointer) (old-set :pointer))
(cffi:defcfun ("raise" %raise) :int (signal :int))
(cffi:defcfun ("signal" %signal) :pointer (signal :int) (handler :pointer))

(defun check-fd (fd operation)
  (when (minusp fd)
    (syscall-failed operation (errno)))
  fd)

(defun make-event-fd ()
  "Create a non-blocking, close-on-exec eventfd counter for waking the loop."
  (check-fd (%eventfd 0 (logior +efd-nonblock+ +efd-cloexec+)) 'eventfd))

(defun read-event-fd (fd)
  "Read and reset the eventfd counter on FD, returning zero on EAGAIN."
  (cffi:with-foreign-object (value :uint64)
    (multiple-value-bind (count) (read-into-pointer fd value 8)
      (if (plusp count) (cffi:mem-ref value :uint64) 0))))

(defun signal-event-fd (fd)
  "Increment the eventfd counter on FD.

EAGAIN means it is already saturated, which is a wakeup either way."
  (cffi:with-foreign-object (value :uint64)
    (setf (cffi:mem-ref value :uint64) 1)
    (write-from-pointer fd value 8)))

(defun make-timer-fd ()
  (check-fd (%timerfd-create +clock-monotonic+
                             (logior +tfd-nonblock+ +tfd-cloexec+))
            'timerfd-create))

(defun set-timer-absolute (fd seconds)
  "Arm the timerfd FD for the absolute CLOCK_MONOTONIC time SECONDS.

SECONDS is a real number of seconds, or NIL to disarm the timer.  A time in
the past fires immediately, which is what a deadline that slipped during
dispatch should do."
  (declare (type (or null real) seconds))
  (cffi:with-foreign-object (spec :char +itimerspec-size+)
    (dotimes (index 4)
      (setf (cffi:mem-ref spec :long (* index 8)) 0))
    (when seconds
      (let* ((whole (floor seconds))
             (fraction (round (* (- seconds whole) 1000000000))))
        (when (>= fraction 1000000000)
          (incf whole)
          (decf fraction 1000000000))
        (setf (cffi:mem-ref spec :long 16) whole
              (cffi:mem-ref spec :long 24) fraction)))
    (when (minusp (%timerfd-settime fd +tfd-timer-abstime+ spec
                                    (cffi:null-pointer)))
      (syscall-failed 'timerfd-settime (errno)))))

(defun read-timer-fd (fd)
  "Return the expirations recorded by the timerfd FD since the last read.

Returns zero on EAGAIN."
  (cffi:with-foreign-object (value :uint64)
    (multiple-value-bind (count) (read-into-pointer fd value 8)
      (if (plusp count) (cffi:mem-ref value :uint64) 0))))

(defun make-signal-fd (&rest signal-numbers)
  "Block SIGNAL-NUMBERS in the calling thread and return a signalfd for them.

Blocking is the point: a blocked signal stays pending, so the thread can read
it from the descriptor instead of letting a handler preempt a dispatch.  SIGCHLD
for children and SIGTERM/SIGUSR1 for shutdown go here, not into handlers."
  (cffi:with-foreign-object (mask :char +sigmask-size+)
    (%sigemptyset mask)
    (dolist (signal signal-numbers)
      (%sigaddset mask signal))
    (when (minusp (%pthread-sigmask +sig-block+ mask (cffi:null-pointer)))
      (syscall-failed 'pthread-sigmask (errno)))
    (check-fd (%signalfd -1 mask (logior +sfd-nonblock+ +sfd-cloexec+))
              'signalfd)))

(defun unblock-signals (&rest signal-numbers)
  (cffi:with-foreign-object (mask :char +sigmask-size+)
    (%sigemptyset mask)
    (dolist (signal signal-numbers)
      (%sigaddset mask signal))
    (when (minusp (%pthread-sigmask +sig-unblock+ mask (cffi:null-pointer)))
      (syscall-failed 'pthread-sigmask (errno)))))

(defun read-signal (fd)
  "Return the next pending signal number from the signal fd FD, or NIL.

NIL means no signal is queued."
  (cffi:with-foreign-object (info :char +signalfd-siginfo-size+)
    (multiple-value-bind (count) (read-into-pointer fd info +signalfd-siginfo-size+)
      (if (plusp count)
          (cffi:mem-ref info :uint32 0)
          nil))))

(defun raise-signal (signal)
  (when (minusp (%raise signal))
    (syscall-failed 'raise (errno))))

(defun ignore-sigpipe ()
  "Ignore SIGPIPE process-wide.  A compositor whose clients vanish constantly
must see EPIPE from write(2), not die from a signal."
  (%signal +sigpipe+ (cffi:make-pointer +sig-ign+))
  nil)
