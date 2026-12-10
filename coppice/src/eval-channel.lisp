;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The eval channel: forms in over a Unix socket, printed values out.
;;;;
;;;; A script, a bar or a test asks the running compositor to do something the same way a
;;;; person at a REPL does -- by calling the exported functions (D14, D200).  There is no
;;;; second protocol: the socket carries Lisp text, the reader delimits the forms, and the
;;;; answer is what PRIN1 prints.  Errors are values too, printed as ";;; error: ..." so a
;;;; shell script can see one without a parser.
;;;;
;;;; Opt-in, because a socket that evaluates anything is a shell with the compositor's
;;;; authority (docs/config-and-control.md §2.2, §4).  It is 0600, same uid only, and every
;;;; evaluation happens at a safe point of the reactor -- the top of a cycle, where no
;;;; protocol handler is on the stack -- with a wall-clock deadline.  The debugger is never
;;;; entered: a form that signals answers with its condition.
;;;;
;;;; Nothing here blocks the loop.  The listener and every connection are reactor sources;
;;;; reads are non-blocking, output is buffered and the connection's interest moves between
;;;; :READ and :READ-WRITE as the client keeps up, and a form is evaluated from a posted
;;;; command rather than inside the read handler.

(in-package #:cl-user)

(in-package #:coppice)

(defparameter *eval-read-size* 65536
  "How many octets one read of a connection asks for.")

(defparameter +mutating-heads+
  '(setf setq setf psetf incf decf push pop pushnew rplaca rplacd
    defun defmacro defmethod defgeneric defclass defstruct defparameter defvar
    defconstant define-command define-layout advise unadvise load eval compile
    compile-file require provide)
  "Form heads a read-only channel refuses.

The guard is what the name says: a head that is one of these, or that names a registered
command, is refused.  It cannot see a mutation reached through a function of another name,
which is why the docs call the channel a shell rather than a sandbox.")

;;; ---------------------------------------------------------------------------
;;; The objects
;;; ---------------------------------------------------------------------------

(defclass eval-connection ()
  ((fd :initarg :fd :reader eval-connection-fd)
   (pid :initarg :pid :reader eval-connection-pid)
   (uid :initarg :uid :reader eval-connection-uid)
   (source :initform nil :accessor eval-connection-source)
   ;; Octets read but not yet decoded: a UTF-8 sequence may be split across reads.
   (input-octets :initform (make-array 0 :element-type '(unsigned-byte 8)
                                       :adjustable t :fill-pointer 0)
                 :reader eval-connection-input-octets)
   ;; Decoded text that may hold complete forms and the start of one more.
   (input-text :initform (make-array 0 :element-type 'character
                                     :adjustable t :fill-pointer 0)
               :reader eval-connection-input-text)
   ;; Output waiting for the client to read it.
   (out :initform (make-array 0 :element-type '(unsigned-byte 8))
        :accessor eval-connection-out)
   (out-length :initform 0 :accessor eval-connection-out-length)
   ;; True between posting an evaluation to the reactor and running it, so one read
   ;; burst queues one drain rather than one per read.
   (scheduled :initform nil :accessor eval-connection-scheduled)
   ;; The client has finished writing.  Its last forms are still evaluated; the answers
   ;; go nowhere, but the work a `printf ... | socat` client asked for happens.
   (eof :initform nil :accessor eval-connection-eof)
   (closed :initform nil :accessor eval-connection-closed))
  (:documentation
   "One client of the eval channel: a descriptor, its peer, and two buffers.

INPUT-OCTETS holds bytes and INPUT-TEXT decoded characters, because a UTF-8 sequence may
arrive in pieces.  OUT holds answers the client has not read yet; the connection's epoll
interest is :READ-WRITE while it does, so a client that stops reading cannot make the
compositor grow the buffer without bound."))

(defclass eval-channel ()
  ((reactor :initarg :reactor :reader eval-channel-reactor)
   (listener-fd :initarg :listener-fd :reader eval-channel-listener-fd)
   (source :initform nil :accessor eval-channel-source)
   (path :initarg :path :reader eval-channel-path)
   (read-only :initarg :read-only :initform nil :reader eval-channel-read-only)
   (deadline :initarg :deadline :initform 5.0 :reader eval-channel-deadline)
   (connections :initform nil :accessor eval-channel-connections)
   (buffer :initform (make-array *eval-read-size* :element-type '(unsigned-byte 8))
           :reader eval-channel-buffer))
  (:documentation
   "A listening eval socket and the connections it accepted.

PATH is the socket file.  READ-ONLY refuses a form whose head names a command or a
definition.  DEADLINE is the wall-clock bound on one form, in seconds.  CONNECTIONS are
the live clients, and BUFFER is the one read buffer every connection shares, because a
cycle that reads four small forms must not allocate four buffers."))

;;; ---------------------------------------------------------------------------
;;; Decoding what arrived
;;; ---------------------------------------------------------------------------

(defun incomplete-utf8-tail (octets length)
  "How many trailing octets of OCTETS end in an unfinished UTF-8 sequence.

Zero means LENGTH octets can be decoded whole.  A partial sequence is kept for the next
read; four or more continuation octets in a row cannot be the tail of anything valid, so
they are handed to the decoder and the read handler reports the failure."
  (let ((continuations 0))
    (loop while (and (< continuations length)
                     (<= #x80 (aref octets (- length continuations 1)) #xBF))
          do (incf continuations))
    (cond
      ((>= continuations 4) 0)
      ((= continuations length) length)
      (t (let* ((index (- length continuations 1))
                (lead (aref octets index))
                (expected (cond ((< lead #x80) 0)
                                ((<= #xC2 lead #xDF) 1)
                                ((<= #xE0 lead #xEF) 2)
                                ((<= #xF0 lead #xF4) 3)
                                (t 0))))
           (if (< continuations expected) (1+ continuations) 0))))))

(defun decode-input-octets (connection)
  "Decode CONNECTION's complete UTF-8 prefix into its text buffer.

Leaves an unfinished trailing sequence in the octet buffer, so a multibyte character split
across two reads arrives whole in the end.  Octets that are not UTF-8 at all signal, and
the read handler reports them and closes the connection."
  (let* ((octets (eval-connection-input-octets connection))
         (length (fill-pointer octets))
         (tail (incomplete-utf8-tail octets length))
         (complete (- length tail)))
    (when (plusp complete)
      (let ((text (sb-ext:octets-to-string octets :start 0 :end complete)))
        (loop for character across text
              do (vector-push-extend character (eval-connection-input-text connection))))
      (replace octets octets :start1 0 :start2 complete :end2 length)
      (setf (fill-pointer octets) tail))))

;;; ---------------------------------------------------------------------------
;;; Reading forms
;;; ---------------------------------------------------------------------------

(defun extract-forms (text)
  "The forms at the front of TEXT, and the text after them.

Returns three values: the forms in order, the leftover TEXT that is the start of a form
still arriving, and a READER-ERROR when TEXT holds something that cannot be read at all.
The leftover is the reader's answer, not a line splitter's: a form may span lines, and a
string literal may hold a parenthesis.  It is always a string -- empty when there is
nothing left -- so a caller may copy it back without asking.  A form that cannot be read
drops the rest of the buffer with it, because half a sentence is not worth reading."
  (let ((length (length text))
        (index 0)
        (forms '()))
    (loop
      (multiple-value-bind (form next)
          (handler-case (read-from-string text nil :eof :start index :end length)
            (end-of-file () (return (values (nreverse forms) (subseq text index))))
            (reader-error (condition)
              (return (values (nreverse forms) "" condition))))
        (when (eq form :eof)
          (return (values (nreverse forms) (subseq text index))))
        (push form forms)
        (setf index next)
        (when (>= index length)
          (return (values (nreverse forms) "")))))))

(defun mutating-form-p (form)
  "Whether FORM changes the session, for a read-only channel.

Only the shape a script writes is inspected: a head that names a command, or one of the
definition and assignment heads.  A mutation reached through a function with another name
is not seen -- the read-only flag is a guard against a mistaken `(coppice:close-window)`,
not a sandbox."
  (and (consp form)
       (let ((head (first form)))
         (and (symbolp head)
              (or (member head +mutating-heads+ :test #'string-equal)
                  (command-entry (string-upcase (symbol-name head))))))))

(defun print-values (values)
  "VALUES as the channel writes them: one line, PRIN1, a space between each."
  (with-output-to-string (stream)
    (loop for value in values
          for first = t then nil
          do (unless first (write-char #\Space stream))
             (prin1 value stream))
    (terpri stream)))

(defun evaluate-form (channel form)
  "Evaluate FORM for CHANNEL and return the text to send back.

The evaluation runs where it is called -- at the top of a reactor cycle, from the command
queue -- with *PACKAGE* bound to COPPICE-USER, so a form reads the way a configuration
does and calls the same exported functions.  A condition is an answer, never a debugger
entry, and a form that runs past the channel's deadline is interrupted and reported."
  (let ((*package* (or (find-package :coppice-user) *package*))
        (*read-eval* nil))
    (cond
      ((and (eval-channel-read-only channel) (mutating-form-p form))
       (format nil ";;; error: the channel is read-only~%"))
      (t
       (handler-case
           (print-values
            (sb-ext:with-timeout (eval-channel-deadline channel)
              (multiple-value-list (eval form))))
         (sb-ext:timeout ()
           (format nil ";;; error: the form ran longer than ~,2F seconds~%"
                   (eval-channel-deadline channel)))
         (error (condition)
           (format nil ";;; error: ~A~%" condition)))))))

;;; ---------------------------------------------------------------------------
;;; Sending what was printed
;;; ---------------------------------------------------------------------------

(defun connection-write-string (connection string)
  "Queue STRING as CONNECTION's next output, in UTF-8."
  (let* ((octets (sb-ext:string-to-octets string :external-format :utf-8))
         (used (eval-connection-out-length connection))
         (needed (+ used (length octets)))
         (out (eval-connection-out connection)))
    (when (> needed (length out))
      (let ((bigger (make-array (max needed (* 2 (max 1 (length out))))
                                :element-type '(unsigned-byte 8))))
        (replace bigger out :end2 used)
        (setf (eval-connection-out connection) bigger
              out bigger)))
    (replace out octets :start1 used)
    (setf (eval-connection-out-length connection) needed)))

(defun write-pending-output (connection)
  "Write what the socket takes of CONNECTION's output and return the octets written.

Zero means the socket buffer is full; a short write leaves the rest pending.  The caller
decides what to do next, which is what keeps this a straight line rather than a handler
nested three deep."
  (let* ((length (eval-connection-out-length connection))
         (out (eval-connection-out connection))
         (written (ffi:write-octets (eval-connection-fd connection) out :end length)))
    (when (plusp written)
      (replace out out :start1 0 :start2 written :end2 length)
      (decf (eval-connection-out-length connection) written))
    written))

(defun flush-connection (channel connection)
  "Write as much of CONNECTION's output as the socket takes, and set its interest.

A short write leaves the rest buffered and moves the connection to :READ-WRITE, so the
reactor tells us when the client reads; once the buffer empties the interest goes back to
:READ.  A peer that hung up is closed here, because there is nobody left to answer."
  (when (plusp (eval-connection-out-length connection))
    (handler-case
        (write-pending-output connection)
      (ffi:io-error ()
        (close-eval-connection channel connection)
        (return-from flush-connection nil))))
  (when (and (eval-connection-source connection)
             (not (eval-connection-closed connection)))
    (reactor:set-source-interest
     (eval-channel-reactor channel)
     (eval-connection-source connection)
     (if (plusp (eval-connection-out-length connection)) :read-write :read))))

;;; ---------------------------------------------------------------------------
;;; Closing
;;; ---------------------------------------------------------------------------

(defun close-eval-connection (channel connection)
  "Close CONNECTION and forget it; safe to call twice.

Its source is removed from the reactor first, then the descriptor is closed -- the reactor
never closes a descriptor it was given.  Buffered output is dropped: a client that has gone
away cannot read it."
  (unless (eval-connection-closed connection)
    (setf (eval-connection-closed connection) t)
    (when (eval-connection-source connection)
      (ignore-errors
       (reactor:remove-source (eval-channel-reactor channel)
                              (eval-connection-source connection)))
      (setf (eval-connection-source connection) nil))
    (ignore-errors (ffi:close-fd (eval-connection-fd connection)))
    (setf (eval-channel-connections channel)
          (remove connection (eval-channel-connections channel))))
  nil)

;;; ---------------------------------------------------------------------------
;;; One connection's traffic
;;; ---------------------------------------------------------------------------

(defun schedule-evaluation (channel connection)
  "Ask the reactor to evaluate CONNECTION's readable forms at the top of a cycle.

The read handler only reads: a form is evaluated from a posted command, which is the safe
point -- no protocol handler is on the stack, and the same queue carries a REPL's work and
a script's (D9).  A read that finds more forms while a drain is already queued does
nothing, because the drain takes everything readable when it runs."
  (unless (or (eval-connection-scheduled connection)
              (eval-connection-closed connection))
    (setf (eval-connection-scheduled connection) t)
    (reactor:post
     (eval-channel-reactor channel)
     (lambda ()
       (setf (eval-connection-scheduled connection) nil)
       (when (and (not (eval-connection-closed connection))
                  (plusp (fill-pointer (eval-connection-input-text connection))))
         (drain-forms channel connection))))))

(defun drain-forms (channel connection)
  "Read every complete form CONNECTION has sent, evaluate it, and queue the answers."
  ;; A copy, not COERCE: SBCL's COERCE answers the argument itself when it is already a
  ;; character vector, and clearing the fill pointer below would then empty `text` too.
  (let* ((buffer (eval-connection-input-text connection))
         (text (make-string (fill-pointer buffer))))
    (replace text buffer)
    (setf (fill-pointer buffer) 0)
    (multiple-value-bind (forms leftover condition) (extract-forms text)
      ;; LEFTOVER is a string, but a caller may hand this function nothing: an empty or
      ;; missing leftover is "no partial form", and copying it with ACROSS is what turns
      ;; a client's typo into a dead session -- the reader's complaint below never gets
      ;; written, because the error it would have reported happened first (D219).
      (when leftover
        (loop for character across leftover
              do (vector-push-extend character (eval-connection-input-text connection))))
      (dolist (form forms)
        (srv:log-message :debug "eval: peer ~D: ~S" (eval-connection-pid connection) form)
        (connection-write-string connection (evaluate-form channel form)))
      (when condition
        (srv:log-message :warn "eval: peer ~D sent text that cannot be read: ~A"
                         (eval-connection-pid connection) condition)
        (connection-write-string connection (format nil ";;; error: ~A~%" condition))))
    (flush-connection channel connection)
    (when (eval-connection-eof connection)
      (close-eval-connection channel connection))))

(defun connection-readable (channel connection)
  "Read CONNECTION as long as the socket has bytes, and queue what arrived.

A zero-length read with no end of stream is EAGAIN: the loop stops rather than waiting.
End of stream closes the connection, after whatever it sent is queued for evaluation --
but its answers are dropped, because nobody is listening for them."
  (let ((buffer (eval-channel-buffer channel))
        (eof-p nil))
    (handler-case
        (loop
          (multiple-value-bind (count eof)
              (ffi:read-into (eval-connection-fd connection) buffer 0 *eval-read-size*)
            (cond
              (eof (setf eof-p t) (return))
              ((zerop count) (return))
              (t (loop for index below count
                       do (vector-push-extend (aref buffer index)
                                              (eval-connection-input-octets connection)))))))
      (ffi:io-error (condition)
        (srv:log-message :debug "eval: peer ~D: ~A" (eval-connection-pid connection) condition)
        (close-eval-connection channel connection)
        (return-from connection-readable nil)))
    (when eof-p
      (setf (eval-connection-eof connection) t))
    (decode-input-octets connection)
    (when (plusp (fill-pointer (eval-connection-input-text connection)))
      (schedule-evaluation channel connection))
    (when (and eof-p
               (zerop (fill-pointer (eval-connection-input-text connection)))
               (zerop (fill-pointer (eval-connection-input-octets connection)))
               (not (eval-connection-scheduled connection)))
      ;; Nothing left to read and nothing left to run: the client is gone.
      (close-eval-connection channel connection))))

(defun accept-eval-connections (channel)
  "Accept every waiting client whose uid is ours, and refuse the rest with a log line.

ACCEPT-UNIX-SOCKET returns NIL when nobody is waiting, which ends the loop; the listener is
non-blocking, so this never waits for a client.  A peer of another uid never reaches a
connection object: the runtime directory and the socket mode already keep other users out,
and this is the check that does not depend on either."
  (loop
    (multiple-value-bind (fd peer-pid uid gid) (ffi:accept-unix-socket
                                                (eval-channel-listener-fd channel))
      (declare (ignore gid))
      (cond
        ((null fd) (return))
        ((/= uid (ffi:effective-uid))
         (srv:log-message :warn "eval: refused peer ~D: uid ~D is not this session's"
                          peer-pid uid)
         (ignore-errors (ffi:close-fd fd)))
        (t
         (let* ((connection (make-instance 'eval-connection
                                           :fd fd :pid peer-pid :uid uid))
                (source (reactor:add-source
                         (eval-channel-reactor channel) fd
                         :interest :read
                         :name (format nil "coppice eval peer ~D" peer-pid)
                         :on-readable (lambda (source events)
                                        (declare (ignore source events))
                                        (connection-readable channel connection))
                         :on-writable (lambda (source events)
                                        (declare (ignore source events))
                                        (flush-connection channel connection)))))
           (setf (eval-connection-source connection) source)
           (push connection (eval-channel-connections channel))
           (srv:log-message :debug "eval: peer ~D connected" peer-pid)))))))

;;; ---------------------------------------------------------------------------
;;; Lifetime
;;; ---------------------------------------------------------------------------

(defun default-eval-socket-path (session)
  "The eval socket's path: COPPICE_SOCKET, or coppice-eval.sock beside the Wayland socket.

A session's Wayland socket lives in the per-user runtime directory, so its directory is
the right place for a second socket with the same lifetime and the same permissions."
  (or (let ((named (uiop:getenv "COPPICE_SOCKET")))
        (and named (plusp (length named)) named))
      (namestring
       (merge-pathnames
        "coppice-eval.sock"
        (uiop:pathname-directory-pathname
         (srv:display-socket-path
          (cf:compositor-display (session-compositor session))))))))

(defun ensure-eval-socket-free (path)
  "Delete a stale socket file at PATH, or signal that a live one is there.

A compositor that crashed leaves its socket behind, and bind(2) would refuse it forever.
Connecting is the test that does not guess: a live channel accepts and answers, so the
path is in use; a path nobody listens on answers ECONNREFUSED and is removed."
  (when (probe-file path)
    (handler-case
        (let ((fd (ffi:connect-unix-socket path)))
          (ignore-errors (ffi:close-fd fd))
          (error "the eval socket ~A is already in use" path))
      (ffi:io-error () (uiop:delete-file-if-exists path))))
  path)

(defun start-eval-channel (session &key path (read-only nil) (deadline 5.0))
  "Open SESSION's eval socket and return the EVAL-CHANNEL.

PATH defaults to DEFAULT-EVAL-SOCKET-PATH.  The socket file is mode 0600 and only this
uid's connections are accepted.  READ-ONLY refuses forms that name a command or a
definition; DEADLINE is the wall-clock bound on one form, in seconds.  A stale socket from
a session that crashed is replaced, and a live one is an error rather than a second
listener silently taking over."
  (let* ((reactor (srv:display-reactor
                   (cf:compositor-display (session-compositor session))))
         (path (namestring (ensure-eval-socket-free (or path (default-eval-socket-path
                                                               session)))))
         (listener (ffi:listen-unix-socket path :mode #o600))
         (channel (make-instance 'eval-channel
                                 :reactor reactor :listener-fd listener :path path
                                 :read-only read-only :deadline deadline)))
    (setf (eval-channel-source channel)
          (reactor:add-source
           reactor listener
           :interest :read
           :name "coppice eval socket"
           :on-readable (lambda (source events)
                          (declare (ignore source events))
                          (accept-eval-connections channel))))
    (srv:log-message :info "eval: listening on ~A (mode 0600, this uid only)" path)
    channel))

(defun stop-eval-channel (channel)
  "Close CHANNEL, its connections and its socket file; safe on NIL."
  (when channel
    (dolist (connection (copy-list (eval-channel-connections channel)))
      (close-eval-connection channel connection))
    (when (eval-channel-source channel)
      (ignore-errors
       (reactor:remove-source (eval-channel-reactor channel)
                              (eval-channel-source channel)))
      (setf (eval-channel-source channel) nil))
    (ignore-errors (ffi:close-fd (eval-channel-listener-fd channel)))
    (ignore-errors (uiop:delete-file-if-exists (eval-channel-path channel)))
    (srv:log-message :info "eval: closed ~A" (eval-channel-path channel)))
  nil)

;;; ---------------------------------------------------------------------------
;;; SLYNK, for the human REPL
;;; ---------------------------------------------------------------------------

(defun start-slynk (&key (port 4005) (interface "127.0.0.1"))
  "Start a SLYNK server for a human's editor, or return NIL and say why.

SLYNK is not a dependency of this system: it is loaded on demand, so a session that does
not ask for it never pays for it, and one that asks for a machine without it keeps running
-- the log says what to install.  The default interface is the loopback, because a REPL
with a compositor's authority must not be reachable from the network."
  (handler-case
      (progn
        (asdf:load-system "slynk")
        (let* ((package (find-package :slynk))
               (create (and package (find-symbol "CREATE-SERVER" package))))
          (unless create
            (error "the slynk system load left no SLYNK:CREATE-SERVER"))
          (funcall create :port port :interface interface)
          (srv:log-message :info "slynk: listening on ~A:~D" interface port)
          t))
    (error (condition)
      (srv:log-message
       :error "slynk: not started: ~A (install slynk to attach a REPL)" condition)
      nil)))
