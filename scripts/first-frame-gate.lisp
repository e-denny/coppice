;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The first-frame gate: a real terminal opens once, at its slot, with nothing
;;;; drawn before it.
;;;;
;;;; Run by scripts/first-frame-gate.sh.  The environment carries KITTY (a system
;;;; binary with its own libwayland) and FIRST_FRAME_LOG_DIR.
;;;;
;;;; Why a real client: the claim is about the xdg-shell handshake -- that the configure
;;;; which asks a client for its size carries the size the compositor is about to give
;;;; it -- and a fake toplevel would be asserting the test's own arithmetic.  kitty
;;;; picks a size of its own when it is told "you choose", which is what made a terminal
;;;; appear at 1011x663 for a round trip and then snap to its slot (D246).
;;;;
;;;; What is asserted, and why each assertion is a real one:
;;;;
;;;;   * the configure a toplevel is given at its first commit carries a size, and it
;;;;     is the window's slot                    -- not 0x0, "you choose";
;;;;   * the window is in the model, and in a frame, while it has no buffer -- the
;;;;     placement is what knows the slot at that moment;
;;;;   * the frame drawn in that moment is the bare background: no border, no bar, no
;;;;     empty box                            -- chrome around nothing is the flash;
;;;;   * every size the window is ever drawn at is either nothing (no buffer yet) or
;;;;     the slot: 1011x663 is never on the screen;
;;;;   * the mapped window takes the keyboard and its client's pixels reach the
;;;;     frame                                  -- the window is a window, not a record.
;;;;
;;;; The output is 1280x800 with no configuration, so the slot of a lone window is the
;;;; whole output: no bar, no border and no gap is the default decoration.

(asdf:load-system "rattoon")

