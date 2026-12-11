;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The eval channel: forms over a Unix socket, printed values back.
;;;;
;;;; These drive a real headless session and a real socket, because the point of the
;;;; channel is that a script and the compositor agree about what a form means.  The
;;;; client side is the same FFI a script would use: connect, write octets, read octets,
;;;; while the session advances its reactor.
;;;;
;;;; What is covered: a form and its value, several forms in one write, a form split
;;;; across writes, an error as a value, the deadline, the read-only flag, the socket's
;;;; mode, and the fact that a stale socket is replaced while a live one is refused.

(in-package #:cl-user)

(defpackage #:wayland.test.eval-channel
  (:use #:cl #:rove)
  (:local-nicknames (#:ffi #:wayland.ffi))
  (:documentation
   "Tests for coppice's eval channel: forms in, printed values out."))

(in-package #:wayland.test.eval-channel)

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;; ---------------------------------------------------------------------------

(defvar *counter* 0)

(defun make-runtime-directory ()
  "A fresh private runtime directory under /tmp, as a namestring with a trailing slash."
  (let ((path (format nil "/tmp/cl-wayland-eval-test-~D-~D/"
                      (get-universal-time) (incf *counter*))))
    (ensure-directories-exist path)
    (ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

(defun start-session (directory &key (name "eval") read-only (deadline 5.0) socket)
  "A headless session with the eval channel on, in DIRECTORY, named NAME."
  (coppice:start :mode :headless :width 200 :height 150
                 :display-name name
                 :runtime-dir directory
                 :state-file nil :config-path nil
                 :eval-socket (or socket t)
                 :eval-read-only read-only
                 :eval-deadline deadline))

(defmacro with-session ((session &key (name "eval") read-only (deadline 5.0)) &body body)
  "Run BODY with SESSION a fresh session whose eval channel is on, then stop it.

The runtime directory is removed afterwards whether BODY succeeds or signals."
  `(let* ((directory (make-runtime-directory))
          (,session (start-session directory :name ,name :read-only ,read-only
                                            :deadline ,deadline)))
     (unwind-protect (locally ,@body)
       (coppice:stop ,session)
       (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))))

(defun channel-socket (session)
  "The eval socket's path for SESSION."
  (coppice:eval-channel-path (coppice:session-eval-channel session)))

(defun connect (session)
  "A connected client descriptor for SESSION's eval socket."
  (ffi:connect-unix-socket (channel-socket session)))

(defun send (fd text)
  "Write TEXT to FD as UTF-8 and return the octets written."
  (ffi:write-octets fd (sb-ext:string-to-octets text :external-format :utf-8)))

(defun receive (session fd &key (cycles 400) (timeout 0.002))
  "Advance SESSION until FD has something to read, and return it as a string.

Each cycle advances the reactor -- which is what accepts, reads and evaluates -- and then
tries the descriptor once.  An empty string means nothing arrived within CYCLES."
  (let ((buffer (make-array 4096 :element-type '(unsigned-byte 8)))
        (collected (make-array 0 :element-type '(unsigned-byte 8)
                               :adjustable t :fill-pointer 0)))
    (loop repeat cycles
          do (coppice:advance session :timeout timeout)
             (loop
               (multiple-value-bind (count eof)
                   (ffi:read-into fd buffer 0 (length buffer))
                 (declare (ignore eof))
                 (when (zerop count) (return))
                 (loop for index below count
                       do (vector-push-extend (aref buffer index) collected))))
             (when (plusp (length collected))
               (return)))
    (if (plusp (length collected))
        (sb-ext:octets-to-string collected)
        "")))

;;; ---------------------------------------------------------------------------
;;; A form and its value
;;; ---------------------------------------------------------------------------

(deftest a-form-comes-back-as-its-value
  (with-session (session)
    (let ((fd (connect session)))
      (unwind-protect
           (progn
             (ok (probe-file (channel-socket session))
                 "the socket file exists while the channel is open")
             (ok (= #o600 (logand #o777 (sb-posix:stat-mode
                                         (sb-posix:stat (channel-socket session)))))
                 "and it is mode 0600, so only this user may open it")
             (send fd "(+ 1 2)")
             (ok (equal "3" (string-trim '(#\Newline) (receive session fd)))
                 "the form's value is what PRIN1 prints"))
        (ffi:close-fd fd)))))

(deftest several-forms-in-one-write-answer-in-order
  (with-session (session)
    (let ((fd (connect session)))
      (unwind-protect
           (progn
             (send fd "(+ 1 2)(* 3 4)")
             (ok (equal '("3" "12")
                        (remove "" (uiop:split-string (receive session fd)
                                                      :separator '(#\Newline))
                                :test #'string=))
                 "both forms are read and answered, one value per line"))
        (ffi:close-fd fd)))))

(deftest a-form-may-arrive-in-pieces
  (with-session (session)
    (let ((fd (connect session)))
      (unwind-protect
           (progn
             (send fd "(+ 1")
             (coppice:advance session :timeout 0.01)
             (ok (equal "" (receive session fd :cycles 5))
                 "a form that is not complete yet is not an error, and not answered")
             (send fd " 2)")
             (ok (equal "3" (string-trim '(#\Newline) (receive session fd)))
                 "the rest of it completes the form and the answer comes"))
        (ffi:close-fd fd)))))

;;; ---------------------------------------------------------------------------
;;; Errors and the deadline
;;; ---------------------------------------------------------------------------

(deftest a-condition-is-a-value-and-the-channel-stays-up
  (with-session (session)
    (let ((fd (connect session)))
      (unwind-protect
           (progn
             (send fd "(error \"boom\")")
             (let ((reply (receive session fd)))
               (ok (uiop:string-prefix-p ";;; error:" reply)
                   (format nil "a signal answers as a comment, got ~S" reply))
               (ok (search "boom" reply) "and the condition's report is in it"))
             (send fd "(+ 20 22)")
             (ok (equal "42" (string-trim '(#\Newline) (receive session fd)))
                 "the next form still runs, so one bad form does not close the channel"))
        (ffi:close-fd fd)))))

(deftest text-that-cannot-be-read-does-not-close-the-session
  ;; A symbol in a package that does not exist is what a typo in a bar's script looks
  ;; like.  The channel has to answer it and keep reading: the leftover text after a
  ;; reader error used to be NIL, and copying it character by character signalled a
  ;; type error out of the drain -- which took the compositor down with it (D219).
  (with-session (session)
    (let ((fd (connect session)))
      (unwind-protect
           (progn
             (send fd "(list no-such-package:thing)")
             (let ((reply (receive session fd)))
               (ok (uiop:string-prefix-p ";;; error:" reply)
                   (format nil "unreadable text answers as a comment, got ~S" reply)))
             (send fd "(+ 40 2)")
             (ok (equal "42" (string-trim '(#\Newline) (receive session fd)))
                 "and the session is still reading forms afterwards"))
        (ffi:close-fd fd)))))

(deftest a-runaway-form-is-interrupted
  (with-session (session :deadline 0.3)
    (let ((fd (connect session)))
      (unwind-protect
           (progn
             (send fd "(loop)")
             (let ((reply (receive session fd :cycles 2000)))
               (ok (uiop:string-prefix-p ";;; error:" reply)
                   "a form past the deadline is answered, not waited on")
               (ok (search "ran longer" reply)
                   (format nil "the answer names the deadline, got ~S" reply)))
             (send fd "(+ 2 2)")
             (ok (equal "4" (string-trim '(#\Newline) (receive session fd)))
                 "and the session is still there afterwards"))
        (ffi:close-fd fd)))))

;;; ---------------------------------------------------------------------------
;;; The read-only flag
;;; ---------------------------------------------------------------------------

(deftest a-read-only-channel-refuses-a-definition-but-answers-a-query
  (with-session (session :read-only t)
    (let ((fd (connect session)))
      (unwind-protect
           (progn
             (send fd "(defparameter *not-from-a-script* 1)")
             (let ((reply (receive session fd)))
               (ok (search "read-only" reply)
                   (format nil "a definition is refused, got ~S" reply)))
             (send fd "(length (coppice:workspaces))")
             (ok (equal "9" (string-trim '(#\Newline) (receive session fd)))
                 "a query is answered: the channel is a guard, not a closed door"))
        (ffi:close-fd fd)))))

(deftest a-channel-that-was-not-asked-for-is-not-there
  (let* ((directory (make-runtime-directory))
         (session (coppice:start :mode :headless :width 200 :height 150
                                 :display-name "eval-off" :runtime-dir directory
                                 :state-file nil :config-path nil)))
    (unwind-protect
         (progn
           (ok (null (coppice:session-eval-channel session))
               "no --eval-socket, no channel")
           (ok (not (probe-file (merge-pathnames "coppice-eval.sock" directory)))
               "and no socket file was left behind"))
      (coppice:stop session)
      (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))))

;;; ---------------------------------------------------------------------------
;;; Lifetime: a live socket is refused, a dead one is replaced
;;; ---------------------------------------------------------------------------

(deftest a-second-channel-on-a-live-socket-is-refused
  (with-session (session)
    (let ((path (channel-socket session))
          (directory (make-runtime-directory)))
      (unwind-protect
           (progn
             (ok (signals (coppice:start :mode :headless :width 200 :height 150
                                         :display-name "eval-clash" :runtime-dir directory
                                         :state-file nil :config-path nil
                                         :eval-socket path)
                          'error)
                 "a socket somebody is listening on is not taken over silently"))
        (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t))))))

(deftest a-stale-socket-is-replaced
  (let* ((directory (make-runtime-directory))
         (path (namestring (merge-pathnames "coppice-eval.sock" directory)))
         (session nil))
    (unwind-protect
         (progn
           ;; A session that has gone leaves its socket file behind; the next one replaces
           ;; it rather than refusing to start for the rest of the week.
           (let ((fd (ffi:listen-unix-socket path :mode #o600)))
             (ffi:close-fd fd))
           (ok (probe-file path) "the stale socket file is there")
           (setf session (start-session directory :name "eval-stale" :socket path))
           (ok (probe-file path) "a session started on it")
           (let ((fd (connect session)))
             (unwind-protect
                  (progn
                    (send fd "(+ 5 6)")
                    (ok (equal "11" (string-trim '(#\Newline) (receive session fd)))
                        "and answers, so it is the new channel that listens"))
               (ffi:close-fd fd))))
      (when session (coppice:stop session))
      (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))))
