;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The grabs gate: a real client asks to be moved and the compositor moves it;
;;;; the same client asks to be resized and the compositor configures the size.
;;;;
;;;; Run by scripts/grab-gate.sh, which generates the xdg-shell client protocol
;;;; code with wayland-scanner and compiles tests/c-client/wayland-move-client.c.
;;;;
;;;; What only a real client can prove, and what each assertion is therefore for:
;;;;
;;;;   * the serial the client echoed came from a real wl_pointer.button event
;;;;     that the compositor injected, so the grab path is connected to the input
;;;;     path;
;;;;   * the window's scene node follows the pointer while the button is down, and
;;;;     stops when it comes up -- a grab that never ended, or ended twice, shows
;;;;     up here as a position that keeps moving or one that never moves;
;;;;   * the *same* window is not moved by a motion after the button came up;
;;;;   * a resize request becomes an xdg_toplevel.configure carrying the size the
;;;;     drag asked for, which is the only way a compositor can resize a buffer it
;;;;     does not own;
;;;;   * the client never sees a protocol error, so a refused request was refused
;;;;     with silence rather than a disconnect;
;;;;   * Alt+F1 cycles the two windows and Alt+Esc stops the main loop.

(asdf:load-system "cl-compositor-framework")

(in-package #:cl-user)

(defparameter *window-colour* #xFF3C8C3C "The move client's buffer fill: opaque green-ish.")
(defparameter *background* #xFF000000 "The headless compositor's background: opaque black.")
(defvar *ok* t)
(defvar *client-lines* '() "Lines the move client printed so far, oldest first.")

;; CONDITION is one test result: true prints an ok line, false prints FAIL and clears
;; *ok* so the script exits non-zero.  CONTROL and ARGUMENTS are a FORMAT control
;; string and its arguments.  Returns CONDITION.
(defun check (condition control &rest arguments)
  (if condition
      (format t "  ok   ~?~%" control arguments)
      (progn (setf *ok* nil)
             (format t "  FAIL ~?~%" control arguments)))
  condition)

;; Return the resources of TYPE held by COMPOSITOR's clients, gathered from every
;; client's resource list in display order.
(defun resources-of-type (compositor type)
  (loop for client in (wayland.server:display-clients (cf:compositor-display compositor))
        append (remove-if-not (lambda (resource) (typep resource type))
                              (wayland.server:client-resources client))))

;; Return COMPOSITOR's surfaces that are mapped and have a scene node.  Both
;; conditions are checked before the gate drives a surface: an unmapped surface has no
;; window on screen, and one without a scene node has no position to move or compare.
(defun mapped-surfaces (compositor)
  (remove-if-not (lambda (surface)
                   (and (cf:surface-scene-node surface)
                        (wayland.server:surface-mapped-p surface)))
                 (cf:compositor-surfaces compositor)))

;; Return the position of SURFACE's scene node as a list of (X Y).  The list form
;; allows a plain EQUAL against the literal positions the grabs should produce.
(defun node-position (surface)
  (let ((node (cf:surface-scene-node surface)))
    (multiple-value-list (cf.scene:node-position node))))

(defun collect-lines (pty)
  "Read whatever the client printed, appending it to *client-lines*.

A pty whose process has exited raises EIO from LISTEN, which is the normal end of a
drain rather than an error, so any error simply ends the read."
  (handler-case
      (loop while (and pty (listen pty))
            do (let ((line (read-line pty nil nil)))
                 (when line
                   (setf *client-lines* (append *client-lines* (list line))))))
    (error () nil)))

(defun pump (compositor pty seconds)
  "Run COMPOSITOR for SECONDS, reading the client's PTY as it goes.

Each turn polls the display with a 10 ms timeout and then drains the pty, so the
compositor keeps serving its clients while their output becomes visible."
  (let ((deadline (+ (get-internal-real-time)
                     (* seconds internal-time-units-per-second)))
        (display (cf:compositor-display compositor)))
    (loop until (> (get-internal-real-time) deadline)
          do (wayland.server:run-once display :timeout 0.01)
             (collect-lines pty))))

;; Run COMPOSITOR until PREDICATE returns true, or SECONDS pass.  Each turn drains
;; the client's pty, calls PREDICATE and then runs one compositor iteration with a
;; 10 ms timeout, so a predicate reading *client-lines* sees the newest output.
;; Returns PREDICATE's value, or NIL when the deadline passes first.
(defun pump-until (compositor pty predicate seconds)
  (let ((deadline (+ (get-internal-real-time)
                     (* seconds internal-time-units-per-second)))
        (display (cf:compositor-display compositor)))
    (loop
      (collect-lines pty)
      (let ((value (funcall predicate)))
        (when value (return value))
        (when (> (get-internal-real-time) deadline)
          (return nil))
        (wayland.server:run-once display :timeout 0.01)))))

;; Return the first client line containing NEEDLE, or NIL after SECONDS.  The search
;; covers the lines already collected before COMPOSITOR is pumped, so a line that
;; arrived during an earlier step is found without waiting.
(defun wait-for-line (compositor pty needle seconds)
  (or (find needle *client-lines* :test #'search)
      (pump-until compositor pty
                  (lambda () (find needle *client-lines* :test #'search))
                  seconds)))

;; Check that the client prints a line containing NEEDLE within five seconds, and
;; return that line, trailing return character included, or NIL when no line arrives.
;; The wait is recorded as one check either way.
(defun expect-line (compositor pty needle)
  (let ((line (wait-for-line compositor pty needle 5)))
    (check line "client printed ~S~@[: ~A~]" needle
           (and line (string-trim '(#\Return) line)))
    line))

;;; ---------------------------------------------------------------------------
;;; The steps, in the order a person would do them
;;; ---------------------------------------------------------------------------

(defun move-and-release (compositor pty surface)
  "Click, drag and release the window, checking that it follows the pointer once.

The client asks to be moved on the press; the window then tracks the pointer by
(30,40), stops on the release and ignores motion afterwards, both as a scene-node
position and as a drawn pixel."
  (cf:inject-pointer-motion compositor 50 50)
  (pump compositor pty 0.1)
  (cf:inject-pointer-button compositor :left :pressed)
  (expect-line compositor pty "move ")
  (check (cf:compositor-grab compositor)
         "a grab is active after the client's move request")

  (cf:inject-pointer-motion compositor 80 90)
  (pump compositor pty 0.1)
  (check (equal '(30 40) (node-position surface))
         "the drag moved the window to ~S, not (30,40)" (node-position surface))

  (cf:inject-pointer-button compositor :left :released)
  (pump compositor pty 0.1)
  (check (null (cf:compositor-grab compositor))
         "the grab ended on the button release")

  (cf:inject-pointer-motion compositor 140 150)
  (pump compositor pty 0.1)
  (check (equal '(30 40) (node-position surface))
         "motion after the release left the window at ~S" (node-position surface))

  (cf:render-frame compositor)
  (check (= *window-colour* (cf:frame-pixel compositor 80 90))
         "the window is drawn at its new position (#x~8,'0X)"
         (cf:frame-pixel compositor 80 90)))

(defun resize (compositor pty)
  "Resize the 200x150 window by dragging and check the configure each drag produces.

A right-button drag from (130,115) to (170,145) asks for the delta (40,30), so the
client is configured for 240x180.  A second drag past the bottom edge and then past
the right edge shows one axis clamping to the output while the other keeps
following the pointer."
  (cf:inject-pointer-motion compositor 130 115)
  (pump compositor pty 0.1)
  (cf:inject-pointer-button compositor :right :pressed)
  (expect-line compositor pty "resize ")
  (check (cf:compositor-grab compositor)
         "a grab is active after the client's resize request")

  (cf:inject-pointer-motion compositor 170 145)
  (pump compositor pty 0.2)
  (check (wait-for-line compositor pty "configure 240x180" 5)
         "the compositor configured the client for 240x180")

  (cf:inject-pointer-button compositor :right :released)
  (pump compositor pty 0.1)
  (check (null (cf:compositor-grab compositor))
         "the resize grab ended on the button release")

  ;; A resize stops where the output does.  The window's anchored top-left is
  ;; (30,40), so its bottom-right edge may travel to (512,512) and no further: the
  ;; drag asks for 482x472 however far the pointer goes.
  (cf:inject-pointer-motion compositor 80 80)
  (pump compositor pty 0.1)
  (cf:inject-pointer-button compositor :right :pressed)
  ;; The client asks on the press and the grab takes the pointer where it is at that
  ;; moment, so the pointer is not moved before the press: doing so would give the
  ;; drag a zero delta.  The pump lets the request arrive; the stale "resize" line
  ;; from the first drag is still in the log, so the grab type is what is checked.
  (pump compositor pty 0.2)
  (check (typep (cf:compositor-grab compositor) 'cf.grab:resize-grab)
         "a second resize grab started from inside the window")
  ;; The pointer goes past the bottom edge while x stays inside: the grab survives,
  ;; the height stops at the output and the width keeps following.  A drag that stops
  ;; entirely here is the failure these checks guard against.  This drag starts at
  ;; (80,80) on the 200x150 window whose anchored top-left is (30,40), so the client
  ;; is asked for 320x472 and then for a wider window as x advances.
  (cf:inject-pointer-motion compositor 200 600)
  (pump compositor pty 0.2)
  (check (and (cf:compositor-grab compositor)
              (wait-for-line compositor pty "configure 320x472" 5))
         "a drag past the bottom edge keeps resizing x (320x472)")
  (cf:inject-pointer-motion compositor 300 600)
  (pump compositor pty 0.2)
  (check (wait-for-line compositor pty "configure 420x472" 5)
         "and keeps following it, with the height still at the output's bound (420x472)")
  (cf:inject-pointer-motion compositor 500 500)
  (pump compositor pty 0.2)
  (check (wait-for-line compositor pty "configure 482x472" 5)
         "until x reaches the edge too, where both stop (482x472, not 1120x1070)")
  (cf:inject-pointer-button compositor :right :released)
  (pump compositor pty 0.1)
  (check (null (cf:compositor-grab compositor))
         "and the clamped resize ended on the release"))

(defun keybindings (compositor pty)
  "Check that Alt+F1 raises and focuses the bottom window and Alt+Esc stops the loop."
  (let* ((surface (first (mapped-surfaces compositor)))
         (node (cf:surface-scene-node surface))
         (seat (cf:compositor-seat compositor))
         (root (cf.scene:scene-root (cf:compositor-scene compositor))))
    (cf:inject-key compositor "Alt_L" :pressed)
    (cf:inject-key compositor "F1" :pressed)
    (cf:inject-key compositor "F1" :released)
    (cf:inject-key compositor "Alt_L" :released)
    (pump compositor pty 0.2)
    (check (eq node (car (last (cf.scene:node-children root))))
           "alt+F1 raised the bottom window")
    (check (eq surface (wayland.server:seat-keyboard-focus seat))
           "alt+F1 focused the window it raised")

    (cf:inject-key compositor "Alt_L" :pressed)
    (cf:inject-key compositor "Escape" :pressed)
    (cf:inject-key compositor "Escape" :released)
    (cf:inject-key compositor "Alt_L" :released)
    (check (wayland.reactor:stopped-p
            (wayland.server:display-reactor (cf:compositor-display compositor)))
           "alt+Esc asked the main loop to stop")))

;;; ---------------------------------------------------------------------------
;;; Main
;;; ---------------------------------------------------------------------------

(let* ((client (or (uiop:getenv "MOVE_CLIENT")
                   (error "MOVE_CLIENT is not set")))
       (png (or (uiop:getenv "FRAME_PNG") "/tmp/cl-wayland-grab.png"))
       (compositor (cf:make-headless-compositor :width 512 :height 512
                                                :background *background*))
       (display (cf:compositor-display compositor))
       (process nil)
       (process-b nil)
       (pty nil))

  (unwind-protect
       (progn
         (format t "compositor: 512x512 headless, socket ~A~%"
                 (wayland.server:display-socket-path display))

         ;; 1. A window that can ask to be moved, and a click that reaches it.
         (setf process (sb-ext:run-program client
                                           (list "--width" "200" "--height" "150")
                                           :wait nil :pty t)
               pty (sb-ext:process-pty process))
         (let ((surface (pump-until compositor pty
                                    (lambda () (first (mapped-surfaces compositor)))
                                    20)))
           (check surface "a window mapped within 20 s")
           (when surface
             (format t "window: node at ~S, buffer ~Dx~D~%"
                     (node-position surface)
                     (cf.scene:node-width (cf:surface-scene-node surface))
                     (cf.scene:node-height (cf:surface-scene-node surface)))
             (check (equal '(0 0) (node-position surface))
                    "the first window is at ~S, not (0,0)" (node-position surface))
             (move-and-release compositor pty surface)
             (resize compositor pty)

             ;; 2. A second window, so cycling has somewhere to go.
             (setf process-b (sb-ext:run-program "weston-simple-shm" nil
                                                 :wait nil :output t :error t
                                                 :search t))
             (check (pump-until compositor pty
                                (lambda () (>= (length (mapped-surfaces compositor)) 2))
                                20)
                    "the second window mapped")
             (keybindings compositor pty)

             ;; 3. The client is still connected: a refused request is silence, and
             ;;    nothing the compositor sent was a protocol error.
             (check (sb-ext:process-alive-p process)
                    "the move client is still connected at the end")
             (cf:write-frame-png compositor png)
             (format t "screenshot: ~A~%" png))))

    ;; Stop both clients, prove the teardown left nothing, then close.
    (dolist (p (list process process-b))
      (when (and p (sb-ext:process-alive-p p))
        (ignore-errors (sb-ext:process-kill p 15))))
    (pump compositor pty 0.3)
    (let ((left (length (wayland.server:display-clients display))))
      (if (zerop left)
          (format t "teardown: no clients, no objects left~%")
          (progn (setf *ok* nil)
                 (format t "  FAIL ~D client(s) still connected after the clients exited~%"
                         left))))
    (wayland.server:close-display display)
    (when pty
      (ignore-errors (collect-lines pty)))
    (dolist (p (list process process-b))
      (when p (ignore-errors (sb-ext:process-close p))))
    (format t "~&~:[FAILED~;PASSED~]~%" *ok*)
    (uiop:quit (if *ok* 0 1))))
