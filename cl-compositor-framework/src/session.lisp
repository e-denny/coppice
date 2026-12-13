;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; cf.session: the seat, through libseat (docs/framework.md §2).
;;;;
;;;; A compositor on a real display does not own its own devices.  The seat
;;;; provider -- logind here, seatd on a machine that runs it -- hands them out,
;;;; takes them back when the VT is switched away from, and gives them back when
;;;; it returns.  libseat speaks that protocol, and this module is the only place
;;;; in the tree that calls it.
;;;;
;;;; Three properties of the protocol shape everything below.
;;;;
;;;;   1. A seat is a subscription to availability, not an open file.  It becomes
;;;;      usable in a CALLBACK -- enable_seat -- and unusable in another one, and
;;;;      between the two every device fd the provider handed out may be revoked;
;;;;      the state machine is therefore the real content of this module.
;;;;
;;;;   2. A disable has to be acknowledged.  The provider expects
;;;;      libseat_disable_seat() shortly after disable_seat fires, and otherwise
;;;;      revokes the devices itself.  The order is close our devices, then
;;;;      acknowledge, then call the compositor's hooks, so the compositor's state
;;;;      and the kernel's agree at every point in between.
;;;;
;;;;   3. The fd belongs to the connection, not to a device, and
;;;;      libseat_dispatch() on it is what runs the callbacks.  Open-session
;;;;      dispatches once before it returns for that reason; a real compositor
;;;;      puts the fd in its reactor like any other source.
;;;;
;;;; The state machine is pure: availability in, availability out, devices opened
;;;; and closed in between.  The eight generics at the bottom of the file are the
;;;; calls that need a real seat; a test stands a recording session in their
;;;; place, the same seam cf.backend.drm uses for a recording card.

