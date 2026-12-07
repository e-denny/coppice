;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; cl-tinywl's policy, without clients.
;;;;
;;;; Every decision tinywl.c makes that a gate cannot isolate is here: which edge a
;;;; press asks for, where a window is placed, what Alt+left does to a node, how big a
;;;; resize asks the client to be, and which keys belong to the compositor.  The
;;;; behaviour those decisions add up to needs two real clients and lives in
;;;; scripts/tinywl-parity.lisp.
;;;;
;;;; A surface is faked the way the scene tests fake one: a wl_surface with a buffer
;;;; of known size and a client whose only role is an id, because the log line the
;;;; framework writes about a placed window names it.

(in-package #:cl-user)

(defpackage #:wayland.test.tinywl
  (:use #:cl #:rove)
  (:local-nicknames (#:srv #:wayland.server)
                    (#:scene #:cf.scene)
                    (#:grab #:cf.grab)
                    (#:kb #:cf.keybindings)
                    (#:input #:cf.input))
  (:documentation "Tests for cl-tinywl: placement, edges, drags and bindings."))

(in-package #:wayland.test.tinywl)

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;; ---------------------------------------------------------------------------

(defparameter *background* #xFF000000 "The compositor's background, as a pixel.")

(defvar *directory-counter* 0)

;; A fresh private runtime directory, mode 0700, whose path name ends in a slash so a
;; caller can append a socket name to it.
(defun make-test-directory ()
  (let ((path (format nil "/tmp/cl-wayland-tinywl-test-~D-~D/"
                      (get-universal-time) (incf *directory-counter*))))
    (ensure-directories-exist path)
    (wayland.ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

(defmacro with-tinywl ((tinywl &key (width 512) (height 512) (scale 1)) &body body)
  "Run BODY with a tinywl compositor on a private socket and a quiet server.

WIDTH, HEIGHT and SCALE are the compositor's layout size and scale, defaulting to
512, 512 and 1; TINYWL names the variable BODY sees.  The display's socket lives in a
fresh private runtime directory, which is removed when BODY finishes."
  (let ((directory (gensym "DIRECTORY")))
    `(let ((,directory (make-test-directory))
           (srv:*log-level* :warn))
       (unwind-protect
            (let ((,tinywl (tinywl:make-tinywl :width ,width :height ,height :scale ,scale
                                               :display-name "tinywl-test-0"
                                               :runtime-dir ,directory)))
              (unwind-protect (locally ,@body)
                (srv:close-display (cf:compositor-display ,tinywl))))
         (ignore-errors (uiop:delete-directory-tree (pathname ,directory)
                                                    :validate t))))))

(defun fake-window (tinywl &key (width 200) (height 150) (x 0) (y 0))
  "A mapped surface with a buffer of WIDTH x HEIGHT, and its scene node at (X, Y).

TINYWL is the compositor that takes the toplevel.  WIDTH and HEIGHT are the buffer's
size in layout pixels; X and Y are the scene position the node is moved to.  Returns
the CF-SURFACE.

The client is a client object with an id and a descriptor that is never used: the
surface needs one because a placed window is logged by client id, and a real
connection would make this a gate rather than a test."
  (let* ((display (cf:compositor-display tinywl))
         (client (make-instance 'srv:client :id 99 :display display :fd -1))
         (surface (make-instance 'cf:cf-surface
                                 :client client :id 9 :interface nil :version 1))
         (buffer (make-instance 'srv:shm-buffer
                                :pool nil :offset 0
                                :width width :height height
                                :stride (* 4 width) :format 0))
         (node (cf:on-new-toplevel tinywl surface)))
    (setf (srv:surface-current-buffer surface) buffer
          (srv:surface-mapped-p surface) t)
    (scene:set-node-position node x y)
    surface))

;;; ---------------------------------------------------------------------------
;;; Fullscreen
;;;
;;; A configure is an event, so proving one was sent needs either a socket or a
;;; recording object.  The socket would make this a gate; a subclass that records
;;; applies the trick the drm tests use for the card's ioctls to the server's events
;;; -- the two classes below are what a client would have read.
;;; ---------------------------------------------------------------------------

(defclass recording-toplevel (srv:xdg-toplevel)
  ((configures :initform nil :accessor recording-toplevel-configures))
  (:documentation "An xdg_toplevel that keeps its configures, newest first."))

(defun configure-state-list (states)
  "STATES as the list of enum values a configure's octet vector carries.

STATES is the octet vector the configure carries; the result is a list of 32-bit
integers, little-endian.  SEND-CONFIGURE encodes the list on the way out (a
zero-length array is NIL on the wire), so a recorder sees the bytes a client would
decode, not the list the compositor built -- which is the thing worth asserting on."
  (loop for i from 0 below (length states) by 4
        collect (+ (aref states i)
                   (ash (aref states (+ i 1)) 8)
                   (ash (aref states (+ i 2)) 16)
                   (ash (aref states (+ i 3)) 24))))

(defun configure-shapes (toplevel)
  "Every configure TOPLEVEL recorded, newest first, as (WIDTH HEIGHT STATES).

WIDTH and HEIGHT are the size the configure asked for; STATES is the decoded list of
enum values.  Returns the list of configures, newest first."
  (loop for (width height states) in (recording-toplevel-configures toplevel)
        collect (list width height (configure-state-list states))))

(defmethod xdg-shell:xdg-toplevel.configure ((toplevel recording-toplevel)
                                       width height states)
  (push (list width height states) (recording-toplevel-configures toplevel)))

(defclass recording-shell (srv:xdg-surface)
  ((configures :initform nil :accessor recording-shell-configures))
  (:documentation "An xdg_surface that keeps the serials it was configured with."))

(defmethod xdg-shell:xdg-surface.configure ((shell recording-shell) serial)
  (push serial (recording-shell-configures shell)))

(defun fake-toplevel (tinywl &key (width 200) (height 150))
  "A toplevel and xdg_surface over a real CF-SURFACE placed in TINYWL's scene.

WIDTH and HEIGHT are the surface buffer's size in layout pixels.  Returns
(values toplevel shell surface).  The surface is owned by a CF-COMPOSITOR resource
pointing back at TINYWL, which is what lets the framework's fullscreen hook find the
output size -- the link WL_COMPOSITOR.CREATE_SURFACE makes."
  (let* ((surface (fake-window tinywl :width width :height height))
         (client (srv:resource-client surface))
         (owner (make-instance 'cf.backend.headless:cf-compositor
                               :client client :id 3 :interface nil :version 3
                               :surface-class 'cf.backend.headless:cf-surface
                               :headless tinywl))
         (shell (make-instance 'recording-shell
                               :client client :id 11 :interface nil :version 1))
         (toplevel (make-instance 'recording-toplevel
                                  :client client :id 12 :interface nil :version 1)))
    (setf (srv:surface-owner surface) owner
          (srv:xdg-surface-surface shell) surface
          (srv:xdg-surface-role-name shell) :toplevel
          (srv:xdg-surface-role shell) toplevel
          (srv:xdg-toplevel-shell-surface toplevel) shell)
    (values toplevel shell surface)))

(deftest a-fullscreen-request-is-configured-at-the-outputs-size
  ;; Fullscreen needs a client that covers the output, and a client cannot cover an
  ;; output whose size it was never told: weston-simple-egl -f stayed 250x250 while
  ;; set_fullscreen was a logged no-op.
  (with-tinywl (tinywl :width 512 :height 400)
    (multiple-value-bind (toplevel shell surface) (fake-toplevel tinywl)
      (xdg-shell:xdg-toplevel.set-fullscreen toplevel nil)
      (ok (srv:xdg-toplevel-fullscreen-p toplevel)
          "the compositor has configured this window fullscreen")
      (ok (equal (list (list 512 400 (list xdg-shell:+xdg-toplevel-state-fullscreen+)))
                 (configure-shapes toplevel))
          (format nil "one configure at the output's layout size with the fullscreen state, got ~S"
                  (configure-shapes toplevel)))
      (ok (= 1 (length (recording-shell-configures shell)))
          "and the xdg_surface.configure that carries its serial")
      (ok (equal '(0 0) (multiple-value-list
                         (scene:node-position (cf:surface-scene-node surface))))
          "the window is at the output's origin, not where the cascade put it"))))

(deftest leaving-fullscreen-configures-the-size-the-window-had
  (with-tinywl (tinywl :width 512 :height 400)
    (multiple-value-bind (toplevel) (fake-toplevel tinywl)
      ;; What the client was configured before it asked: a 200x150 window.
      (setf (srv:xdg-toplevel-configure-width toplevel) 200
            (srv:xdg-toplevel-configure-height toplevel) 150)
      (xdg-shell:xdg-toplevel.set-fullscreen toplevel nil)
      (xdg-shell:xdg-toplevel.unset-fullscreen toplevel)
      (ok (not (srv:xdg-toplevel-fullscreen-p toplevel))
          "the fullscreen claim is withdrawn")
      (ok (null (srv:xdg-toplevel-restore-size toplevel))
          "and the saved size is spent, not kept for a second unset")
      (ok (equal (list (list 200 150 nil)
                       (list 512 400 (list xdg-shell:+xdg-toplevel-state-fullscreen+)))
                 (configure-shapes toplevel))
          (format nil "the restore configure carries no fullscreen state, got ~S"
                  (configure-shapes toplevel))))))

(deftest a-focus-change-keeps-a-fullscreen-window-fullscreen-and-its-size
  ;; SET-TOPLEVEL-ACTIVATED recomputes the state array from the compositor's flags.
  ;; Echoing only `activated' would tell a focused fullscreen client it is neither,
  ;; and resetting the size would shrink the window on every focus change.
  ;;
  ;; A configure is requested and sent at the end of the cycle, so each assertion runs
  ;; one cycle first -- that is the interface, not a workaround.
  (with-tinywl (tinywl :width 512 :height 400)
    (multiple-value-bind (toplevel) (fake-toplevel tinywl)
      (xdg-shell:xdg-toplevel.set-fullscreen toplevel nil)
      (srv:set-toplevel-activated toplevel t)
      ;; No frame: this asks what the *shell* sends, and the fake window's buffer has
      ;; no pool to draw from.  The configure idle is its own idle and runs anyway.
      (setf (cf.backend.headless:compositor-dirty-p tinywl) nil)
      (srv:run-once (cf:compositor-display tinywl) :timeout 0)
      (ok (equal (list 512 400 (list xdg-shell:+xdg-toplevel-state-fullscreen+
                                     xdg-shell:+xdg-toplevel-state-activated+))
                 (first (configure-shapes toplevel)))
          "active and fullscreen, at the output's size")
      (srv:set-toplevel-activated toplevel nil)
      (setf (cf.backend.headless:compositor-dirty-p tinywl) nil)
      (srv:run-once (cf:compositor-display tinywl) :timeout 0)
      (ok (equal (list 512 400 (list xdg-shell:+xdg-toplevel-state-fullscreen+))
                 (first (configure-shapes toplevel)))
          "losing focus drops activated and keeps fullscreen"))))

(deftest unset-fullscreen-without-fullscreen-sends-nothing
  (with-tinywl (tinywl)
    (multiple-value-bind (toplevel) (fake-toplevel tinywl)
      (xdg-shell:xdg-toplevel.unset-fullscreen toplevel)
      (ok (null (recording-toplevel-configures toplevel))
          "a request for a state change that is not happening is a no-op"))))

(deftest a-compositor-with-no-output-layout-answers-fullscreen-honestly
  ;; The default hook: no size, so no configure and no claim.  A client told it is
  ;; fullscreen on a screen nobody sized would draw a wrong frame.
  (with-tinywl (tinywl)
    (multiple-value-bind (toplevel shell surface) (fake-toplevel tinywl)
      (setf (srv:surface-owner surface) nil)
      (xdg-shell:xdg-toplevel.set-fullscreen toplevel nil)
      (ok (null (recording-toplevel-configures toplevel))
          "nothing was configured")
      (ok (null (recording-shell-configures shell)))
      (ok (not (srv:xdg-toplevel-fullscreen-p toplevel))
          "and the compositor does not claim a state it did not give"))))

;;; ---------------------------------------------------------------------------
;;; Edges
;;; ---------------------------------------------------------------------------

(deftest a-client-border-is-where-the-pointer-can-reach-it
  ;; A client-side decoration sets an input region that excludes its shadow, so the
  ;; visible left border sits inside the surface's bounding box.  Measuring the grab
  ;; margin from the box puts that border outside it and reads a press on it as "the
  ;; body", which resizes from the bottom-right: the wrong border moves.
  (with-tinywl (tinywl)
    (let* ((surface (fake-window tinywl :width 806 :height 563))
           (node (cf:surface-scene-node surface)))
      ;; weston-terminal's own numbers: a 32-pixel shadow on every side.
      (setf (srv:surface-input-region surface) '((32 32 742 499)))
      (multiple-value-bind (left top width height) (tinywl:pointer-reach node)
        (ok (equal (list left top width height) '(32 32 742 499))
            (format nil "the reach of the window is its input region in output space (~S)"
                    (list left top width height))))
      (ok (= grab:+edge-left+ (tinywl:edges-at node 34 300))
          "two pixels inside the visible left border is the left edge")
      (ok (= grab:+edge-right+ (tinywl:edges-at node 770 300))
          "two pixels inside the visible right border is the right edge")
      (ok (= (logior grab:+edge-right+ grab:+edge-bottom+)
             (tinywl:edges-at node 400 300))
          "the middle of the window is still its bottom-right corner")
      ;; A surface with no input region is its own reach: every undecorated client.
      (setf (srv:surface-input-region surface) nil)
      (ok (= 806 (nth-value 2 (tinywl:pointer-reach node)))
          "a client with no input region reaches to its buffer's edge (806)"))))

(deftest a-window-with-no-geometry-is-its-own-buffer
  ;; Resize arithmetic is in window-geometry coordinates, because that is what an
  ;; xdg_toplevel.configure's size means.  A client that sets no geometry (no
  ;; client-side decoration) is its own buffer, which is every test client here.
  (with-tinywl (tinywl)
    (let* ((surface (fake-window tinywl :width 200 :height 150 :x 100 :y 50))
           (node (cf:surface-scene-node surface)))
      (multiple-value-bind (x y width height) (grab:node-geometry node)
        (ok (equal (list x y width height) '(0 0 200 150))
            (format nil "no geometry, so the buffer is the window (~S)"
                    (list x y width height))))
      (let ((resize (grab:begin-resize-grab node 295 125 grab:+edge-right+)))
        (ok (= 300 (grab:resize-grab-anchor-right resize))
            "and the anchored edge is the buffer's right edge")))))

(deftest edges-at-finds-the-side-the-pointer-is-on
  (let ((node (scene:make-rect-node 200 150 #xFF000000)))
    (scene:set-node-position node 100 50)
    (ok (= grab:+edge-left+ (tinywl:edges-at node 102 125))
        "two pixels in from the left is the left edge")
    (ok (= grab:+edge-right+ (tinywl:edges-at node 295 125))
        "five pixels in from the right is the right edge")
    (ok (= grab:+edge-top+ (tinywl:edges-at node 200 55))
        "five pixels below the top is the top edge")
    (ok (= grab:+edge-bottom+ (tinywl:edges-at node 200 195))
        "five pixels above the bottom is the bottom edge")
    (ok (= (logior grab:+edge-left+ grab:+edge-top+) (tinywl:edges-at node 105 52))
        "the top-left corner is both")
    (ok (= (logior grab:+edge-right+ grab:+edge-bottom+)
           (tinywl:edges-at node 295 195))
        "the bottom-right corner is both")
    (ok (= (logior grab:+edge-right+ grab:+edge-bottom+)
           (tinywl:edges-at node 200 120))
        "the body of the window is its bottom-right corner")))

;;; ---------------------------------------------------------------------------
;;; Placement
;;; ---------------------------------------------------------------------------

(deftest every-window-lands-at-the-origin-and-on-top
  ;; tinywl places nothing, so the second window covers the first and the stack is
  ;; the only thing that separates them.  This is the one place cl-tinywl
  ;; deliberately differs from the framework's cascade.
  (with-tinywl (tinywl)
    (let* ((first (fake-window tinywl))
           (second (fake-window tinywl))
           (root (scene:scene-root (cf:compositor-scene tinywl)))
           (children (scene:node-children root)))
      (ok (equal '(0 0) (multiple-value-list
                         (scene:node-position (cf:surface-scene-node first))))
          "the first window is at the origin")
      (ok (equal '(0 0) (multiple-value-list
                         (scene:node-position (cf:surface-scene-node second))))
          "and so is the second")
      (ok (eq (cf:surface-scene-node second) (car (last children)))
          "the window created last is drawn last"))))

;;; ---------------------------------------------------------------------------
;;; Hit testing
;;; ---------------------------------------------------------------------------

(deftest desktop-toplevel-at-finds-the-window-under-a-point
  (with-tinywl (tinywl)
    (let ((surface (fake-window tinywl :width 200 :height 150)))
      (multiple-value-bind (found x y) (tinywl:desktop-toplevel-at tinywl 100 75)
        (ok (eq surface found) "a point over the window finds it")
        (ok (= 100 x) "in the window's own coordinates")
        (ok (= 75 y)))
      (multiple-value-bind (found x y) (tinywl:desktop-toplevel-at tinywl 400 400)
        (declare (ignore x y))
        (ok (null found) "the bare output is nothing")))))

;;; ---------------------------------------------------------------------------
;;; Drags
;;; ---------------------------------------------------------------------------

(deftest a-move-grab-follows-the-pointer-and-stops
  (with-tinywl (tinywl)
    (let* ((surface (fake-window tinywl))
           (node (cf:surface-scene-node surface)))
      (cf:inject-pointer-motion tinywl 50 50)
      (ok (tinywl:begin-interactive tinywl surface :move) "a move grab starts")
      (ok (typep (cf:compositor-grab tinywl) 'grab:move-grab)
          "and it is a move grab")
      (cf:inject-pointer-motion tinywl 80 90)
      (ok (equal '(30 40) (multiple-value-list (scene:node-position node)))
          "the window followed the pointer's delta")
      (cf:inject-pointer-button tinywl :left :released)
      (ok (null (cf:compositor-grab tinywl)) "the release ended the grab")
      (cf:inject-pointer-motion tinywl 200 200)
      (ok (equal '(30 40) (multiple-value-list (scene:node-position node)))
          "and a later motion does not move it"))))

(deftest a-resize-grab-asks-for-the-size-the-edge-implies
  (with-tinywl (tinywl)
    (let* ((surface (fake-window tinywl))
           (node (cf:surface-scene-node surface)))
      ;; A press in the bottom-right corner, then a drag of (40, 30).
      (cf:inject-pointer-motion tinywl 195 145)
      (tinywl:begin-interactive tinywl surface :resize)
      (let ((grabbed (cf:compositor-grab tinywl)))
        (ok (typep grabbed 'grab:resize-grab) "a resize grab starts")
        (ok (= (logior grab:+edge-right+ grab:+edge-bottom+)
               (grab:resize-grab-edges grabbed))
            "from the corner the pointer is in"))
      (cf:inject-pointer-motion tinywl 235 175)
      (let ((grabbed (cf:compositor-grab tinywl)))
        (ok (= 240 (grab:resize-grab-requested-width grabbed))
            "the requested width is the window's plus the drag's")
        (ok (= 180 (grab:resize-grab-requested-height grabbed))
            "and so is the height"))
      (ok (= 200 (scene:node-width node))
          "the node is not resized by the grab: only the client can be"))))

;;; ---------------------------------------------------------------------------
;;; What a press means
;;; ---------------------------------------------------------------------------

(deftest alt-left-drags-and-alt-right-resizes
  (with-tinywl (tinywl)
    (let ((surface (fake-window tinywl)))
      (cf:inject-pointer-motion tinywl 100 75)
      (cf:inject-key tinywl "Alt_L" :pressed)
      (cf:inject-pointer-button tinywl :left :pressed)
      (ok (typep (cf:compositor-grab tinywl) 'grab:move-grab)
          "alt+left starts a move")
      (cf:inject-pointer-button tinywl :left :released)
      (ok (null (cf:compositor-grab tinywl)) "and the release ends it")

      (cf:inject-pointer-motion tinywl 195 145)
      (cf:inject-pointer-button tinywl :right :pressed)
      (let ((grabbed (cf:compositor-grab tinywl)))
        (ok (typep grabbed 'grab:resize-grab) "alt+right starts a resize")
        (ok (= (logior grab:+edge-right+ grab:+edge-bottom+)
               (grab:resize-grab-edges grabbed))
            "from the corner the pointer is in"))
      (cf:inject-pointer-button tinywl :right :released)
      (ok (null (cf:compositor-grab tinywl)) "and that release ends it")
      (cf:inject-key tinywl "Alt_L" :released)
      (ok surface "the window is still there"))))

(deftest a-press-without-alt-does-not-start-a-drag
  (with-tinywl (tinywl)
    (fake-window tinywl)
    (cf:inject-pointer-motion tinywl 100 75)
    (cf:inject-pointer-button tinywl :left :pressed)
    (ok (null (cf:compositor-grab tinywl))
        "a plain click is the client's, not a drag")
    (cf:inject-pointer-button tinywl :left :released)))

(deftest alt-on-the-bare-output-is-not-a-drag
  (with-tinywl (tinywl)
    (cf:inject-pointer-motion tinywl 400 400)
    (cf:inject-key tinywl "Alt_L" :pressed)
    (cf:inject-pointer-button tinywl :left :pressed)
    (ok (null (cf:compositor-grab tinywl))
        "there is nothing under the pointer to move")
    (cf:inject-pointer-button tinywl :left :released)
    (cf:inject-key tinywl "Alt_L" :released)))

;;; ---------------------------------------------------------------------------
;;; Keybindings
;;; ---------------------------------------------------------------------------

(deftest tinywl-installs-its-own-bindings
  ;; The framework's headless compositor installs Alt+Esc, Alt+Tab and Alt+F1 as
  ;; defaults.  A compositor whose behaviour cannot be read off its own source is one
  ;; whose bindings are somebody else's, so INSTALL-KEYBINDINGS replaces the table.
  (with-tinywl (tinywl)
    (let* ((table (cf:compositor-keybindings tinywl))
           (bindings (kb:keybinding-table-bindings table)))
      (ok (= 6 (length bindings)) "exactly six bindings")
      (ok (equal '("cycle windows" "quit" "screenshot" "switcher" "switcher backwards"
                   "terminal")
                 (sort (mapcar #'kb:keybinding-description bindings) #'string<))
          "with tinywl's descriptions")
      ;; Five on Alt; the screenshot is the bare Print key, because it is not a window
      ;; operation and a modifier would make it hard to reach in the middle of looking
      ;; at one -- and because no client wants Print.
      (let ((on-alt (remove-if-not
                     (lambda (binding)
                       (= input:+modifier-mod1+
                          (logand input:+modifier-mod1+
                                  (kb:keybinding-modifiers binding))))
                     bindings)))
        (ok (= 5 (length on-alt)) "five of them on Alt")
        (ok (equal "screenshot"
                   (kb:keybinding-description
                    (find-if-not
                     (lambda (binding)
                       (= input:+modifier-mod1+
                          (logand input:+modifier-mod1+
                                  (kb:keybinding-modifiers binding))))
                     bindings)))
            "and the sixth is the screenshot, unmodified"))
      (ok (= 0 (tinywl:close-toplevels tinywl))
          "and closing a session with no windows asks nobody"))))

(deftest print-writes-the-frame-to-a-png
  ;; A screenshot with no screencopy protocol and no IPC: the binding asks the
  ;; compositor for the target it last drew into and writes it, which is what makes a
  ;; pixel comparison with another compositor possible at all.
  (with-tinywl (tinywl :width 40 :height 30)
    (let ((directory (make-test-directory)))
      (unwind-protect
           (progn
             (scene:scene-add-node (cf:compositor-scene tinywl)
                                   (scene:make-rect-node 10 10 #xFF00FF00) :x 5 :y 5)
             (setf (cf:compositor-cursor-visible-p tinywl) nil)
             (cf:render-frame tinywl)
             (let* ((tinywl::*screenshot-directory* (pathname directory))
                    (path (tinywl:write-screenshot tinywl)))
               (ok (and path (probe-file path) t)
                   (format nil "the frame was written to ~A" path))
               (ok (and path (search "screenshot-" (file-namestring path)))
                   "under a name that says what it is and when it was taken")
               (when (and path (probe-file path))
                 (with-open-file (stream path :element-type '(unsigned-byte 8))
                   (let ((head (make-array 8 :element-type '(unsigned-byte 8))))
                     (read-sequence head stream)
                     (ok (equalp #(137 80 78 71 13 10 26 10) head)
                         "and it is a PNG, not our bytes under a .png name"))))
               ;; The frame is there before the picture: a screenshot of nothing would
               ;; be a file that exists and lies.
               (ok (= (length (cf:frame-octets tinywl)) (* 40 30 4))
                   "the target it read is the output's size")))
        (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t))))))

(deftest alt-escape-stops-the-compositor
  (with-tinywl (tinywl)
    (let ((reactor (srv:display-reactor (cf:compositor-display tinywl))))
      (cf:inject-key tinywl "Alt_L" :pressed)
      (cf:inject-key tinywl "Escape" :pressed)
      (ok (wayland.reactor:stopped-p reactor) "alt+Esc asks the loop to stop")
      ;; The release is swallowed too: the client never saw the press.
      (cf:inject-key tinywl "Escape" :released)
      (cf:inject-key tinywl "Alt_L" :released)
      (ok (null (cf:compositor-consumed-keys tinywl))
          "nothing is left marked as consumed"))))

;;; ---------------------------------------------------------------------------
;;; Resizing the output
;;; ---------------------------------------------------------------------------

(deftest resizing-an-output-resizes-the-scene-and-the-target
  ;; The nested backend follows a parent's configure by calling this: the output, the
  ;; scene that hit-tests in its space, and the memory target all change size
  ;; together, because a target that did not would be written past its end.
  (with-tinywl (tinywl :width 100 :height 80)
    (let ((before (cf.backend.headless:compositor-target tinywl)))
      (cf:resize-compositor tinywl 200 120)
      (ok (= 200 (cf:compositor-width tinywl)) "the output reports its new width")
      (ok (= 120 (cf:compositor-height tinywl)) "and height")
      (ok (= 200 (scene:scene-width (cf:compositor-scene tinywl)))
          "the scene is sized with it, so hit testing stays in bounds")
      (ok (not (eq before (cf.backend.headless:compositor-target tinywl)))
          "the target was replaced, not resized in place")
      (cf:render-frame tinywl)
      (ok (= *background* (cf:frame-pixel tinywl 199 119))
          "a pixel only the new target has is readable"))))

(deftest a-scaled-session-draws-at-the-outputs-density
  ;; --scale N is how a session renders for a HiDPI output: the layout size the
  ;; session was asked for does not change, the target is N times as many pixels,
  ;; and a window's pixels land N pixels per layout pixel.  A tinywl session is where
  ;; the number is *reached*: the flag goes in at the command line, through START, to
  ;; the compositor and the scene, and this is the arithmetic at the end.
  (with-tinywl (tinywl :width 100 :height 80 :scale 2)
    (ok (= 2 (cf:compositor-scale tinywl)) "the output is at scale 2")
    (ok (= 100 (cf:compositor-width tinywl)) "its layout width is unchanged")
    (ok (= 200 (cf:compositor-device-width tinywl)) "its target is twice as wide")
    (ok (= 2 (scene:scene-scale (cf:compositor-scene tinywl)))
        "and the scene converts with the same number")
    ;; A rectangle is enough to show where layout becomes device pixels: a window
    ;; needs a real shm buffer, and that is the render gate's business.
    (scene:scene-add-node (cf:compositor-scene tinywl)
                          (scene:make-rect-node 40 30 #xFF00FF00) :x 10 :y 10)
    (setf (cf:compositor-cursor-visible-p tinywl) nil)
    (cf:render-frame tinywl)
    (ok (= #xFF00FF00 (cf:frame-pixel-device tinywl 20 20))
        "the rectangle starts at device (20,20), which is layout (10,10)")
    (ok (= *background* (cf:frame-pixel-device tinywl 19 19))
        "and not one device pixel earlier")))

;;; ---------------------------------------------------------------------------
;;; Finding the parent
;;; ---------------------------------------------------------------------------

(deftest a-bare-parent-name-is-resolved-against-the-runtime-directory
  ;; WAYLAND_DISPLAY holds a *name*, and our display's socket lives in
  ;; XDG_RUNTIME_DIR.  Taking the name literally made a nested session try to
  ;; connect to a file in the current directory -- and the parity gate never saw it,
  ;; because it always passed an absolute path (the parent was in the same image).
  (let ((runtime (uiop:getenv "XDG_RUNTIME_DIR")))
    (ok (equal (format nil "~A/wayland-0" (string-right-trim "/" runtime))
               (tinywl:parent-socket-path "wayland-0"))
        "a name resolves to a path in XDG_RUNTIME_DIR")
    (ok (equal "/tmp/somewhere/wayland-7"
               (tinywl:parent-socket-path "/tmp/somewhere/wayland-7"))
        "an absolute path is already a path")
    (ok (null (tinywl:parent-socket-path nil))
        "and no name at all is NIL, which START reports as a missing parent")))

;;; ---------------------------------------------------------------------------
;;; The class seam
;;; ---------------------------------------------------------------------------

(deftest a-compositor-can-supply-its-own-class
  ;; The framework's one-line seam: MAKE-HEADLESS-COMPOSITOR builds whatever class
  ;; it is given, which is how a compositor's methods get to see its events.
  (with-tinywl (tinywl)
    (ok (typep tinywl 'tinywl:tinywl-compositor)
        "MAKE-TINYWL returns the subclass")
    (ok (typep tinywl 'cf:headless-compositor)
        "which is a headless compositor")
    (let* ((directory (make-test-directory))
           (seam (cf:make-headless-compositor
                 :width 8 :height 8
                 :display-name "tinywl-seam-0"
                 :runtime-dir directory
                 :compositor-class 'tinywl:tinywl-compositor)))
      (unwind-protect
           (ok (typep seam 'tinywl:tinywl-compositor)
               "and the class is what MAKE-HEADLESS-COMPOSITOR was asked for")
        (srv:close-display (cf:compositor-display seam))
        (ignore-errors (uiop:delete-directory-tree (pathname directory)
                                                   :validate t))))))

;;; ---------------------------------------------------------------------------
;;; The command line that asks for a VT session
;;; ---------------------------------------------------------------------------

(deftest the-command-line-can-ask-for-a-vt
  ;; --drm is the mode; the card and the connector are names, because taking a
  ;; particular screen is a person's decision and not the default.
  (let ((options (tinywl::parse-arguments
                  '("--drm" "--card" "/dev/dri/card9" "--connector" "Virtual-1"))))
    (ok (eq :drm (getf options :mode)) "the mode is the VT")
    (ok (string= "/dev/dri/card9" (getf options :card)) "with the card that was named")
    (ok (string= "Virtual-1" (getf options :connector)) "and the connector that was named"))
  (let ((options (tinywl::parse-arguments '("--drm"))))
    (ok (eq :drm (getf options :mode)) "a VT session with nothing else named")
    (ok (null (getf options :card)) "leaves the card to START's default")
    (ok (null (getf options :connector)) "and the connector to the card's first connected one"))
  (ok (signals (tinywl::parse-arguments '("--drm" "--card")) 'error)
      "a card option with no value is an error a person can read")
  ;; --launch takes the rest of the command line: given one word only,
  ;; "weston-simple-egl -f" reaches exec(2) as a single file name.
  (let ((options (tinywl::parse-arguments
                  '("--drm" "--launch" "weston-simple-egl" "-f" "--stats" "5"))))
    (ok (equal '("weston-simple-egl" "-f" "--stats" "5") (getf options :launch))
        "the client's own arguments belong to the client, even ones that look like ours")
    (ok (null (getf options :stats-interval))
        "and are not parsed as ours"))
  (ok (signals (tinywl::parse-arguments '("--drm" "--launch")) 'error)
      "a launch with nothing to launch is an error a person can read")
  ;; --stats is the soak's clock: a command line, because an environment variable is
  ;; easily forgotten in a 30-minute run.
  (let ((options (tinywl::parse-arguments '("--drm" "--stats" "60"))))
    (ok (= 60 (getf options :stats-interval)) "a soak can ask for a line a minute"))
  (ok (signals (tinywl::parse-arguments '("--stats" "soon")) 'error)
      "and a statistics interval that is not a number is an error"))

;;; ---------------------------------------------------------------------------
;;; The keys the kernel cannot see (a VT session)
;;; ---------------------------------------------------------------------------

(defclass recording-seat (cf.session:session)
  ((switches :initform '() :accessor seat-switches))
  (:documentation "A session whose provider records the VT it was asked for."))

(defmethod cf.session:%switch-session ((seat recording-seat) vt)
  (push vt (seat-switches seat))
  t)

(deftest a-vt-session-binds-ctrl-alt-f1-to-a-switch
  ;; libinput grabs the keyboard, so the kernel's console handler never sees
  ;; Ctrl+Alt+F1 and, seeing nothing, never switches: the compositor has to ask.  One
  ;; binding per VT, and each one asks for *its own* VT -- twelve closures over one
  ;; LOOP variable would all ask for the last.
  (with-tinywl (tinywl)
    (let ((recording (make-instance 'recording-seat :id 1 :name "seat0")))
      (tinywl:install-vt-bindings tinywl recording)
      (loop for vt from 1 to 12
            for binding = (kb:binding-for (cf:compositor-keybindings tinywl)
                                          (format nil "F~D" vt)
                                          (logior input:+modifier-control+
                                                  input:+modifier-mod1+))
            do (ok (not (null binding))
                   (format nil "Ctrl+Alt+F~D is bound: the switch is asked for, not promised" vt)))
      (labels ((fire (vt)
                 (let ((binding (kb:binding-for (cf:compositor-keybindings tinywl)
                                                (format nil "F~D" vt)
                                                (logior input:+modifier-control+
                                                        input:+modifier-mod1+))))
                   (funcall (kb:keybinding-function binding)))))
        ;; A seat that records instead of switching: libseat's own switch_session
        ;; asserts on a seat that was never opened, and an assertion in C takes the
        ;; image with it (which is why SWITCH-SESSION-TO refuses first).
        (ok (equal '(12 1)
                   (progn (fire 1) (fire 12) (seat-switches recording)))
            "each binding asks for its own VT, not the last one the loop saw")))))

;;; ---------------------------------------------------------------------------
;;; Numbers for a soak
;;; ---------------------------------------------------------------------------

(deftest a-stats-line-is-one-line-of-numbers
  (let ((line (tinywl::format-stats :uptime 60 :rss 12345 :fds 40 :frames 700
                                    :partial 690 :callbacks 1400
                                    :flips 700 :sequence 700
                                    :hotplugs 1 :resumes 2 :switches 1 :lost 0
                                    :seatclosed 1 :cursor-errors 0 :cursor-moves 700
                                    :cursor-buffers 2 :cursor-wait 16.6 :cycle-max 43.2
                                    :seat-max 0.4 :hotplug-max 1.2 :display-max 41.9
                                    :seat 19 :input 18
                                    :consed 4096 :gc 3.25)))
    (ok (search "uptime=60s" line) "uptime in seconds")
    (ok (search "rss=12345kB" line) "RSS in kilobytes")
    (ok (search "fds=40" line) "the descriptor count")
    (ok (search "frames=700 partial=690 cb=1400" line)
        "frames, how many were partial, and how many callbacks went out (D91)")
    (ok (search "flips=700" line) "flips, when there is a VT output")
    (ok (search "cables=1 resumes=2" line) "and the two counters a soak watches")
    (ok (search "switches=1 lost=0" line)
        "a screen the seat took back, and not one frame lost doing it (D84)")
    (ok (search "seatclosed=1" line)
        "and the teardown that found its descriptor already closed, counted (D90)")
    (ok (search "cursorerr=0" line)
        "and the cursor-plane refusals, zero when the plane accepted every commit (D102)")
    (ok (search "cursorplane=700" line)
        "with the plane's own moves beside them, because a painted pointer also answers cursorerr=0 (D113)")
    (ok (search "cursorbuf=2" line)
        "and the pictures the plane's buffer was replaced for, so right-sizing is measured (D127)")
    (ok (search "cursorwait=16.6ms" line)
        "and the slowest cursor commit, because its cost is the pointer's cadence (D128)")
    (ok (search "cyclemax=43.2ms" line)
        "and the slowest cycle, which is the latency everything on the loop shares (D130)")
    (ok (search "seatmax=0.4ms hotmax=1.2ms dispmax=41.9ms" line)
        "split into the parts, because one slow part is the answer cyclemax only asks for")
    (ok (search "seat=19 input=18" line)
        "and the descriptors split by owner, because FDS alone cannot say who leaked (D86)")
    (ok (and (search "consed=4096MB" line) (search "gctime=" line))
        "allocation and collector time, so RSS can be told apart from a leak"))
  (let ((line (tinywl::format-stats :uptime 5 :rss 1 :fds 2 :frames 3 :partial 0
                                    :switches 2 :lost 5)))
    (ok (search "switches=2 lost=5 seatclosed=0" line)
        "a run the seat interrupted says so too, with a zero when no teardown saw a closed descriptor")
    (ok (not (search "flips" line))
        "no VT output means no flip count, rather than a zero that reads like a stop")
    (ok (not (search "cb=" line))
        "and no callback count either, rather than a zero nobody measured")))

(deftest the-soak-numbers-are-readable-from-proc
  (ok (plusp (tinywl::self-rss-kb)) "RSS is a positive number of kilobytes")
  (ok (plusp (tinywl::self-fd-count)) "and there is at least one descriptor open"))

(deftest a-stats-deadline-advances-once-per-interval
  (with-tinywl (tinywl)
    (let ((session (make-instance 'tinywl::session
                                  :mode :headless :compositor tinywl
                                  :stats-interval 60
                                  :started-at (get-internal-real-time))))
      (ok (zerop (tinywl::session-next-stats session)) "nothing written yet")
      (tinywl::pump-stats session)
      (ok (plusp (tinywl::session-next-stats session)) "the first call writes and arms the clock")
      (let ((deadline (tinywl::session-next-stats session)))
        (tinywl::pump-stats session)
        (ok (= deadline (tinywl::session-next-stats session))
            "a second call inside the interval writes nothing")))))

(deftest a-compositor-publishes-the-globals-a-gtk-client-binds
  ;; GDK postpones its wl_seat bind until it has seen wl_compositor *and*
  ;; wl_data_device_manager (gdkdisplay-wayland.c), so a compositor without the data
  ;; device manager gives every GTK client a window and no keyboard at all.  Emacs
  ;; binds four globals and never the seat when the manager is absent.
  (with-tinywl (tinywl)
    (let ((names (mapcar #'srv:global-interface
                         (srv:display-globals (cf:compositor-display tinywl)))))
      (ok (member "wl_compositor" names :test #'string=))
      (ok (member "wl_seat" names :test #'string=))
      (ok (member "wl_data_device_manager" names :test #'string=)
          (format nil "the data device manager is published beside the seat (~S)"
                  names)))))

;;; ---------------------------------------------------------------------------
;;; The frame log (TINYWL_FRAME_LOG)
;;; ---------------------------------------------------------------------------
;;
;; The log is read from a console the agent cannot sit at, so the wiring between the
;; variable and the stream has to be provable from here: a typo in that path would be
;; discovered as an empty file after a trip to the VT, which is the most expensive
;; possible way to find it.

(defmacro with-frame-log-variable ((value) &body body)
  "Run BODY with TINYWL_FRAME_LOG set to VALUE, then restore the previous value.

VALUE is \"1\" for the error stream or a path name string; NIL unsets the variable."
  (let ((previous (gensym "PREVIOUS")))
    `(let ((,previous (uiop:getenv "TINYWL_FRAME_LOG")))
       (unwind-protect
            (progn
              #+sbcl (if ,value
                         (sb-posix:setenv "TINYWL_FRAME_LOG" ,value 1)
                         (sb-posix:unsetenv "TINYWL_FRAME_LOG"))
              #-sbcl (if ,value
                         (setf (uiop:getenv "TINYWL_FRAME_LOG") ,value)
                         (setf (uiop:getenv "TINYWL_FRAME_LOG") nil))
              ,@body)
         #+sbcl (if ,previous
                    (sb-posix:setenv "TINYWL_FRAME_LOG" ,previous 1)
                    (sb-posix:unsetenv "TINYWL_FRAME_LOG"))
         #-sbcl (setf (uiop:getenv "TINYWL_FRAME_LOG") ,previous)))))

(deftest no-frame-log-variable-means-no-log
  (with-frame-log-variable (nil)
    (ok (null (tinywl:frame-log-stream-from-environment))
        "the default is a quiet run, not a file somewhere")))

(deftest frame-log-1-is-the-error-stream
  (with-frame-log-variable ("1")
    (ok (eq *error-output* (tinywl:frame-log-stream-from-environment))
        "1 means the stream a redirected run already writes to")))

(deftest frame-log-a-path-is-a-file-that-says-what-was-written
  (let ((path (format nil "/tmp/cl-wayland-frame-log-test-~D.log" (get-universal-time))))
    (unwind-protect
         (with-frame-log-variable (path)
           (let ((stream (tinywl:frame-log-stream-from-environment)))
             (unwind-protect
                  (progn
                    (ok stream "a path gives a stream")
                    (write-line "vt-frame f=1 flip=none" stream)
                    (finish-output stream))
               (close stream)))
           (ok (uiop:file-exists-p path) "and the file it names exists")
           (let ((first-line (with-open-file (in path :direction :input)
                               (read-line in nil nil))))
             (ok (equal "vt-frame f=1 flip=none" first-line)
                 (format nil "with the line in it: ~S" first-line))))
      (ignore-errors (delete-file path)))))

(deftest closing-a-session-frame-log-leaves-the-error-stream-open
  (with-frame-log-variable ("1")
    (let ((session (make-instance 'tinywl::session
                                  :mode :drm
                                  :compositor nil
                                  :frame-log (tinywl:frame-log-stream-from-environment))))
      (tinywl:close-frame-log session)
      (ok (open-stream-p *error-output*)
          "the error stream belongs to the process, not to the session"))))

;;; ---------------------------------------------------------------------------
;;; What a launched client is told
;;; ---------------------------------------------------------------------------
;;
;; A socket name is a name *inside a directory*, and this compositor can be asked for
;; a private directory (--runtime-dir: the tests, the probes, a nested session).  A
;; child handed the session's XDG_RUNTIME_DIR looks for our socket where it is not and
;; answers `cannot open display', which reads like a broken client rather than a broken
;; launcher; it is pinned here.

(deftest a-launched-client-is-told-our-socket-and-our-runtime-directory
  (let* ((directory (make-test-directory))
         (result (format nil "~A/child-env.txt" directory)))
    (unwind-protect
         (let ((session (tinywl:start :mode :headless :width 200 :height 150
                                      :display-name "launch-env-0"
                                      :runtime-dir directory
                                      :launch (list "/bin/sh" "-c"
                                                    (format nil
                                                            "printf '%s|%s' \"$WAYLAND_DISPLAY\" \"$XDG_RUNTIME_DIR\" > ~A"
                                                            result)))))
           (unwind-protect
                (progn
                  ;; The child writes the file and exits; the file is the evidence.
                  (loop repeat 200
                        until (uiop:file-exists-p result)
                        do (tinywl:advance session :timeout 0.01))
                  (ok (uiop:file-exists-p result) "the client was started")
                  (let ((seen (and (uiop:file-exists-p result)
                                   (string-trim '(#\Newline #\Space)
                                                (uiop:read-file-string result)))))
                    (ok (equal "launch-env-0" (first (uiop:split-string seen :separator "|")))
                        (format nil "it was told our socket name (~S)" seen))
                    (ok (equal (string-right-trim "/" (namestring (pathname directory)))
                               (string-right-trim "/" (second (uiop:split-string seen :separator "|"))))
                        (format nil "and our own runtime directory (~S)" seen))))
             (tinywl:stop session)))
      (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))))

;;; ---------------------------------------------------------------------------
;;; A hardware run can photograph itself
;;; ---------------------------------------------------------------------------
;;
;; A VT has no X and no other compositor, so what is actually on the glass cannot
;; otherwise be recorded.  TINYWL_SCREENSHOT names a path and the session writes one
;; PNG once its frame count passes TINYWL_SCREENSHOT_FRAME.

;; VALUE is a path name string, or NIL to leave the variable empty, which is how an
;; unset variable reads to the session.
(defmacro with-screenshot-variable ((value) &body body)
  `(let ((old (uiop:getenv "TINYWL_SCREENSHOT")))
     (setf (uiop:getenv "TINYWL_SCREENSHOT") (or ,value ""))
     (unwind-protect (locally ,@body)
       (setf (uiop:getenv "TINYWL_SCREENSHOT") (or old "")))))

(deftest no-screenshot-variable-means-no-photograph
  (with-screenshot-variable (nil)
    (ok (null (tinywl::screenshot-path-from-environment)))
    (ok (= 60 (tinywl::screenshot-frame-from-environment))
        "and the frame to take is a second in at 60 Hz")))

(deftest a-screenshot-variable-names-a-file-and-a-frame
  (with-screenshot-variable ("/tmp/tinywl-shot.png")
    (ok (string= "/tmp/tinywl-shot.png" (tinywl::screenshot-path-from-environment)))))

(deftest a-headless-session-photographs-itself-once
  (with-tinywl (tinywl)
    (let* ((path (format nil "/tmp/cl-wayland-shot-test-~D.png" (get-universal-time)))
           (session (make-instance 'tinywl::session
                                   :mode :headless :compositor tinywl
                                   :screenshot path :screenshot-frame 1
                                   :started-at (get-internal-real-time))))
      (unwind-protect
           (progn
             (cf:render-frame tinywl)
             (tinywl::take-screenshot session)
             (ok (probe-file path) "the frame is on disk")
             (ok (plusp (with-open-file (stream path :element-type '(unsigned-byte 8))
                          (file-length stream)))
                 "and it is not empty")
             (let ((written (file-write-date path)))
               (cf:render-frame tinywl)
               (tinywl::take-screenshot session)
               (ok (= written (file-write-date path))
                   "a second cycle does not write a second photograph")))
        (ignore-errors (delete-file path))))))

;;; ---------------------------------------------------------------------------
;;; What the session can be handed
;;; ---------------------------------------------------------------------------
;;
;; A dma-buf global is only offered when the renderer can import, and a Vulkan client
;; has no way to present on a Wayland surface without one.  Measured on card1:
;; `tinywl --drm` (pixman) plus `weston-simple-vulkan -f` printed "Vulkan not supported
;; on given Wayland surface" and asserted about zero surface formats, and the run's log
;; said nothing about the renderer that withheld the dma-buf.  MAIN prints this reading
;; before a client can hit it.

(deftest a-pixman-session-says-it-offers-no-dmabuf
  (with-tinywl (tinywl)
    (ok (null (tinywl:session-dmabuf-version tinywl))
        "a pixman session offers no zwp_linux_dmabuf_v1, and a caller can say so")))

(deftest the-startup-line-says-what-draws-and-what-can-be-measured
  ;; A run must be able to say which renderer it has, what a client may hand it, and
  ;; whether the frame log will ever carry a `gpu=' -- a driver with no timer query is
  ;; not a slow card, and it must not read like one.
  (let ((pixman (tinywl:format-renderer-line nil nil)))
    (ok (search "drawing with pixman" pixman) (format nil "the renderer is named: ~A" pixman))
    (ok (search "is not offered" pixman) "a pixman session offers no dma-buf")
    (ok (search "the card's frame time is not measured" pixman)
        "and says the card's time is not measured, rather than printing nothing"))
  (let ((v3 (tinywl:format-renderer-line nil 3)))
    (ok (search "at version 3" v3) "a session with a device says which version it offers"))
  (handler-case
      (let ((gl (cf.render.gles2:make-gles2-renderer)))
        (unwind-protect
             (let ((line (tinywl:format-renderer-line gl 5)))
               (ok (search "drawing with gles2" line) (format nil "the GPU is named: ~A" line))
               (ok (search "at version 5" line) "and the version it offers")
               (ok (if (cf.render:gpu-timing-available-p gl)
                       (search "the card's frame time is measured" line)
                       (search "the card's frame time is not measured" line))
                   "and whether this driver can be asked what the card spent"))
          (cf.render.gles2:close-gles2-renderer gl)))
    (cf.render.gles2:gles2-error ()
      (ok t "no GPU on this machine, so the GL half of this test is skipped"))))

(deftest a-launch-log-names-the-arguments
  ;; A card run cannot be read without this: the client was windowed and its buffer had
  ;; alpha, and the log said only `started "weston-simple-vulkan"'.
  (ok (string= "weston-simple-vulkan -f -o"
               (tinywl:command-line-string '("weston-simple-vulkan" "-f" "-o"))))
  (ok (string= "weston-terminal" (tinywl:command-line-string '("weston-terminal")))))
