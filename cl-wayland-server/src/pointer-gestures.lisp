;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; pointer-gestures version 3 on the server side: zwp_pointer_gestures_v1 and the
;;;; swipe, pinch and hold gesture objects.
;;;;
;;;; A touchpad reports semantic gestures -- a multi-finger swipe, a pinch, a hold --
;;;; and a client asks the compositor to relay them to its wl_pointer through gesture
;;;; objects.  The protocol has one manager that makes the objects, and one object per
;;;; gesture kind: swipe and pinch have begin, update and end; hold has begin and end.
;;;; The events are delivered to the gesture objects belonging to the client whose
;;;; pointer has focus, which is the same focus rule relative pointers follow.
;;;;
;;;; The backend's gesture stream is not decoded here: the framework's libinput module
;;;; turns a device's gesture events into the seat's send calls below, and the compositor
;;;; decides whether a gesture reaches the client at all.  This file owns the protocol
;;;; state -- which objects exist, which gesture is in flight on each object, and the
;;;; serial that pairs an end with its begin -- and the cancellation that keeps a
;;;; client from being left inside a gesture after focus changes or the object dies.

(in-package #:wayland.server)

(defconstant +pointer-gestures-version+ 3
  "The newest zwp_pointer_gestures_v1 version implemented.

Version 2 added the manager's release request and version 3 added hold gestures; every
request and event of version 3 is implemented here, while version 1 and 2 clients simply
cannot call the requests their version does not have.")

;;; ---------------------------------------------------------------------------
;;; The global
;;; ---------------------------------------------------------------------------

(defun add-pointer-gestures-global
    (display &key (version +pointer-gestures-version+))
  "Register zwp_pointer_gestures_v1 on DISPLAY and return the GLOBAL.

VERSION is the version advertised, three.  Binding the global lets a client make swipe,
pinch and hold gesture objects for its wl_pointer; the global carries no initial events."
  (add-global display
              :interface "zwp_pointer_gestures_v1"
              :version version
              :resource-class 'zwp-pointer-gestures-v1))

(defun gesture-kind-class (kind)
  "The server class for a gesture KIND (:SWIPE, :PINCH or :HOLD)."
  (ecase kind
    (:swipe 'zwp-pointer-gesture-swipe-v1)
    (:pinch 'zwp-pointer-gesture-pinch-v1)
    (:hold 'zwp-pointer-gesture-hold-v1)))

(defun gesture-kind-interface (kind)
  "The protocol interface name for a gesture KIND."
  (ecase kind
    (:swipe "zwp_pointer_gesture_swipe_v1")
    (:pinch "zwp_pointer_gesture_pinch_v1")
    (:hold "zwp_pointer_gesture_hold_v1")))

;;; ---------------------------------------------------------------------------
;;; The manager
;;; ---------------------------------------------------------------------------

(defmethod zwp-pointer-gestures-v1.release ((manager zwp-pointer-gestures-v1))
  "Release MANAGER; the swipe, pinch and hold objects made from it stay alive.

Each gesture object drops its pointer to the manager, because the manager's id is gone.
Gesture events keep flowing to the objects until their own client destroys them, their
pointer dies or the session ends."
  (dolist (object (zwp-pointer-gestures-v1-objects manager))
    (when (eq (pointer-gesture-manager object) manager)
      (setf (pointer-gesture-manager object) nil)))
  (setf (zwp-pointer-gestures-v1-objects manager) nil)
  (destroy-resource manager))

(defun create-pointer-gesture (manager kind pointer)
  "Make a KIND gesture object for POINTER and return it.

KIND is :SWIPE, :PINCH or :HOLD.  POINTER must be a wl_pointer from MANAGER's
connection; anything else is invalid_object on the manager, since this protocol has no
manager error of its own.  The object is created idle: it hears nothing until a gesture
of its kind begins while its pointer has focus, and it becomes inert when its pointer
dies, remaining a legal object until its client destroys it."
  (let ((client (resource-client manager)))
    (unless (and (typep pointer 'pointer)
                 (eq client (resource-client pointer)))
      (protocol-error client (resource-id manager) +error-invalid-object+
                      "get_~(~A~)_gesture needs a wl_pointer from this connection"
                      kind))
    (let ((object (allocate-resource
                   client
                   (resolve-interface (gesture-kind-interface kind))
                   :version (resource-version manager)
                   :class (gesture-kind-class kind)
                   :destroy-function #'destroy-pointer-gesture)))
      (setf (pointer-gesture-manager object) manager
            (pointer-gesture-pointer object) pointer)
      (push object (pointer-gestures pointer))
      (setf (zwp-pointer-gestures-v1-objects manager)
            (append (zwp-pointer-gestures-v1-objects manager) (list object)))
      (log-message :debug "client ~D: ~(~A~) gesture object ~D for wl_pointer ~D"
                   (client-id client) kind (resource-id object) (resource-id pointer))
      object)))

(defmethod zwp-pointer-gestures-v1.get-swipe-gesture
    ((manager zwp-pointer-gestures-v1) pointer)
  "Create a zwp_pointer_gesture_swipe_v1 for POINTER and return it."
  (create-pointer-gesture manager :swipe pointer))

(defmethod zwp-pointer-gestures-v1.get-pinch-gesture
    ((manager zwp-pointer-gestures-v1) pointer)
  "Create a zwp_pointer_gesture_pinch_v1 for POINTER and return it."
  (create-pointer-gesture manager :pinch pointer))

(defmethod zwp-pointer-gestures-v1.get-hold-gesture
    ((manager zwp-pointer-gestures-v1) pointer)
  "Create a zwp_pointer_gesture_hold_v1 for POINTER and return it."
  (create-pointer-gesture manager :hold pointer))

;;; ---------------------------------------------------------------------------
;;; The gesture objects
;;; ---------------------------------------------------------------------------

(defmethod zwp-pointer-gesture-swipe-v1.destroy ((object zwp-pointer-gesture-swipe-v1))
  "Destroy OBJECT; swipe events stop reaching it at once."
  (destroy-resource object))

(defmethod zwp-pointer-gesture-pinch-v1.destroy ((object zwp-pointer-gesture-pinch-v1))
  "Destroy OBJECT; pinch events stop reaching it at once."
  (destroy-resource object))

(defmethod zwp-pointer-gesture-hold-v1.destroy ((object zwp-pointer-gesture-hold-v1))
  "Destroy OBJECT; hold events stop reaching it at once."
  (destroy-resource object))

(defun destroy-pointer-gesture (object)
  "OBJECT's id is gone: unlink it from its pointer and manager.  Returns NIL."
  (let ((pointer (pointer-gesture-pointer object)))
    (when pointer
      (setf (pointer-gestures pointer)
            (remove object (pointer-gestures pointer) :test #'eq)
            (pointer-gesture-pointer object) nil)))
  (let ((manager (pointer-gesture-manager object)))
    (when manager
      (setf (zwp-pointer-gestures-v1-objects manager)
            (remove object (zwp-pointer-gestures-v1-objects manager) :test #'eq)
            (pointer-gesture-manager object) nil)))
  (setf (pointer-gesture-begin-serial object) nil)
  nil)

(defun forget-pointer-pointer-gestures (pointer)
  "POINTER died: its gesture objects become inert, not destroyed.

The client still owns their ids and may destroy them later; a gesture object with no
pointer receives no events.  Called from DESTROY-POINTER.  Returns NIL."
  (dolist (object (pointer-gestures pointer))
    (when (eq pointer (pointer-gesture-pointer object))
      (setf (pointer-gesture-pointer object) nil
            (pointer-gesture-begin-serial object) nil)))
  (setf (pointer-gestures pointer) nil)
  nil)

;;; ---------------------------------------------------------------------------
;;; Event helpers
;;; ---------------------------------------------------------------------------

(defun send-pointer-gesture-begin-event (object serial time surface fingers)
  "Send a begin event to OBJECT, of whichever gesture kind it is."
  (etypecase object
    (zwp-pointer-gesture-swipe-v1
     (zwp-pointer-gesture-swipe-v1.begin object serial time surface fingers))
    (zwp-pointer-gesture-pinch-v1
     (zwp-pointer-gesture-pinch-v1.begin object serial time surface fingers))
    (zwp-pointer-gesture-hold-v1
     (zwp-pointer-gesture-hold-v1.begin object serial time surface fingers))))

(defun send-pointer-gesture-end-event (object serial time cancelled)
  "Send an end event to OBJECT, CANCELLED true meaning int 1 and NIL meaning int 0."
  (let ((flag (if cancelled 1 0)))
    (etypecase object
      (zwp-pointer-gesture-swipe-v1
       (zwp-pointer-gesture-swipe-v1.end object serial time flag))
      (zwp-pointer-gesture-pinch-v1
       (zwp-pointer-gesture-pinch-v1.end object serial time flag))
      (zwp-pointer-gesture-hold-v1
       (zwp-pointer-gesture-hold-v1.end object serial time flag)))))

;;; ---------------------------------------------------------------------------
;;; Sending gestures
;;; ---------------------------------------------------------------------------

(defun focus-gesture-objects (seat kind &key active-only)
  "The gesture objects of KIND that should hear SEAT's current gesture.

An object hears a gesture when it was made for a wl_pointer whose pointer focus is the
seat's focused surface, so a focus change steers events to the new client and no other
client's objects hear them.  With ACTIVE-ONLY true only objects whose begin has not
been ended yet are returned.  Returns the objects in creation order."
  (let ((focus (seat-pointer-focus seat))
        (class (gesture-kind-class kind))
        (objects '()))
    (when focus
      (dolist (binding (seat-bindings seat))
        (dolist (pointer (seat-resource-pointers binding))
          (when (and (eq focus (pointer-surface pointer))
                     (not (resource-destroyed-p pointer)))
            (dolist (object (pointer-gestures pointer))
              (when (and (typep object class)
                         (not (resource-destroyed-p object))
                         (or (not active-only)
                             (pointer-gesture-begin-serial object)))
                (push object objects)))))))
    (nreverse objects)))

(defun send-pointer-gesture-begin (seat kind &key (fingers 3) time)
  "Begin a KIND gesture on SEAT's pointer focus and return how many objects heard it.

KIND is :SWIPE, :PINCH or :HOLD.  FINGERS is the gesture's finger count and TIME is the
millisecond timestamp, defaulting to SEAT-TIME.  Every gesture object of KIND belonging
to the pointer-focused client receives begin carrying one fresh display serial, TIME, the
focused surface and FINGERS.  An object that was already in a gesture receives a
cancelled end first, so a client never sees a second begin without an end between them.
With no pointer focus, or no matching object, nothing is sent and 0 is returned."
  (let ((objects (focus-gesture-objects seat kind))
        (focus (seat-pointer-focus seat)))
    (unless objects
      (return-from send-pointer-gesture-begin 0))
    (let ((now (or time (seat-time)))
          (serial (display-next-serial (seat-display seat)))
          (count 0))
      (dolist (object objects)
        (when (pointer-gesture-begin-serial object)
          (send-pointer-gesture-end-event object
                                          (pointer-gesture-begin-serial object)
                                          now t))
        (setf (pointer-gesture-begin-serial object) serial)
        (send-pointer-gesture-begin-event object serial now focus fingers)
        (incf count))
      (log-message :debug "seat ~A: ~(~A~) gesture begin (~D finger~:P) to ~D object~:P"
                   (seat-name seat) kind fingers count)
      count)))

(defun send-pointer-gesture-update (seat kind &key time (dx 0) (dy 0) (scale 1) (rotation 0))
  "Update the active KIND gesture on SEAT's pointer focus; return how many heard it.

KIND is :SWIPE or :PINCH; a hold gesture has no update event, which is a programming
error here rather than a wire event.  DX and DY are fixed-point deltas, and SCALE and
ROTATION are the pinch magnitude and clockwise degrees the pinch update carries.  Only
objects whose begin has not been ended hear it, and each call gets a fresh TIME or
defaults to SEAT-TIME.  With no active gesture nothing is sent and 0 is returned."
  (unless (member kind '(:swipe :pinch))
    (error "a ~(~A~) gesture has no update event" kind))
  (let ((objects (focus-gesture-objects seat kind :active-only t)))
    (unless objects
      (return-from send-pointer-gesture-update 0))
    (let ((now (or time (seat-time)))
          (count 0))
      (dolist (object objects)
        (ecase kind
          (:swipe
           (zwp-pointer-gesture-swipe-v1.update object now dx dy))
          (:pinch
           (zwp-pointer-gesture-pinch-v1.update object now dx dy scale rotation)))
        (incf count))
      (log-message :debug "seat ~A: ~(~A~) gesture update to ~D object~:P"
                   (seat-name seat) kind count)
      count)))

(defun send-pointer-gesture-end (seat kind &key time cancelled)
  "End the active KIND gesture on SEAT's pointer focus and return how many heard it.

Each object in an open gesture of KIND receives end carrying the serial its begin
carried, TIME (defaulting to SEAT-TIME) and CANCELLED as 1 when true, 0 otherwise, and
its open gesture is forgotten.  An end without a begin is not sent.  Returns the number
of objects sent to."
  (let ((objects (focus-gesture-objects seat kind :active-only t)))
    (unless objects
      (return-from send-pointer-gesture-end 0))
    (let ((now (or time (seat-time)))
          (count 0))
      (dolist (object objects)
        (send-pointer-gesture-end-event object
                                        (pointer-gesture-begin-serial object)
                                        now cancelled)
        (setf (pointer-gesture-begin-serial object) nil)
        (incf count))
      (log-message :debug "seat ~A: ~(~A~) gesture end (~:[normal~;cancelled~]) to ~D object~:P"
                   (seat-name seat) kind cancelled count)
      count)))

(defun pointer-gesture-focus-changed (seat old new)
  "SEAT's pointer focus changed from OLD to NEW: cancel every gesture in flight.

A gesture names the surface it began on, so moving the pointer to another surface or off
the output cannot leave that client inside a gesture that will never end.  Every object
on the seat with an open begin receives end with cancelled 1 and its begin serial, and
its open gesture is forgotten.  Called from SET-POINTER-FOCUS.  Returns NIL."
  (declare (ignore old new))
  (let ((now (seat-time))
        (count 0))
    (dolist (binding (seat-bindings seat))
      (dolist (pointer (seat-resource-pointers binding))
        (unless (resource-destroyed-p pointer)
          (dolist (object (pointer-gestures pointer))
            (when (and (not (resource-destroyed-p object))
                       (pointer-gesture-begin-serial object))
              (send-pointer-gesture-end-event object
                                              (pointer-gesture-begin-serial object)
                                              now t)
              (setf (pointer-gesture-begin-serial object) nil)
              (incf count))))))
    (when (plusp count)
      (log-message :debug "seat ~A: pointer focus changed, cancelled ~D gesture~:P"
                   (seat-name seat) count))
    nil))