(in-package #:cl-user)

(defparameter *width* 1280)
(defparameter *height* 800)
(defparameter *background* #xFF000000
  "Opaque black, the colour the headless target is cleared to until something draws.")
(defvar *failures* 0)

(defun check (value control &rest arguments)
  (if value
      (format t "  ok   ~?~%" control arguments)
      (progn (incf *failures*)
             (format t "  FAIL ~?~%" control arguments)))
  value)

(defun pump (compositor seconds)
  "Dispatch COMPOSITOR's clients for SECONDS of real time."
  (let ((deadline (+ (get-internal-real-time)
                     (* seconds internal-time-units-per-second)))
        (display (cf:compositor-display compositor)))
    (loop until (> (get-internal-real-time) deadline)
          do (wayland.server:run-once display :timeout 0.005))))

(defun pump-until (compositor predicate seconds)
  "Dispatch until PREDICATE answers true, and return its value, or NIL on the deadline.

The value is what the predicate answered, so a caller can wait for a toplevel *and* keep
it: polling for a boolean and then looking again would race the client."
  (let ((deadline (+ (get-internal-real-time)
                     (* seconds internal-time-units-per-second)))
        (display (cf:compositor-display compositor)))
    (loop
      (let ((value (funcall predicate)))
        (when value (return value))
        (when (> (get-internal-real-time) deadline) (return nil))
        (wayland.server:run-once display :timeout 0.005)))))

(defun toplevels (compositor)
  "Every xdg_toplevel of every client of COMPOSITOR, in connection order."
  (loop for client in (wayland.server:display-clients (cf:compositor-display compositor))
        append (remove-if-not (lambda (resource)
                                (typep resource 'wayland.server:xdg-toplevel))
                              (wayland.server:client-resources client))))

(defun toplevel-surface (toplevel)
  (let ((shell (wayland.server:xdg-toplevel-shell-surface toplevel)))
    (and shell (wayland.server:xdg-surface-surface shell))))

(defun slot-size (toplevel)
  "The size the last configure for TOPLEVEL carried, as two values."
  (values (wayland.server:xdg-toplevel-configure-width toplevel)
          (wayland.server:xdg-toplevel-configure-height toplevel)))

(defun drawn-size (surface)
  "The size SURFACE is drawn at, as two values: its buffer's layout size."
  (let ((node (and surface (cf:surface-scene-node surface))))
    (if node
        (values (cf.scene:node-width node) (cf.scene:node-height node))
        (values 0 0))))

(let* ((log-dir (uiop:getenv "FIRST_FRAME_LOG_DIR"))
       (runtime-dir (or (uiop:getenv "FIRST_FRAME_RUNTIME_DIR")
                        (error "FIRST_FRAME_RUNTIME_DIR is not set")))
       (client (or (uiop:getenv "KITTY") (error "KITTY is not set")))
       (session nil)
       (process nil)
       (sizes '()))
  (unwind-protect
       (progn
         (setf session (rattoon:start :mode :headless
                                      :width *width* :height *height*
                                      :workspace-count 1
                                      :display-name "wayland-0"
                                      :runtime-dir runtime-dir
                                      :background *background*
                                      :state-file nil
                                      :config-path nil
                                      :gl t))
         (let ((compositor (rattoon:session-compositor session)))
           (setf process
                 (sb-ext:run-program client (list "-o" "single_instance=no")
                                     :wait nil
                                     :output (format nil "~A/kitty.log" (or log-dir "/tmp"))
                                     :error :output
                                     :environment
                                     (cons (format nil "XDG_RUNTIME_DIR=~A" runtime-dir)
                                           (cons "WAYLAND_DISPLAY=wayland-0"
                                                 (remove-if
                                                  (lambda (entry)
                                                    (or (uiop:string-prefix-p "XDG_RUNTIME_DIR=" entry)
                                                        (uiop:string-prefix-p "WAYLAND_DISPLAY=" entry)
                                                        (uiop:string-prefix-p "DISPLAY=" entry)))
                                                  (sb-ext:posix-environ))))))
           ;; 1. The initial configure carries the slot.  This is the whole decision: a
           ;;    client told 0x0 picks its own size, and the resize is the flash.
           (let ((toplevel (pump-until compositor
                                       (lambda () (first (toplevels compositor)))
                                       30)))
             (check toplevel "the client created a toplevel")
             (when toplevel
               (let ((surface (toplevel-surface toplevel)))
                 (multiple-value-bind (width height) (slot-size toplevel)
                   (check (and (plusp width) (plusp height))
                          "its first configure carries a size (~Dx~D), not \"you choose\""
                          width height)
                   (check (and (= *width* width) (= *height* height))
                          "and the size is the window's slot: ~Dx~D"
                          *width* *height*)
                   ;; 2. Placed before it drew: in the model, in a frame, no buffer.
                   (check (and (not (wayland.server:surface-mapped-p surface))
                               (not (wayland.server:surface-current-buffer surface)))
                          "the client has not committed a buffer yet, which is the moment
                           the compositor had to know the size")
                   (check (and (rattoon:window-frame surface compositor)
                               (cf:surface-scene-node surface))
                          "the window is in a frame with a scene node already")
                   ;; 3. Nothing is drawn for it: the frame's chrome waits for the first
                   ;;    buffer.  Asked of the nodes rather than of the pixels because
                   ;;    the client can commit while a frame is being read back, and this
                   ;;    is the state that decides the picture either way.
                   (let* ((frame (rattoon:window-frame surface compositor))
                          (nodes (and frame (rattoon::frame-decoration-nodes frame)))
                          (background (and nodes
                                           (rattoon::frame-decoration-nodes-background
                                            nodes))))
                     (check (and background
                                 (not (cf.scene:node-visible-p background)))
                            "the frame's chrome is hidden while its window has no buffer:
                             no border, no bar, no empty box"))
                   ;; 4. Every size it is ever drawn at is the slot.  A client that kept
                   ;;    its own size would show one frame of it, which is what the gate
                   ;;    is for; sampling continues until it maps.
                   (let ((deadline (+ (get-internal-real-time)
                                      (* 30 internal-time-units-per-second))))
                     (loop
                       (multiple-value-bind (draw-w draw-h) (drawn-size surface)
                         (when (plusp draw-w)
                           (pushnew (list draw-w draw-h) sizes :test #'equal)))
                       (when (wayland.server:surface-mapped-p surface) (return))
                       (when (> (get-internal-real-time) deadline) (return))
                       (wayland.server:run-once (cf:compositor-display compositor)
                                                :timeout 0.002)))
                   (check (every (lambda (size) (equal (list *width* *height*) size)) sizes)
                          "the window is never drawn at any size but its slot (saw ~S)"
                          sizes)
                   (multiple-value-bind (draw-w draw-h) (drawn-size surface)
                     (check (equal (list *width* *height*) (list draw-w draw-h))
                            "and its first buffer is that size: ~Dx~D" draw-w draw-h))
                   ;; 5. It is a window: the keyboard, and its own pixels on the screen.
                   (check (eq surface
                              (wayland.server:seat-keyboard-focus
                               (cf:compositor-seat compositor)))
                          "the window that was placed before it drew takes the keyboard")
                   (cf:request-frame compositor)
                   (pump compositor 0.3)
                   (let ((lit 0))
                     (loop for y from 0 below *height* by 40
                           do (loop for x from 0 below *width* by 40
                                    do (unless (= *background*
                                                  (cf:frame-pixel compositor x y))
                                         (incf lit))))
                     (check (plusp lit)
                            "and its client's pixels are in the frame (~D of ~D samples)"
                            lit (* (floor *height* 40) (floor *width* 40)))))))))
    (when (and process (sb-ext:process-alive-p process))
      (ignore-errors (sb-ext:process-kill process 15))
      (ignore-errors (sb-ext:process-close process)))
    (when session (ignore-errors (rattoon:stop session))))))

(format t "~%first-frame-gate: ~D failure~:P~%" *failures*)
(uiop:quit (if (zerop *failures*) 0 1))