(in-package #:cl-user)

(in-package #:cf.session)

;;; ---------------------------------------------------------------------------
;;; The library
;;; ---------------------------------------------------------------------------
;;
;; Loaded here and nowhere else: CFFI is how this tree reaches kernel and driver
;; APIs.  libseat is a leaf -- a listener struct of two function pointers and an
;; opaque seat pointer -- so there is no ABI to transcribe beyond those two slots.
;; Their layout is the whole contract: a listener struct laid out differently is a
;; callback into the wrong address rather than a link error.

(cffi:define-foreign-library libseat
  (:unix (:or "libseat.so.1" "libseat.so")))

(cffi:use-foreign-library libseat)

(cffi:defcstruct libseat-seat-listener
  (enable-seat :pointer)
  (disable-seat :pointer))

;;; ---------------------------------------------------------------------------
;;; The calls
;;; ---------------------------------------------------------------------------
;;
;; Foreign functions, one per libseat entry point, in a `%name-raw' form so the
;; `%name' generics can wrap them.  libseat signals failure with a negative return
;; and the errno of the backend it last tried; SESSION-ERROR carries both.  The
;; device id is libseat's own handle for an open device and is not the descriptor:
;; %OPEN-DEVICE-RAW writes the descriptor through its third argument.

(cffi:defcfun ("libseat_open_seat" %open-seat-raw) :pointer
  (listener :pointer) (userdata :pointer))

(cffi:defcfun ("libseat_close_seat" %close-seat-raw) :int
  (seat :pointer))

(cffi:defcfun ("libseat_disable_seat" %disable-seat-raw) :int
  (seat :pointer))

(cffi:defcfun ("libseat_open_device" %open-device-raw) :int
  (seat :pointer) (path :string) (fd-out :pointer))

(cffi:defcfun ("libseat_close_device" %close-device-raw) :int
  (seat :pointer) (device-id :int))

(cffi:defcfun ("libseat_get_fd" %get-fd-raw) :int
  (seat :pointer))

(cffi:defcfun ("libseat_dispatch" %dispatch-raw) :int
  (seat :pointer) (timeout :int))

(cffi:defcfun ("libseat_switch_session" %switch-session-raw) :int
  (seat :pointer) (session :int))

(cffi:defcfun ("libseat_seat_name" %seat-name-raw) :pointer
  (seat :pointer))

;;; ---------------------------------------------------------------------------
;;; Conditions
;;; ---------------------------------------------------------------------------

(define-condition session-error (error)
  ((operation :initarg :operation :reader session-error-operation)
   (error-number :initarg :errno :initform nil :reader session-error-errno)
   (path :initarg :path :initform nil :reader session-error-path))
  (:report (lambda (condition stream)
             (format stream "session ~A~@[ ~A~] failed~@[: ~A (errno ~D)~]"
                     (session-error-operation condition)
                     (session-error-path condition)
                     (and (session-error-errno condition)
                          (ffi:strerror (session-error-errno condition)))
                     (session-error-errno condition)))))

(define-condition session-not-enabled (session-error) ()
  (:documentation
   "A device was asked for while the seat was disabled.

The provider revokes device access on a VT switch, so this answers a question
asked at the wrong time rather than reporting a caller bug.  A compositor opens
its devices in its on-enabled hook, which is the only moment the seat promises
they will stay open.")
  (:default-initargs :operation "open-device"))

;;; ---------------------------------------------------------------------------
;;; The session
;;; ---------------------------------------------------------------------------
;;
;; STATE is the machine, and it only ever moves :opening -> :enabled <-> :disabled
;; -> :closed.  Nothing else changes it, and every callback is a transition rather
;; than a pile of flags: a second enable without an intervening disable still
;; counts, because the counts are evidence and the state is the truth.

(defclass session ()
  ((id :initarg :id :reader session-id)
   (name :initarg :name :initform "seat0" :reader session-name)
   (seat :initform (cffi:null-pointer) :accessor session-seat-pointer)
   (fd :initform -1 :accessor session-fd)
   (state :initform :opening :accessor session-state)
   ;; Device id -> path.  The path is kept because a compositor reopening its
   ;; devices after a VT switch needs the names, not just the fds: the ids and the
   ;; fds from before the switch are gone.
   (devices :initform (make-hash-table) :reader session-devices)
   ;; Device id -> descriptor.  The descriptor is the seat's and ours: libseat's
   ;; close_device drops the provider's bookkeeping and does not close(2)
   ;; anything, so a session that called only that leaked every descriptor it
   ;; ever opened.  Keeping the number here makes closing a device one call that
   ;; also closes the file.
   (device-fds :initform (make-hash-table) :reader session-device-fds)
   (on-enabled :initarg :on-enabled :initform '() :accessor session-on-enabled)
   (on-disabled :initarg :on-disabled :initform '() :accessor session-on-disabled)
   (enables :initform 0 :accessor session-enable-count)
   (disables :initform 0 :accessor session-disable-count)
   (dispatches :initform 0 :accessor session-dispatch-count)
   (failed-closes :initform 0 :accessor session-failed-closes)
   (callback-errors :initform '() :accessor session-callback-errors))
  (:documentation
   "One open seat.  The slots are the state machine; the generics below are the
calls that reach the provider.

The machine moves :opening -> :enabled <-> :disabled -> :closed, and the callback
hooks run at the transitions.  SESSION-STATE is the truth; SESSION-ENABLE-COUNT,
SESSION-DISABLE-COUNT and SESSION-DISPATCH-COUNT count events rather than describe
state, and SESSION-CALLBACK-ERRORS and SESSION-FAILED-CLOSES record what went
wrong where an error could not be signaled.

A SESSION is not reusable: once CLOSE-SESSION has run, its seat pointer is freed
and the object only remembers what happened."))

(defvar *sessions* (make-hash-table)
  "Session id -> session, for the C callbacks.

A Lisp object cannot travel through C, so user_data is an integer id and this
table is the way back.  A session is registered before its seat is opened: logind
calls enable_seat from inside libseat_open_seat, and a registry filled afterwards
would miss the first -- and for an already-active session, only -- enable.")

(defvar *next-session-id* 0)

(defvar *seat-listener* (cffi:null-pointer)
  "The one listener struct, allocated on first use and never freed.

It holds no per-seat state: the two callbacks find their session through
*SESSIONS*, so a second seat needs a second id, not a second listener.")

(defun session-for-id (id)
  (gethash id *sessions*))

(defun session-for-pointer (pointer)
  (session-for-id (cffi:pointer-address pointer)))

(defun %userdata (session)
  (cffi:make-pointer (session-id session)))

;;; ---------------------------------------------------------------------------
;;; The callbacks
;;; ---------------------------------------------------------------------------
;;
;; These run inside libseat's dispatch, so an error escaping them would unwind
;; through C.  They record rather than signal: a session that could not close a
;; device during a disable is a session whose state machine still worked and whose
;; accounting says so (SESSION-FAILED-CLOSES).

(cffi:defcallback %enable-seat-callback :void ((seat :pointer) (userdata :pointer))
  (declare (ignore seat))
  (let ((session (session-for-pointer userdata)))
    (when session
      (handler-case (note-seat-enabled session)
        (error (condition) (push condition (session-callback-errors session)))))))

(cffi:defcallback %disable-seat-callback :void ((seat :pointer) (userdata :pointer))
  (declare (ignore seat))
  (let ((session (session-for-pointer userdata)))
    (when session
      (handler-case (note-seat-disabled session)
        (error (condition) (push condition (session-callback-errors session)))))))

(defun listener ()
  "The listener struct, with both callbacks installed on first use."
  (when (cffi:null-pointer-p *seat-listener*)
    (let ((struct (cffi:foreign-alloc '(:struct libseat-seat-listener))))
      (setf (cffi:foreign-slot-value struct '(:struct libseat-seat-listener) 'enable-seat)
            (cffi:callback %enable-seat-callback)
            (cffi:foreign-slot-value struct '(:struct libseat-seat-listener) 'disable-seat)
            (cffi:callback %disable-seat-callback))
      ;; Every seat shares it, so it is allocated once for the image's lifetime.
      (setf *seat-listener* struct)))
  *seat-listener*)

;;; ---------------------------------------------------------------------------
;;; The state machine
;;; ---------------------------------------------------------------------------

(defun session-enabled-p (session)
  (eq (session-state session) :enabled))

(defun session-disabled-p (session)
  (eq (session-state session) :disabled))

(defun session-closed-p (session)
  (eq (session-state session) :closed))

(defun session-open-device-count (session)
  (hash-table-count (session-devices session)))

(defun session-device-paths (session)
  "The paths of the devices the seat has open, in no particular order.

Returns a fresh list rather than the table itself, because a caller reopening
devices after a VT switch walks it and the table's internal order is nobody's
business."
  (loop for path being the hash-values of (session-devices session) collect path))

(defun session-state-string (session)
  (ecase (session-state session)
    (:opening "opening")
    (:enabled "enabled")
    (:disabled "disabled")
    (:closed "closed")))

(defun %call-hook (hook session)
  "Call a user hook on SESSION, recording its error rather than propagating it.

A hook is where a compositor reopens its devices.  If it fails, the seat is still
enabled and the session is still ours; turning that into an error that unwinds
through C would lose both facts.  The error is logged as well as recorded in
SESSION-CALLBACK-ERRORS, because this is the one place a VT switch back fails: an
enable hook that could not take the screen back leaves a session that keeps running,
says nothing, and shows a dark screen -- and a slot nobody reads is not a report."
  (when hook
    (handler-case (funcall hook session)
      (error (condition)
        (push condition (session-callback-errors session))
        (srv:log-message :warn "session: a hook on the seat's availability failed: ~A"
                         condition)))))

(defun %call-hooks (hooks session)
  "Call every function in HOOKS on SESSION, in the order they were added.

One hook that fails does not stop the next: a compositor whose output cannot come
back should still get its input back, and the failures all end up in
SESSION-CALLBACK-ERRORS where they can be read after the switch."
  (dolist (hook hooks)
    (%call-hook hook session)))

(defun add-session-enable-hook (session function)
  "Add FUNCTION as an on-enabled hook of SESSION, after the existing ones.

Returns SESSION.  More than one thing has to happen when a seat comes back -- a
compositor's card is reprogrammed and its input devices are reopened -- and they
are different modules' business, so the hooks are a list rather than a slot.  A
hook added while the seat is already enabled is not called here: the caller that
adds it checks SESSION-ENABLED-P and does the work itself, because it is the
caller that knows whether the work has been done."
  (check-type function function)
  (setf (session-on-enabled session)
        (append (session-on-enabled session) (list function)))
  session)

(defun add-session-disable-hook (session function)
  "Add FUNCTION as an on-disabled hook of SESSION, after the existing ones.

Returns SESSION.  The hook runs after the devices are closed and the disable is
acknowledged."
  (check-type function function)
  (setf (session-on-disabled session)
        (append (session-on-disabled session) (list function)))
  session)

(defun remove-session-enable-hook (session function)
  "Remove FUNCTION from SESSION's on-enabled hooks; T when it was there.

Returns NIL when FUNCTION was not among them.  Only the module that added a hook
removes it.  The reason to have this at all is that a module's destructor cannot
be the compositor's: the compositor keeps the session and throws away the output."
  (let ((hooks (session-on-enabled session)))
    (setf (session-on-enabled session) (remove function hooks))
    (not (eq hooks (session-on-enabled session)))))

(defun remove-session-disable-hook (session function)
  "Remove FUNCTION from SESSION's on-disabled hooks; T when it was there.

Returns NIL when FUNCTION was not among them."
  (let ((hooks (session-on-disabled session)))
    (setf (session-on-disabled session) (remove function hooks))
    (not (eq hooks (session-on-disabled session)))))

(defun note-seat-enabled (session)
  "Record that the seat became usable and run SESSION's on-enabled hooks.

Sets the state to :enabled, bumps SESSION-ENABLE-COUNT, then calls the hooks,
which is where a compositor opens its devices.  The state goes first
deliberately: a hook that opens a device has to find the seat enabled, or
OPEN-SESSION-DEVICE would refuse it.  Returns T, or NIL when SESSION is already
closed."
  (when (session-closed-p session)
    (return-from note-seat-enabled nil))
  (incf (session-enable-count session))
  (setf (session-state session) :enabled)
  (%call-hooks (session-on-enabled session) session)
  t)

(defun note-seat-disabled (session)
  "Record that the seat is going away: close devices, acknowledge, then run hooks.

Sets the state to :disabled, closes every device the seat holds, acknowledges the
disable to the provider, and only then calls SESSION's on-disabled hooks.  The
order matters and libseat's header says why: a disable not acknowledged promptly
is a disable the provider enforces by revoking the fds, and a device closed after
the provider revoked it reports EBADF.  A failed acknowledgement is recorded in
SESSION-CALLBACK-ERRORS rather than signaled.  Returns T, or NIL when SESSION is
already closed."
  (when (session-closed-p session)
    (return-from note-seat-disabled nil))
  (incf (session-disable-count session))
  (setf (session-state session) :disabled)
  (close-all-session-devices session)
  (handler-case (%acknowledge-disable session)
    (error (condition) (push condition (session-callback-errors session))))
  (%call-hooks (session-on-disabled session) session)
  t)

(defun close-all-session-devices (session)
  "Close every device the seat holds, descriptor included, and return their ids.

Returns the list of device ids it closed.  Idempotent, and safe on a disabled
seat: it is the first thing a disable does and the first thing a close does.  This
is the call that has to be right, because a VT switch runs it before the
compositor's hooks and the bookkeeping is cleared right after it, so every
descriptor it misses is a descriptor no later close will find."
  (let ((ids '()))
    (maphash (lambda (id path) (declare (ignore path)) (push id ids))
             (session-devices session))
    (dolist (id ids)
      (close-session-device session id))
    (clrhash (session-devices session))
    (clrhash (session-device-fds session))
    ids))

;;; ---------------------------------------------------------------------------
;;; The contract
;;; ---------------------------------------------------------------------------
;;
;; What a compositor calls: open a seat, register hooks for its transitions,
;; dispatch its fd, open and close devices through it, and close it at the end.
;; Every function in this section is exported from CF.SESSION.

(defun open-session (&key (name "seat0") (dispatch-timeout 0)
                          on-enabled on-disabled (class 'session) (initargs nil))
  "Open the seat called NAME and return the session.

NAME is the seat to open; the default is seat0.  ON-ENABLED is called whenever the
seat becomes usable -- during this call for an already-active session, and again
after every VT switch back -- and ON-DISABLED when it goes away.  Both take the
session and both run with the state already updated, so a hook can ask
SESSION-ENABLED-P and get the truth.  Further hooks are added with
ADD-SESSION-ENABLE-HOOK and ADD-SESSION-DISABLE-HOOK; a module that owns devices
the seat hands out registers its own rather than wrapping this one, and the
last-added hook runs last.

CLASS is the class to instantiate: 'SESSION in production, a subclass in a test
that replaces the eight calls (the same seam cf.backend.drm offers a recording
card).  INITARGS is a plist of extra initargs applied to that class, so a subclass
can carry state of its own from the moment the seat is opened.

DISPATCH-TIMEOUT, in milliseconds, bounds one dispatch made before this returns; a
positive value is passed to libseat, which the seatd backend needs because it
reports availability only through dispatch.  The default 0 skips that first
dispatch; every call then makes one non-blocking dispatch as well, so whatever the
backend queued is processed before OPEN-SESSION returns.

Signals SESSION-ERROR when the seat cannot be opened or a step after it fails; the
seat pointer is then freed and the session is marked :closed."
  (let* ((id (incf *next-session-id*))
         (session (apply #'make-instance class
                         :id id :name name
                         :on-enabled (if on-enabled (list on-enabled) '())
                         :on-disabled (if on-disabled (list on-disabled) '())
                         initargs)))
    ;; Registered before the open call: see *SESSIONS*.
    (setf (gethash id *sessions*) session)
    (handler-case
        (progn
          (setf (session-seat-pointer session) (%open-seat session)
                (session-fd session) (%seat-fd session))
          (when (plusp dispatch-timeout)
            (dispatch-session session :timeout dispatch-timeout))
          (dispatch-session session)
          session)
      (error (condition)
        ;; A seat opened and a later step failed: the pointer is freed here, or
        ;; the seat connection outlives the object that owned it.
        (remhash id *sessions*)
        (setf (session-state session) :closed)
        (let ((seat (session-seat-pointer session)))
          (when (and seat (not (cffi:null-pointer-p seat)))
            (handler-case (%close-seat session) (error () nil))))
        (error condition)))))

(defun close-session (session)
  "Close every device SESSION holds, then the seat.  Returns T.

Idempotent: a session that is already :closed returns T without touching the
provider again."
  (unless (session-closed-p session)
    (close-all-session-devices session)
    (setf (session-state session) :closed)
    (remhash (session-id session) *sessions*)
    ;; Unconditional: a session that opened a seat has one to close, and a null
    ;; pointer here means the open already failed (the state would be :closed).
    (%close-seat session))
  t)

(defun dispatch-session (session &key (timeout 0))
  "Run the libseat connection once and report whether it did work.

TIMEOUT, in milliseconds, is passed to libseat_dispatch: 0 (the default) checks
and returns at once, and a positive value waits up to that long.

Returns :EVENT when libseat dispatched something and :NONE when there was nothing
to do.  Callbacks fire inside this call, which is why it returns after them: a
caller that opens a device immediately after an :EVENT dispatch knows the enable
hook has already run.  Signals SESSION-ERROR on a dispatch failure."
  (incf (session-dispatch-count session))
  (let ((result (%dispatch session timeout)))
    (if (plusp result) :event :none)))

(defun open-session-device (session path)
  "Open PATH through the seat and add it to SESSION's devices.

Returns two values: the descriptor and the seat's device id, which is not the
descriptor.  Signals SESSION-NOT-ENABLED when the seat is disabled: the provider
has revoked the device by then, and the only correct response is to wait for the
on-enabled hook.  Signals SESSION-ERROR when the provider refuses the path."
  (unless (session-enabled-p session)
    (error 'session-not-enabled :path path :errno ffi:+ebusy+))
  (multiple-value-bind (fd id) (%open-device session path)
    (setf (gethash id (session-devices session)) path
          (gethash id (session-device-fds session)) fd)
    (values fd id)))

(defun close-session-device (session id)
  "Close device ID through the seat, descriptor included.  T when it was open, NIL
when ID was never open or is already closed.

Two closes, and both are needed: %CLOSE-DEVICE tells the provider the device is
given back, and close(2) returns the descriptor to the kernel.  The second is not
decoration -- libseat's own header says nothing about it, and with only the first
a session that opened 19 devices leaked all 19 across a VT switch, because every
other close path in this project delegates to this function.

The descriptor is checked before it is closed: a caller whose open already failed
has closed it itself (ADOPT-DRM-DEVICE does), and closing a number twice is a
close of whatever the kernel has since handed to somebody else.

An unknown ID is not an error: a disable may already have closed the device, and
a close that arrives twice is a caller being tidy rather than a caller being
wrong.  A failed %CLOSE-DEVICE is counted in SESSION-FAILED-CLOSES rather than
signaled, and the descriptor is closed anyway."
  (multiple-value-bind (path known-p) (gethash id (session-devices session))
    (declare (ignore path))
    (when known-p
      (let ((fd (gethash id (session-device-fds session))))
        (remhash id (session-devices session))
        (remhash id (session-device-fds session))
        (handler-case (%close-device session id)
          (error () (incf (session-failed-closes session))))
        (when (and fd (integerp fd) (not (minusp fd)) (ffi:fd-open-p fd))
          (ffi:close-fd fd))))
    known-p))

(defun switch-session-to (session vt)
  "Ask the provider to switch SESSION to VT, an integer console number.

Returns T when libseat accepted the request; the switch itself happens later and
is not guaranteed.  Signals SESSION-ERROR when the seat pointer is null or libseat
refuses."
  (%switch-session session vt))

;;; ---------------------------------------------------------------------------
;;; The eight calls that need a seat
;;; ---------------------------------------------------------------------------
;;
;; One generic function per libseat entry point this module uses, all dispatching
;; on the session.  A test subclasses SESSION, replaces these, and gets the state
;; machine with no library and no logind -- the same shape as cf.backend.drm's
;; kernel-call generics, and the reason the machine above has unit tests at all.
;;
;; %CLOSE-DEVICE and %ACKNOWLEDGE-DISABLE are different calls: the first returns a
;; device to the provider, the second answers a disable callback.

(defgeneric %open-seat (session)
  (:documentation "Open SESSION's seat; return the libseat pointer or signal."))

(defgeneric %close-seat (session)
  (:documentation "Free SESSION's seat pointer; NIL when there is none to free."))

(defgeneric %acknowledge-disable (session)
  (:documentation "Acknowledge a disable_seat callback to the provider."))

(defgeneric %open-device (session path)
  (:documentation
   "Open file PATH through SESSION's seat; (values fd device-id)."))

(defgeneric %close-device (session id)
  (:documentation
   "Return device ID to the provider.  Closes no descriptor."))

(defgeneric %dispatch (session timeout)
  (:documentation
   "Read SESSION's seat connection for up to TIMEOUT milliseconds; positive when
it did work, 0 when there was nothing to do."))

(defgeneric %switch-session (session vt)
  (:documentation "Ask the provider for a switch to VT."))

(defgeneric %seat-fd (session)
  (:documentation
   "The pollable fd of SESSION's seat connection, for a reactor to watch."))

;;; ---------------------------------------------------------------------------
;;; The real methods
;;; ---------------------------------------------------------------------------
;;
;; The default methods are the thin translation layer between the generics and the
;; C functions: check the return code, and turn a failure into SESSION-ERROR with
;; libseat's errno.  Anything a test wants to replace lives above this layer.

(defmethod %open-seat ((session session))
  (let ((seat (%open-seat-raw (listener) (%userdata session))))
    (when (cffi:null-pointer-p seat)
      ;; ENODEV or ENOENT here means no seat provider answered -- no seatd socket
      ;; and no logind -- which a gate and a compositor have to tell apart from a
      ;; permission problem.
      (error 'session-error :operation "open-seat" :errno (ffi:errno)))
    seat))

(defmethod %close-seat ((session session))
  (when (cffi:null-pointer-p (session-seat-pointer session))
    (return-from %close-seat nil))
  (when (minusp (%close-seat-raw (session-seat-pointer session)))
    (error 'session-error :operation "close-seat" :errno (ffi:errno)))
  t)

(defmethod %acknowledge-disable ((session session))
  (when (minusp (%disable-seat-raw (session-seat-pointer session)))
    (error 'session-error :operation "acknowledge-disable" :errno (ffi:errno)))
  t)

(defmethod %open-device ((session session) path)
  (cffi:with-foreign-object (fd :int)
    (let ((id (%open-device-raw (session-seat-pointer session) path fd)))
      (when (minusp id)
        (error 'session-error :operation "open-device" :path path :errno (ffi:errno)))
      (values (cffi:mem-ref fd :int) id))))

(defmethod %close-device ((session session) id)
  (when (minusp (%close-device-raw (session-seat-pointer session) id))
    (error 'session-error :operation "close-device" :errno (ffi:errno)))
  t)

(defmethod %dispatch ((session session) timeout)
  (let ((result (%dispatch-raw (session-seat-pointer session) timeout)))
    (when (minusp result)
      (error 'session-error :operation "dispatch" :errno (ffi:errno)))
    result))

(defmethod %switch-session ((session session) vt)
  ;; The pointer is checked because libseat does not: libseat_switch_session
  ;; asserts `seat && seat->impl', and an assertion failure in C aborts the whole
  ;; image, which a compositor asking for a VT too early must not be able to do.
  ;; A test that fired a binding before any seat existed found exactly that.
  (let ((seat (session-seat-pointer session)))
    (when (or (null seat) (cffi:null-pointer-p seat))
      (error 'session-error :operation "switch-session" :errno nil
                            :path (format nil "VT ~D" vt)))
    (when (minusp (%switch-session-raw seat vt))
      (error 'session-error :operation "switch-session" :errno (ffi:errno)
                            :path (format nil "VT ~D" vt))))
  t)

(defmethod %seat-fd ((session session))
  (let ((fd (%get-fd-raw (session-seat-pointer session))))
    (when (minusp fd)
      (error 'session-error :operation "seat-fd" :errno (ffi:errno)))
    fd))

(defun session-seat-name (session)
  "The name libseat reports for SESSION's seat, or SESSION-NAME when unknown.

SESSION-NAME is the answer for a closed session and for a seat that reports no
name.  libseat_seat_name returns memory owned by the seat and valid only while it
is open, so the string is copied here rather than kept."
  (let ((seat (session-seat-pointer session)))
    (if (or (session-closed-p session) (cffi:null-pointer-p seat))
        (session-name session)
        (let ((string (%seat-name-raw seat)))
          (if (cffi:null-pointer-p string)
              (session-name session)
              (cffi:foreign-string-to-lisp string))))))
