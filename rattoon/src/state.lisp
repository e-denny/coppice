;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The state file: what a session remembers across restarts.
;;;;
;;;; The file is a small s-expression read with the safe reader (*READ-EVAL* NIL,
;;;; the KEYWORD package, a size cap) and written to a temporary file that is then
;;;; renamed over the old one, so a crash mid-write leaves the previous state rather
;;;; than a truncated file.  Nothing in it is trusted: a field with a wrong type, an
;;;; unknown version, or a name that no longer exists is ignored, because a broken
;;;; state file must not keep a compositor from starting.
;;;;
;;;; The format, version 1:
;;;;
;;;;   (:version 1 :outputs (("output-1" "2")))
;;;;
;;;; The outputs are (OUTPUT-NAME WORKSPACE-NAME) pairs: which workspace each output
;;;; was showing when the session last wrote the file.

(in-package #:cl-user)

(in-package #:rattoon)

(defconstant +state-version+ 1
  "The version of the state file this build writes and understands.")

(defparameter +state-size-limit+ 65536
  "Largest state file that is read, in octets.  Anything larger is refused as a
corrupt file rather than read into the image.")

(defun default-state-file (&key (state-home (uiop:getenv "XDG_STATE_HOME")))
  "The state file to use when none is named.

STATE-HOME defaults to $XDG_STATE_HOME and falls back to ~/.local/state, as the XDG
base directory specification says.  Returns a pathname."
  (merge-pathnames
   "rattoon/state.sexp"
   (uiop:ensure-directory-pathname
    (or (and state-home (plusp (length state-home)) state-home)
        (merge-pathnames ".local/state/" (user-homedir-pathname))))))

(defun make-state (&key outputs)
  "A state plist of the current version with OUTPUTS as its output list.

OUTPUTS is a list of (OUTPUT-NAME WORKSPACE-NAME) pairs.  Returns the plist that
WRITE-STATE writes."
  (list :version +state-version+ :outputs outputs))

(defun valid-state-p (state)
  "True when STATE is a state plist this build can use.

A valid state is a proper list whose :VERSION is this build's version and whose
:OUTPUTS, when present, is a list of two-element lists of strings.  Everything else
is treated as an unreadable file and ignored."
  (and (listp state)
       (eql +state-version+ (getf state :version))
       (let ((outputs (getf state :outputs)))
         (and (listp outputs)
              (every (lambda (entry)
                       (and (listp entry)
                            (= 2 (length entry))
                            (stringp (first entry))
                            (stringp (second entry))))
                     outputs)))))

(defun read-state (path)
  "Read the state file at PATH and return its plist, or NIL.

The reader runs with *READ-EVAL* disabled and the KEYWORD package bound, and a file
larger than +STATE-SIZE-LIMIT+ is refused.  A missing file, an unreadable form, a
wrong version or a malformed body is logged at :WARN and answered with NIL, so a
session always starts."
  (handler-case
      (when (and path (probe-file path))
        (with-open-file (stream path :direction :input :element-type 'character
                                     :if-does-not-exist nil)
          (cond
            ((null stream) nil)
            ((> (file-length stream) +state-size-limit+)
             (srv:log-message :warn "rattoon: state file ~A is too large; ignoring it"
                              path)
             nil)
            (t
             (let ((*read-eval* nil)
                   (*package* (find-package "KEYWORD"))
                   (state (read stream nil nil)))
               (cond
                 ((null state) nil)
                 ((valid-state-p state) state)
                 (t (srv:log-message :warn
                                     "rattoon: state file ~A is not a version ~D state; ignoring it"
                                     path +state-version+)
                    nil)))))))
    (error (condition)
      (srv:log-message :warn "rattoon: state file ~A could not be read: ~A"
                       path condition)
      nil)))

(defun write-state (path state)
  "Write STATE to PATH atomically and return PATH.

The state is written to a temporary file beside PATH, flushed, given mode 0600 and
renamed over PATH, so a reader either sees the old file or the new one.  The
directory is created if it does not exist and is given mode 0700.  Signals an error
when the file cannot be written; the caller decides whether that is worth stopping
for."
  (let* ((path (pathname path))
         (directory (uiop:pathname-directory-pathname path))
         (temporary (merge-pathnames (format nil "~A.tmp" (file-namestring path))
                                     directory)))
    (ensure-directories-exist path)
    (ignore-errors (ffi:chmod-path (string-right-trim "/" (namestring directory)) #o700))
    (with-open-file (stream temporary :direction :output
                                      :if-exists :supersede
                                      :if-does-not-exist :create
                                      :element-type 'character)
      (let ((*print-pretty* t)
            (*print-length* nil)
            (*print-level* nil))
        (write state :stream stream)
        (terpri stream))
      (finish-output stream))
    (ignore-errors (ffi:chmod-path (namestring temporary) #o600))
    (uiop:rename-file-overwriting-target temporary path)
    path))

(defun state-output-workspace (state output-name)
  "The workspace name STATE records for OUTPUT-NAME, or NIL.

OUTPUT-NAME is matched as a string.  A state with no entry for the output, or no
state at all, answers NIL."
  (second (assoc output-name (getf state :outputs) :test #'string=)))
