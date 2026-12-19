;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; rattoon's model: layout arithmetic, workspaces, and where a window lands.
;;;;
;;;; The geometry is checked on numbers, because a wrong ratio or a missing gap is
;;;; arithmetic and not a picture.  Placement is checked on a headless compositor
;;;; with faked toplevels: the scene node's position is the compositor's answer, and
;;;; a recording toplevel is the client's view of the configure it was sent.  The
;;;; case of two clients -- typing in one window while another is visible -- needs
;;;; real clients and belongs to a gate.

(in-package #:cl-user)

(defpackage #:wayland.test.rattoon
  (:use #:cl #:rove)
  (:import-from #:wayland.protocol #:resolve-interface)
  (:local-nicknames (#:srv #:wayland.server)
                    (#:cf #:cf)
                    (#:input #:cf.input)
                    (#:scene #:cf.scene)
                    (#:text #:cf.text)
                    (#:xdg #:xdg-shell)
                    (#:ffi #:wayland.ffi))
  (:documentation "Tests for rattoon: layouts, workspaces and placement."))

(in-package #:wayland.test.rattoon)

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;; ---------------------------------------------------------------------------

(defvar *directory-counter* 0)

(defun make-test-directory ()
  (let ((path (format nil "/tmp/cl-wayland-rattoon-test-~D-~D/"
                      (get-universal-time) (incf *directory-counter*))))
    (ensure-directories-exist path)
    (wayland.ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

(defmacro with-rattoon ((compositor &key (width 1000) (height 600)
                                      (workspace-count 3) grouping lifecycle minimum)
                        &body body)
  "A headless rattoon session on a private socket, with a quiet server.

The state file is off, so a test never writes to the person's own state, and no
configuration file is read.  COMPOSITOR is bound to the session's compositor, which
is what BODY exercises; stopping the session and removing the directory are the
macro's business.  WIDTH and HEIGHT are the output's size, WORKSPACE-COUNT the
groups the region starts with, GROUPING its grouping model, LIFECYCLE its group
lifecycle, and MINIMUM the groups it keeps.  Shaped text is off for the whole body,
so a title is drawn in the 5x7 bitmap font and a pixel assertion does not depend on
the fonts installed on the machine running the tests; the shaped path has its own
tests."
  (let ((directory (gensym "DIRECTORY"))
        (session (gensym "SESSION")))
    `(let ((,directory (make-test-directory))
           (srv:*log-level* :warn)
           (text:*pango-enabled* nil))
       (unwind-protect
            (let* ((,session (rattoon:start
                              :mode :headless
                              :width ,width :height ,height
                              :workspace-count ,workspace-count
                              :grouping (or ,grouping :desktops)
                              :lifecycle (or ,lifecycle :fixed)
                              :minimum (or ,minimum 1)
                              :display-name "rattoon-test-0"
                              :runtime-dir ,directory
                              :state-file nil
                              :config-path nil))
                   (,compositor (rattoon:session-compositor ,session)))
              (unwind-protect (locally ,@body)
                (rattoon:stop ,session)))
         (ignore-errors (uiop:delete-directory-tree (pathname ,directory)
                                                    :validate t))))))

(defclass recording-toplevel (srv:xdg-toplevel)
  ((configures :initform nil :accessor recording-toplevel-configures)
   (closed :initform nil :accessor recording-toplevel-closed))
  (:documentation "An xdg_toplevel that keeps its configures, newest first, and its close."))

(defclass recording-shell (srv:xdg-surface)
  ((configures :initform nil :accessor recording-shell-configures))
  (:documentation "An xdg_surface that keeps the serials it was configured with."))

(defmethod xdg:xdg-toplevel.configure ((toplevel recording-toplevel)
                                       width height states)
  (push (list width height states) (recording-toplevel-configures toplevel)))

(defmethod xdg:xdg-toplevel.close ((toplevel recording-toplevel))
  "Record the close request instead of writing to a socket no client is reading."
  (setf (recording-toplevel-closed toplevel) t))

(defmethod xdg:xdg-surface.configure ((shell recording-shell) serial)
  (push serial (recording-shell-configures shell)))

(defun configure-shapes (toplevel)
  "The configures TOPLEVEL recorded, newest first.

Each is (WIDTH HEIGHT STATES), with STATES expanded from the four-byte words the
protocol carries."
  (loop for (width height states) in (recording-toplevel-configures toplevel)
        collect (list width height
                      (loop for i from 0 below (length states) by 4
                            collect (+ (aref states i)
                                       (ash (aref states (+ i 1)) 8)
                                       (ash (aref states (+ i 2)) 16)
                                       (ash (aref states (+ i 3)) 24))))))

(defun make-mapped-buffer (width height)
  "A wl_shm buffer whose pool is mapped, so a frame can be drawn from it.

WIDTH and HEIGHT are the buffer's size in pixels, with a stride of four bytes per
pixel.  The pixels are zeroes: the compositor only has to composite them, and a test
that reads them back is the renderer's, not this file's."
  (let* ((stride (* 4 width))
         (size (* stride height))
         (fd (ffi:memfd-create "cl-wayland-rattoon-test")))
    (ffi:set-file-size fd size)
    (let* ((mapping (ffi:map-file fd size
                                  :protection (logior ffi:+prot-read+
                                                      ffi:+prot-write+)))
           (pool (make-instance 'srv:shm-pool :client nil :id 20 :interface nil
                                             :version 1 :fd fd :size size))
           (buffer (make-instance 'srv:shm-buffer :pool pool :offset 0
                                                  :width width :height height
                                                  :stride stride :format 0)))
      (setf (srv:shm-pool-mapping pool) mapping
            (srv::shm-pool-mapping-length pool) size)
      buffer)))

(defun fake-window (compositor &key (width 200) (height 150) app-id title)
  "A mapped toplevel given to COMPOSITOR's placement policy.

Returns (values surface node toplevel shell).  The surface carries a buffer of WIDTH
by HEIGHT, an xdg_surface and a toplevel, and the recording classes are what a client
would have read.  APP-ID and TITLE are what the client says it is and calls itself,
which is what a window rule matches.  The surface's owner points back at COMPOSITOR,
which is the link WL_COMPOSITOR.CREATE_SURFACE makes in a real session."
  (let* ((display (cf:compositor-display compositor))
         (client (make-instance 'srv:client :id 99 :display display :fd -1))
         (surface (make-instance 'cf:cf-surface
                                 :client client :id 9 :interface nil :version 1))
         (buffer (make-mapped-buffer width height))
         (owner (make-instance 'cf.backend.headless:cf-compositor
                               :client client :id 3 :interface nil :version 3
                               :surface-class 'cf.backend.headless:cf-surface
                               :headless compositor))
         (shell (make-instance 'recording-shell
                               :client client :id 11 :interface nil :version 1))
         (toplevel (make-instance 'recording-toplevel
                                  :client client :id 12 :interface nil :version 1)))
    (setf (srv:surface-owner surface) owner
          (srv:surface-current-buffer surface) buffer
          (srv:surface-mapped-p surface) t
          ;; A window that is mapped has been on the screen: PRUNE-WORKSPACES keeps a
          ;; window that has never mapped, because that is a window placed before it
          ;; draws (D246), and the two facts are different.
          (cf:surface-ever-mapped-p surface) t
          (srv:xdg-surface-surface shell) surface
          (srv:surface-shell-surface surface) shell
          (srv:xdg-surface-role-name shell) :toplevel
          (srv:xdg-surface-role shell) toplevel
          (srv:xdg-toplevel-shell-surface toplevel) shell
          (srv:xdg-toplevel-app-id toplevel) app-id
          (srv:xdg-toplevel-title toplevel) title)
    (let ((node (cf:on-new-toplevel compositor surface)))
      (values surface node toplevel shell))))

(defun pending-window (compositor &key app-id title)
  "A toplevel that has asked for its size and has not committed a buffer.

That is the state a real client is in at its first commit -- the one that means \"tell me
my size\" -- so the surface is unmapped, has no current buffer, and no scene node: the
window exists in the protocol and nowhere else yet.  Returns (values surface shell
toplevel) for a caller that is about to ask INITIAL-TOPLEVEL-SIZE, which is what places
it in the model and tells the client its slot."
  (let* ((display (cf:compositor-display compositor))
         (client (make-instance 'srv:client :id 99 :display display :fd -1))
         (surface (make-instance 'cf:cf-surface
                                 :client client :id 9 :interface nil :version 1))
         (owner (make-instance 'cf.backend.headless:cf-compositor
                               :client client :id 3 :interface nil :version 3
                               :surface-class 'cf.backend.headless:cf-surface
                               :headless compositor))
         (shell (make-instance 'recording-shell
                               :client client :id 11 :interface nil :version 1))
         (toplevel (make-instance 'recording-toplevel
                                  :client client :id 12 :interface nil :version 1)))
    (setf (srv:surface-owner surface) owner
          (srv:surface-mapped-p surface) nil
          (srv:surface-current-buffer surface) nil
          (srv:xdg-surface-surface shell) surface
          (srv:surface-shell-surface surface) shell
          (srv:xdg-surface-role-name shell) :toplevel
          (srv:xdg-surface-role shell) toplevel
          (srv:xdg-toplevel-shell-surface toplevel) shell
          (srv:xdg-toplevel-app-id toplevel) app-id
          (srv:xdg-toplevel-title toplevel) title)
    (values surface shell toplevel)))

(defun run-idles (compositor)
  "Run one cycle of COMPOSITOR with no wait, which is enough for a queued configure
to go out."
  (srv:run-once (cf:compositor-display compositor) :timeout 0))

(defun node-position (surface)
  (multiple-value-list (scene:node-position (cf:surface-scene-node surface))))

;;; ---------------------------------------------------------------------------
;;; Layout arithmetic
;;; ---------------------------------------------------------------------------

(deftest one-window-fills-the-output
  (let ((rectangles (rattoon:layout-rectangles
                     (rattoon:make-master-stack-layout) 1280 800 1)))
    (ok (equal '((0 0 1280 800)) rectangles)
        (format nil "one window is the whole output, got ~S" rectangles))))

(deftest a-master-and-a-stack-share-the-width
  (let ((rectangles (rattoon:layout-rectangles
                     (rattoon:make-master-stack-layout :master-ratio 0.55)
                     1000 600 3)))
    (ok (= 3 (length rectangles)) "three windows get three rectangles")
    (destructuring-bind ((mx my mw mh) (sx sy sw sh) (sx2 sy2 sw2 sh2)) rectangles
      (ok (equal (list 0 0 550 600) (list mx my mw mh))
          (format nil "the master fills the left 55% at full height, got ~S"
                  (list mx my mw mh)))
      (ok (equal (list 550 0 450 300) (list sx sy sw sh))
          (format nil "the first stack window is the top right half, got ~S"
                  (list sx sy sw sh)))
      (ok (equal (list 550 300 450 300) (list sx2 sy2 sw2 sh2))
          (format nil "the second stack window is the bottom right half, got ~S"
                  (list sx2 sy2 sw2 sh2))))))

(deftest a-master-count-two-makes-two-master-tiles
  (let ((rectangles (rattoon:layout-rectangles
                     (rattoon:make-master-stack-layout :master-count 2)
                     1000 600 3)))
    (destructuring-bind ((mx my mw mh) (mx2 my2 mw2 mh2) (sx sy sw sh)) rectangles
      (ok (equal (list 0 0 550 300) (list mx my mw mh))
          (format nil "the first master is the top left tile, got ~S"
                  (list mx my mw mh)))
      (ok (equal (list 0 300 550 300) (list mx2 my2 mw2 mh2))
          (format nil "the second master is below it, got ~S"
                  (list mx2 my2 mw2 mh2)))
      (ok (equal (list 550 0 450 600) (list sx sy sw sh))
          (format nil "the stack is one full-height window, got ~S"
                  (list sx sy sw sh))))))

(deftest a-master-count-beyond-the-windows-uses-what-there-is
  (let ((rectangles (rattoon:layout-rectangles
                     (rattoon:make-master-stack-layout :master-count 5)
                     800 400 2)))
    (ok (= 2 (length rectangles))
        "two windows stay two rectangles however many masters were asked for")
    (ok (equal '(0 0 800 200) (first rectangles))
        "with no stack the masters split the full width, not a fifth of it")))

(deftest gaps-and-margins-are-outside-the-tiles
  (let ((rectangles (rattoon:layout-rectangles
                     (rattoon:make-master-stack-layout :gap 10 :margin 20
                                                       :master-ratio 0.5)
                     100 100 2)))
    (destructuring-bind ((mx my mw mh) (sx sy sw sh)) rectangles
      (ok (equal (list 20 20 25 60) (list mx my mw mh))
          (format nil "the master starts at the margin and ends at the gap, got ~S"
                  (list mx my mw mh)))
      (ok (equal (list 55 20 25 60) (list sx sy sw sh))
          (format nil "the stack starts after the gap and ends at the margin, got ~S"
                  (list sx sy sw sh))))))

(deftest no-windows-no-rectangles
  (ok (null (rattoon:layout-rectangles (rattoon:make-master-stack-layout) 800 600 0))
      "an empty workspace has no slots"))

(deftest a-layout-refuses-parameters-it-cannot-honour
  (ok (signals (rattoon:make-master-stack-layout :master-count 0))
      "a master count of zero is a mistake, not a layout")
  (ok (signals (rattoon:make-master-stack-layout :gap -1))
      "a negative gap is a mistake")
  (ok (signals (rattoon:make-master-stack-layout :margin -1))
      "a negative margin is a mistake"))

;;; ---------------------------------------------------------------------------
;;; Workspaces
;;; ---------------------------------------------------------------------------

(deftest a-workspace-keeps-its-windows-in-layout-order
  (let* ((workspace (rattoon:make-workspace :name "1"))
         (a 'a) (b 'b) (c 'c))
    (rattoon:workspace-add-window workspace a)
    (rattoon:workspace-add-window workspace b)
    (rattoon:workspace-add-window workspace c)
    (ok (equal (list a b c) (rattoon:workspace-windows workspace))
        "windows are appended in the order they arrive")
    (ok (eq c (rattoon:workspace-focused workspace))
        "the newest window is the focused one")
    (rattoon:workspace-add-window workspace a)
    (ok (equal (list a b c) (rattoon:workspace-windows workspace))
        "adding a window twice does not duplicate it")))

(deftest removing-the-focused-window-hands-the-focus-on
  (let* ((workspace (rattoon:make-workspace :name "1"))
         (a 'a) (b 'b) (c 'c))
    (dolist (window (list a b c))
      (rattoon:workspace-add-window workspace window))
    (rattoon:workspace-focus-window workspace b)
    (rattoon:workspace-remove-window workspace b)
    (ok (eq c (rattoon:workspace-focused workspace))
        "the window after the removed one takes the focus")
    (rattoon:workspace-focus-window workspace c)
    (rattoon:workspace-remove-window workspace c)
    (ok (eq a (rattoon:workspace-focused workspace))
        "at the end of the list the focus moves backwards")
    (rattoon:workspace-remove-window workspace a)
    (ok (null (rattoon:workspace-focused workspace))
        "an empty workspace has no focused window")))

(deftest a-window-not-in-the-workspace-cannot-be-focused
  (let ((workspace (rattoon:make-workspace :name "1")))
    (ok (null (rattoon:workspace-focus-window workspace 'stray))
        "focusing a window the layout does not contain is refused")))

(deftest removing-a-window-that-was-never-there-is-nil
  (let ((workspace (rattoon:make-workspace :name "1")))
    (ok (null (rattoon:workspace-remove-window workspace 'stray))
        "removing an absent window reports that it was absent")))

;;; ---------------------------------------------------------------------------
;;; Placement on a compositor
;;; ---------------------------------------------------------------------------

(deftest a-new-window-joins-the-current-workspace
  (with-rattoon (compositor :width 800 :height 600)
    (multiple-value-bind (surface node) (fake-window compositor)
      (declare (ignore node))
      (let ((workspace (rattoon:current-workspace compositor)))
        (ok (equal (list surface) (rattoon:workspace-windows workspace))
            "the mapped window is in workspace 1, where the session started")
        (ok (eq surface (rattoon:workspace-focused workspace))
            "and it has the keyboard")
        (ok (equal '(0 0) (node-position surface))
            "a single window is placed at the output's origin")))))

(deftest a-client-with-client-side-decorations-is-placed-by-its-window-geometry
  ;; A client that draws its own chrome declares the visible window with
  ;; xdg_surface.set_window_geometry and draws a shadow outside it, so its buffer --
  ;; what the scene node draws -- starts before the window.  The slot is where the
  ;; window goes, not where the shadow does: a node placed at the slot must have the
  ;; shadow's offset taken out, or the window is drawn one shadow down and to the right.
  (with-rattoon (compositor :width 800 :height 600)
    (multiple-value-bind (surface node toplevel shell) (fake-window compositor :width 232 :height 249)
      (declare (ignore toplevel))
      (setf (srv:xdg-surface-window-geometry shell) (list 16 25 200 200))
      (rattoon:apply-layout compositor)
      (ok (equal '(-16 -25) (node-position surface))
          "the buffer starts one shadow up and to the left of the window's slot")
      (ok (equal '(0 0)
                 (multiple-value-list
                  (rattoon::client-visible-position surface)))
          "and the window itself is at the tile's origin")
      (ok (equal '(16 25 200 200) (scene:buffer-node-clip node))
          "the shadow outside it is clipped away, so no chrome is painted over"))))

(deftest a-second-window-is-configured-for-its-slot
  (with-rattoon (compositor :width 1000 :height 600)
    (fake-window compositor)
    (multiple-value-bind (surface node toplevel) (fake-window compositor)
      (declare (ignore node))
      (run-idles compositor)
      (ok (equal '(550 0) (node-position surface))
          "the stack window is moved to the right column at once")
      (ok (some (lambda (configure)
                  (and (= 450 (first configure)) (= 600 (second configure))))
                (configure-shapes toplevel))
          (format nil "the client was asked for its slot's size, got ~S"
                  (configure-shapes toplevel))))))

(deftest a-window-is-given-its-slot-before-it-draws
  ;; A client's first commit says "tell me my size".  Answering "you choose" is what made
  ;; a terminal appear at its own 1011x663 for a round trip and then snap to its slot
  ;; (D246): the answer here is the slot, and it is the size the client is then asked for.
  (with-rattoon (compositor :width 1000 :height 600)
    (multiple-value-bind (surface shell toplevel) (pending-window compositor :app-id "demo")
      (multiple-value-bind (width height) (srv:initial-toplevel-size shell surface)
        (ok (equal (list 1000 600) (list width height))
            (format nil "the initial configure carries the window's slot, got ~S"
                    (list width height)))
        (ok (equal (list width height)
                   (multiple-value-list (srv:toplevel-wanted-size toplevel)))
            "and the size the client was asked for is the same number")
        (ok (member surface
                    (rattoon:workspace-windows (rattoon:current-workspace compositor))
                    :test #'eq)
            "the window is in its group before it has drawn anything")
        (ok (not (rattoon:prune-workspaces compositor))
            "and a layout pass does not take it for a window that has gone")
        (ok (null (cf:surface-ever-mapped-p surface))
            "while it is still a window that has never been on the screen")))))

(deftest a-frame-is-not-drawn-before-its-window-draws
  ;; Chrome around a content rectangle with no pixels is a flash, which is what the
  ;; window opening used to look like.  The frame waits for the client's first buffer,
  ;; and appears with it, in the same frame (D246).
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(set-decoration :border-width 2 :bar-height 20)")
    (multiple-value-bind (surface shell toplevel) (pending-window compositor :app-id "demo")
      (declare (ignore toplevel))
      (srv:initial-toplevel-size shell surface)
      (rattoon:apply-layout compositor)
      (let* ((frame (rattoon:window-frame surface compositor))
             (nodes (rattoon::frame-decoration-nodes frame))
             (background (rattoon::frame-decoration-nodes-background nodes))
             (title (rattoon::frame-decoration-nodes-title nodes)))
        (ok (not (scene:node-visible-p background)) "no frame is drawn yet")
        (ok (not (scene:node-visible-p title)) "and no title with it")
        ;; The client commits its first buffer: the frame, its bar and the window are
        ;; drawn together, and the window takes the keyboard.
        (setf (srv:surface-current-buffer surface) (make-mapped-buffer 796 576)
              (srv:surface-mapped-p surface) t)
        (srv:surface-committed surface nil)
        (ok (scene:node-visible-p background) "the first buffer brings the frame with it")
        (ok (eq surface (srv:seat-keyboard-focus (cf:compositor-seat compositor)))
            "and the window that was placed before it drew takes the keyboard when it does")
        (ok (rattoon::frame-decoration-nodes-active nodes)
            "so its frame wears the active colours without any command running")))))

(deftest closing-a-window-leaves-the-rest-tiled
  (with-rattoon (compositor :width 1000 :height 600)
    (multiple-value-bind (first-surface) (fake-window compositor)
      (multiple-value-bind (second-surface) (fake-window compositor)
        (declare (ignore second-surface))
        (setf (srv:surface-mapped-p first-surface) nil)
        (ok (rattoon:prune-workspaces compositor)
            "the unmapped window is noticed")
        (rattoon:apply-layout compositor)
        (let* ((workspace (rattoon:current-workspace compositor))
               (windows (rattoon:workspace-windows workspace)))
          (ok (= 1 (length windows)) "one window is left in the workspace")
          (ok (eq (first windows) second-surface) "and it is the one still mapped")
          (ok (equal '(0 0) (node-position second-surface))
              "the survivor takes the full output again"))))))

(deftest switching-a-workspace-hides-and-shows-its-windows
  (with-rattoon (compositor :width 800 :height 600)
    (multiple-value-bind (surface node) (fake-window compositor)
      (declare (ignore node))
      (let* ((first (rattoon:current-workspace compositor))
             (second (rattoon:switch-workspace "2" :compositor compositor)))
        (ok (eq second (rattoon:current-workspace compositor))
            "workspace 2 is current after the switch")
        (ok (null (scene:node-visible-p (cf:surface-scene-node surface)))
            "the window of workspace 1 is hidden")
        (ok (member surface (rattoon:workspace-windows first))
            "but it is still in workspace 1")
        (rattoon:switch-workspace "1" :compositor compositor)
        (ok (scene:node-visible-p (cf:surface-scene-node surface))
            "switching back shows it again")
        (ok (eq surface (rattoon:workspace-focused first))
            "and it gets the keyboard back")))))

(deftest a-workspace-can-be-chosen-by-name-or-index
  (with-rattoon (compositor :workspace-count 3)
    (ok (eq (rattoon:workspace-named "3" compositor)
            (rattoon:switch-workspace 2 :compositor compositor))
        "index 2 is workspace 3")
    (ok (eq (rattoon:workspace-named "1" compositor)
            (rattoon:switch-workspace "1" :compositor compositor))
        "a name switches back")
    (ok (signals (rattoon:switch-workspace "12" :compositor compositor))
        "a workspace that does not exist is an error worth hearing about")
    (ok (signals (rattoon:switch-workspace 7 :compositor compositor))
        "so is an index past the end")))

(deftest switching-to-an-empty-workspace-clears-the-keyboard
  (with-rattoon (compositor)
    (fake-window compositor)
    (rattoon:switch-workspace "2" :compositor compositor)
    (ok (null (srv:seat-keyboard-focus
               (cf:compositor-seat compositor)))
        "an empty workspace focuses nothing")))

;;; ---------------------------------------------------------------------------
;;; Filing a window into a group, making and deleting groups, choosing a layout
;;; ---------------------------------------------------------------------------

(deftest moving-a-window-to-a-group-follows-it
  (with-rattoon (compositor :workspace-count 3)
    (let ((window (fake-window compositor)))
      (ok (eq window (rattoon:move-window-to-workspace "2" :compositor compositor))
          "the focused window is filed into group 2")
      (ok (member window (rattoon:workspace-windows
                          (rattoon:workspace-named "2" compositor)))
          "and is a member of it")
      (ok (not (member window (rattoon:workspace-windows
                               (rattoon:workspace-named "1" compositor))))
          "and no longer of the group it left")
      (ok (eq (rattoon:workspace-named "2" compositor)
              (rattoon:current-workspace compositor))
          "the screen shows the group the window went to")
      (ok (eq window (rattoon:workspace-focused
                      (rattoon:current-workspace compositor)))
          "with the keyboard on it"))))

(deftest filing-a-window-away-can-leave-the-screen-alone
  (with-rattoon (compositor :workspace-count 3)
    (multiple-value-bind (left-behind) (fake-window compositor)
      (multiple-value-bind (filed) (fake-window compositor)
        (ok (eq filed (rattoon:move-window-to-workspace "2" :follow nil
                                                        :compositor compositor))
            "the focused window goes to group 2")
        (ok (eq (rattoon:workspace-named "1" compositor)
                (rattoon:current-workspace compositor))
            "and the screen stays on the group the key was pressed in")
        (ok (eq left-behind (rattoon:workspace-focused
                             (rattoon:current-workspace compositor)))
            "with the keyboard back on the window that stayed")
        (ok (member filed (rattoon:workspace-windows
                           (rattoon:workspace-named "2" compositor)))
            "while the filed window is in group 2")))))

(deftest in-a-tag-region-filing-a-window-adds-a-tag
  (with-rattoon (compositor :workspace-count 3 :grouping :tags)
    (let ((window (fake-window compositor)))
      (rattoon:move-window-to-workspace "2" :follow nil :compositor compositor)
      (ok (member window (rattoon:workspace-windows
                          (rattoon:workspace-named "1" compositor)))
          "the window keeps the tag it had")
      (ok (member window (rattoon:workspace-windows
                          (rattoon:workspace-named "2" compositor)))
          "and answers to the new one")
      (ok (= 2 (length (rattoon:client-slots window compositor)))
          "so it is a member of two groups at once"))))

(deftest creating-a-workspace-shows-it
  (with-rattoon (compositor :workspace-count 3)
    (let ((group (rattoon:create-workspace :compositor compositor)))
      (ok group "a group is made")
      (ok (string= "4" (rattoon:workspace-name group))
          "named with the first number nobody has")
      (ok (= 4 (length (rattoon:workspaces compositor)))
          "the region has four groups")
      (ok (eq group (rattoon:current-workspace compositor))
          "and the new one is shown"))))

(deftest a-group-made-ahead-of-a-launch-does-not-steal-the-screen
  (with-rattoon (compositor :workspace-count 3)
    (let ((group (rattoon:create-workspace :name "code" :select nil
                                          :compositor compositor)))
      (ok (string= "code" (rattoon:workspace-name group))
          "a group may be given a name")
      (ok (eq (rattoon:workspace-named "1" compositor)
              (rattoon:current-workspace compositor))
          "and is not shown when the file says not to")
      (ok (signals (rattoon:create-workspace :name "code" :compositor compositor))
          "a name already in use is refused"))))

(deftest deleting-a-workspace-returns-to-the-one-before-it
  (with-rattoon (compositor :workspace-count 3 :width 800 :height 600)
    (apply-rule-config compositor
                       "(set-decoration :border-width 4 :bar :never
  :border-active \"#ff0000\" :border-inactive \"#0000ff\")")
    (multiple-value-bind (window) (fake-window compositor)
      (rattoon:move-window-to-workspace "3" :compositor compositor)
      (let ((group (rattoon:create-workspace :compositor compositor)))
        (declare (ignore group))
        (ok (not (scene:node-visible-p (cf:surface-scene-node window)))
            "the window of group 3 is hidden while group 4 is shown")
        (ok (rattoon:delete-workspace :compositor compositor)
            "the empty group is deleted")
        (ok (= 3 (length (rattoon:workspaces compositor)))
            "the region is back to three groups")
        (ok (string= "3" (rattoon:workspace-name
                           (rattoon:current-workspace compositor)))
            "the group before it takes the screen")
        (ok (scene:node-visible-p (cf:surface-scene-node window))
            "and its windows are drawn again")
        ;; The chrome is resolved from the focus stack, and the keyboard moved after the
        ;; layout; the window that comes back has to be coloured active (D226).
        (cf:inject-pointer-motion compositor 750 550)
        (cf:render-frame compositor)
        (ok (= #xFFFF0000 (cf:frame-pixel compositor 0 0))
            "and the frame that takes the keyboard wears the active colours")))))

(deftest deleting-the-shown-group-colours-the-group-it-reveals
  ;; The revealed group's remembered window is not the front of the focus stack: the
  ;; keyboard was left on a window of an earlier group before the empty group was shown.
  ;; The chrome is drawn before the keyboard moves back, so without a sync the revealed
  ;; frame is coloured inactive (D226).
  (with-rattoon (compositor :workspace-count 3 :width 800 :height 600)
    (apply-rule-config compositor
                       "(set-decoration :border-width 4 :bar :never
  :border-active \"#ff0000\" :border-inactive \"#0000ff\")")
    (multiple-value-bind (one) (fake-window compositor)
      (rattoon:switch-workspace "2" :compositor compositor)
      (multiple-value-bind (two) (fake-window compositor)
        (rattoon:switch-workspace "1" :compositor compositor)
        (ok (eq one (rattoon:workspace-focused
                     (rattoon:workspace-named "1" compositor))))
        (rattoon:switch-workspace "3" :compositor compositor)
        (ok (rattoon:delete-workspace :compositor compositor)
            "the empty group is deleted")
        (ok (eq two (rattoon:workspace-focused
                     (rattoon:current-workspace compositor)))
            "so the group before it, and its window, come back")
        (cf:inject-pointer-motion compositor 750 550)
        (cf:render-frame compositor)
        (ok (= #xFFFF0000 (cf:frame-pixel compositor 0 0))
            "and its frame is coloured active")))))

(deftest a-group-with-windows-is-not-deleted
  (with-rattoon (compositor :workspace-count 3)
    (fake-window compositor)
    (ok (signals (rattoon:delete-workspace :compositor compositor))
        "the group holding a window is refused")
    (ok (= 3 (length (rattoon:workspaces compositor))) "and stays")))

(deftest a-region-keeps-its-last-group
  (with-rattoon (compositor :workspace-count 1)
    (ok (signals (rattoon:delete-workspace :compositor compositor))
        "the last group cannot be deleted")))

(deftest choosing-a-layout-keeps-the-screen-s-spacing
  (with-rattoon (compositor :width 1000 :height 600)
    (let ((group (rattoon:current-workspace compositor)))
      (setf (rattoon:workspace-layout group)
            (rattoon:make-layout :master (list :gaps 12 :margin 6)))
      (let ((layout (rattoon:set-layout :dwindle :compositor compositor)))
        (ok (eq :dwindle (rattoon:layout-name layout))
            "the group now runs the policy it named")
        (ok (eq layout (rattoon:workspace-layout group))
            "as the group's own rule")
        (ok (= 12 (rattoon:layout-gap layout)) "the gaps are the screen's")
        (ok (= 6 (rattoon:layout-margin layout)) "and so is the margin")))))

(deftest an-unknown-layout-is-refused
  (with-rattoon (compositor)
    (ok (signals (rattoon:set-layout :nope :compositor compositor))
        "a policy the image does not have is an error")))

(deftest cycling-visits-each-policy-once
  (with-rattoon (compositor)
    (rattoon:set-layout :master :compositor compositor)
    (ok (eq :monocle (rattoon:layout-name
                      (rattoon:cycle-layout :compositor compositor)))
        "a registry name that builds the same policy is not a step")
    (rattoon:set-layout :stacking :compositor compositor)
    (ok (eq :dwindle (rattoon:layout-name
                      (rattoon:cycle-layout :compositor compositor)))
        "and the last one wraps to the first")))

(deftest focus-window-cycles-through-the-current-workspace
  (with-rattoon (compositor)
    (multiple-value-bind (first-surface) (fake-window compositor)
      (multiple-value-bind (second-surface) (fake-window compositor)
        (ok (eq second-surface (rattoon:workspace-focused
                                (rattoon:current-workspace compositor)))
            "the newest window starts focused")
        (ok (eq first-surface (rattoon:focus-window :direction :next
                                                    :compositor compositor))
            "next wraps forward to the first window")
        (ok (eq second-surface (rattoon:focus-window :direction :next
                                                     :compositor compositor))
            "and forward again to the second")
        (ok (eq first-surface (rattoon:focus-window :direction :previous
                                                    :compositor compositor))
            "previous goes back")))))

(deftest focusing-by-direction-reads-the-layout-s-geometry
  ;; Three windows in a master-and-stack layout: the first is the master on the left,
  ;; the second and third are the top and bottom of the stack.  What a direction key
  ;; means is read from where the frames are, not from the order they were made in.
  (with-rattoon (compositor :width 1000 :height 600)
    (multiple-value-bind (master) (fake-window compositor)
      (multiple-value-bind (top-stack) (fake-window compositor)
        (multiple-value-bind (bottom-stack) (fake-window compositor)
          (ok (eq bottom-stack (rattoon:workspace-focused
                                (rattoon:current-workspace compositor)))
              "the newest stack window starts focused")
          (ok (eq top-stack (rattoon:focus-window :direction :up
                                                  :compositor compositor))
              "up goes to the window above it")
          (ok (eq bottom-stack (rattoon:focus-window :direction :down
                                                     :compositor compositor))
              "and down comes back")
          (ok (eq master (rattoon:focus-window :direction :left
                                               :compositor compositor))
              "left crosses to the master column")
          (ok (eq top-stack (rattoon:focus-window :direction :right
                                                  :compositor compositor))
              "and right returns to the nearer stack window")
          (ok (eq master (rattoon:focus-window :direction :left
                                               :compositor compositor))
              "left crosses back to the master")
          (ok (null (rattoon:focus-window :direction :left :compositor compositor))
              "the master has nothing to its left")
          (ok (null (rattoon:focus-window :direction :up :compositor compositor))
              "nothing above it")
          (ok (null (rattoon:focus-window :direction :down :compositor compositor))
              "and nothing below it, because the stack is beside it, not under it"))))))

(deftest moving-a-window-swaps-it-with-its-neighbour
  (with-rattoon (compositor :width 1000 :height 600)
    (multiple-value-bind (master) (fake-window compositor)
      (multiple-value-bind (stacked) (fake-window compositor)
        (let ((region (rattoon:current-region compositor)))
          (ok (eq stacked (rattoon:move-window :direction :left :compositor compositor))
              "the focused stack window moves left")
          (ok (= (rattoon:region-x region) (first (node-position stacked)))
              "and now starts at the region's left edge")
          (ok (> (first (node-position master)) (rattoon:region-x region))
              "while the window it traded places with is on the other side")
          (ok (eq stacked (rattoon:workspace-focused
                           (rattoon:current-workspace compositor)))
              "the keyboard stays with the window that moved")
          (ok (eq stacked (rattoon:move-window :direction :right
                                               :compositor compositor))
              "moving right puts it back")
          (ok (> (first (node-position stacked)) (rattoon:region-x region))
              "and it is on the right once more")
          (ok (null (rattoon:move-window :direction :right :compositor compositor))
              "a window at the edge has nothing to swap with"))))))
(deftest a-new-window-goes-to-the-workspace-that-is-showing
  (with-rattoon (compositor :workspace-count 3)
    (rattoon:switch-workspace "2" :compositor compositor)
    (multiple-value-bind (surface) (fake-window compositor)
      (ok (member surface (rattoon:workspace-windows
                           (rattoon:workspace-named "2" compositor)))
          "it joins workspace 2, the current one")
      (ok (not (member surface (rattoon:workspace-windows
                                (rattoon:workspace-named "1" compositor))))
          "and not the one that started current"))))

(deftest alt-with-a-digit-switches-workspaces
  (with-rattoon (compositor :workspace-count 3)
    (cf:inject-key compositor "Alt_L" :pressed)
    (ok (cf:handle-key compositor "2" :pressed)
        "Alt+2 belongs to the compositor")
    (cf:handle-key compositor "2" :released)
    (ok (eq (rattoon:workspace-named "2" compositor)
            (rattoon:current-workspace compositor))
        "and it shows workspace 2")
    (ok (null (cf:handle-key compositor "4" :pressed))
        "a digit past the last workspace is not a binding")
    (cf:inject-key compositor "Alt_L" :released)))

;;; ---------------------------------------------------------------------------
;;; Sessions
;;; ---------------------------------------------------------------------------

(deftest a-headless-session-owns-the-running-compositor
  (let* ((directory (make-test-directory))
         (srv:*log-level* :warn)
         (session nil))
    (unwind-protect
         (progn
           (setf session (rattoon:start :mode :headless :width 320 :height 200
                                        :workspace-count 3
                                        :display-name "rattoon-session-test"
                                        :runtime-dir directory
                                        :state-file nil
                                        :config-path nil))
           (ok (eq :headless (rattoon:session-mode session))
               "the session says where it draws")
           (ok (eq session rattoon:*session*)
               "and it is the running session")
           (ok (eq (rattoon:session-compositor session) rattoon:*compositor*)
               "the compositor is the running one too")
           (ok (equal (list "1" "2" "3")
                      (mapcar #'rattoon:workspace-name
                              (rattoon:workspaces (rattoon:session-compositor session))))
               "the default three workspaces are named for their digits")
           (rattoon:advance session :timeout 0)
           (ok t "a cycle runs")
           (rattoon:stop session)
           (ok (null rattoon:*session*) "stopping clears the running session")
           (ok (null rattoon:*compositor*) "and the running compositor"))
      (when session (ignore-errors (rattoon:stop session)))
      (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))))

(deftest a-session-gives-its-workspaces-the-new-output-size
  (with-rattoon (compositor :width 800 :height 600)
    (setf (cf:compositor-width compositor) 640
          (cf:compositor-height compositor) 480)
    (ok (rattoon:sync-output-size compositor)
        "a resize is noticed")
    (ok (= 640 (rattoon:output-width (rattoon:focused-output compositor)))
        "the output takes the compositor's width")
    (ok (= 480 (rattoon:output-height (rattoon:focused-output compositor)))
        "and its height")
    (ok (null (rattoon:sync-output-size compositor))
        "a second call has nothing to change")))

(deftest a-second-output-gets-its-own-regions-groups-and-place
  (with-rattoon (compositor :width 400 :height 300)
    (let ((second (rattoon:add-output :compositor compositor
                                      :name "output-2" :x 400 :width 320 :height 240
                                      :workspace-count 2)))
      (ok (= 2 (length (rattoon:compositor-outputs compositor)))
          "the model has both outputs")
      (ok (eq second (second (rattoon:compositor-outputs compositor))))
      (ok (= 400 (rattoon:output-x second))
          "the second output starts where the first one ends")
      (let ((region (rattoon:output-primary-region second)))
        (ok (= 400 (rattoon:region-x region))
            "its region is at its own place, not the first output's")
        (ok (= 240 (rattoon:region-height region)))
        (ok (= 2 (length (rattoon:region-groups region)))
            "and it has the groups it asked for"))
      (ok (equal (list (list 400 0 320 240))
                 (loop for output in (rest (rattoon:compositor-outputs compositor))
                       collect (multiple-value-list
                                (cf:layer-usable-area compositor
                                                      :output (rattoon:output-headless
                                                               output)))))
          "its usable area is its own rectangle")
      (rattoon:remove-output second compositor)
      (ok (= 1 (length (rattoon:compositor-outputs compositor)))
          "removing it leaves the first output alone"))))

;;; ---------------------------------------------------------------------------
;;; The state file
;;; ---------------------------------------------------------------------------

(deftest a-state-file-round-trips
  (let* ((directory (make-test-directory))
         (path (merge-pathnames "state.sexp" directory))
         (state (rattoon:make-state :outputs '(("output-1" "3")))))
    (unwind-protect
         (progn
           (ok (equal path (rattoon:write-state path state))
               "writing returns the path it wrote")
           (ok (equal state (rattoon:read-state path))
               "reading gives the state back")
           (ok (= #o600 (logand #o777 (sb-posix:stat-mode (sb-posix:stat (namestring path)))))
               "the file is private to its owner")
           (ok (null (probe-file (merge-pathnames "state.sexp.tmp" directory)))
               "the temporary file was renamed away, not left behind")
           (ok (equal "3" (rattoon:state-output-workspace
                           (rattoon:read-state path) "output-1"))
               "and the output's workspace comes back by name"))
      (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))))

(deftest an-unreadable-state-file-is-ignored
  (let* ((directory (make-test-directory))
         (path (merge-pathnames "state.sexp" directory)))
    (unwind-protect
         (progn
           (with-open-file (stream path :direction :output
                                        :if-exists :supersede
                                        :if-does-not-exist :create)
             (write-string "this is not a state" stream))
           (ok (null (rattoon:read-state path))
               "a file that is not a state is not trusted")
           (with-open-file (stream path :direction :output
                                        :if-exists :supersede
                                        :if-does-not-exist :create)
             (write-string "(:version 99 :outputs nil)" stream))
           (ok (null (rattoon:read-state path))
               "a version this build does not know is refused")
           (ok (null (rattoon:read-state (merge-pathnames "absent.sexp" directory)))
               "a missing file is not an error"))
      (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))))

(deftest switching-a-workspace-remembers-it
  (let* ((directory (make-test-directory))
         (path (merge-pathnames "state.sexp" directory))
         (compositor (rattoon:make-rattoon :width 400 :height 300
                                           :workspace-count 3
                                           :display-name "rattoon-state-test"
                                           :runtime-dir directory
                                           :state-file path)))
    (unwind-protect
         (progn
           (rattoon:switch-workspace "2" :compositor compositor)
           (ok (equal "2" (rattoon:state-output-workspace
                           (rattoon:read-state path) "output-1"))
               "the state file says which workspace is showing"))
      (srv:close-display (cf:compositor-display compositor))
      (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))))

(deftest a-new-session-shows-the-workspace-it-remembers-when-asked
  (let* ((directory (make-test-directory))
         (path (merge-pathnames "state.sexp" directory)))
    (unwind-protect
         (progn
           (rattoon:write-state path (rattoon:make-state :outputs '(("output-1" "3"))))
           (let ((compositor (rattoon:make-rattoon :width 400 :height 300
                                                   :workspace-count 3
                                                   :display-name "rattoon-restore-test"
                                                   :runtime-dir directory
                                                   :state-file path
                                                   :restore-workspace t)))
             (unwind-protect
                  (ok (equal "3" (rattoon:workspace-name
                                  (rattoon:current-workspace compositor)))
                      "a session that asks for it shows the remembered workspace")
               (srv:close-display (cf:compositor-display compositor)))))
      (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))))

(deftest a-new-session-starts-on-the-first-workspace
  (let* ((directory (make-test-directory))
         (path (merge-pathnames "state.sexp" directory)))
    (unwind-protect
         (progn
           (rattoon:write-state path (rattoon:make-state :outputs '(("output-1" "3"))))
           (let ((compositor (rattoon:make-rattoon :width 400 :height 300
                                                   :workspace-count 3
                                                   :display-name "rattoon-first-test"
                                                   :runtime-dir directory
                                                   :state-file path)))
             (unwind-protect
                  (ok (equal "1" (rattoon:workspace-name
                                  (rattoon:current-workspace compositor)))
                      (format nil "a session starts on its first workspace, not the remembered ~S (D218)"
                              (rattoon:state-output-workspace
                               (rattoon:read-state path) "output-1")))
               (srv:close-display (cf:compositor-display compositor)))))
      (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))))

(deftest stopping-a-session-writes-what-it-was-showing
  (let* ((directory (make-test-directory))
         (path (merge-pathnames "state.sexp" directory))
         (srv:*log-level* :warn)
         (session nil))
    (unwind-protect
         (progn
           (setf session (rattoon:start :mode :headless :width 400 :height 300
                                        :workspace-count 3
                                        :display-name "rattoon-stop-test"
                                        :runtime-dir directory
                                        :state-file path
                                        :config-path nil))
           (rattoon:switch-workspace "3" :compositor (rattoon:session-compositor session))
           (rattoon:stop session)
           (ok (equal "3" (rattoon:state-output-workspace
                           (rattoon:read-state path) "output-1"))
               "the state written on the way out is the last workspace"))
      (when session (ignore-errors (rattoon:stop session)))
      (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))))

(deftest the-command-line-asks-for-the-remembered-workspace
  (ok (null (getf (rattoon::parse-arguments '()) :restore-workspace))
      "a session starts on the first workspace unless it is asked otherwise")
  (ok (eq t (getf (rattoon::parse-arguments '("--restore-workspace"))
                  :restore-workspace))
      (format nil "--restore-workspace asks for the remembered one, got ~S"
              (rattoon::parse-arguments '("--restore-workspace")))))

(deftest the-command-line-takes-the-screen-when-there-is-no-parent
  ;; A command line that names no mode is a person starting a compositor, so it means one
  ;; of the two things that draws: a window inside the session it was started from, or the
  ;; screen it was started on (D230).  Headless -- the test backend -- used to be the
  ;; answer here, and a session started that way ran perfectly while drawing nothing.
  (ok (eq :nested (rattoon::default-mode t))
      "a live parent is a nested session")
  (ok (eq :drm (rattoon::default-mode nil))
      "no parent is a VT session, not a session in memory")
  (ok (member (getf (rattoon::parse-arguments '()) :mode) '(:nested :drm))
      (format nil "and a bare command line never starts headless, got ~S"
              (rattoon::parse-arguments '())))
  (ok (eq :drm (rattoon::default-mode (rattoon::parent-socket-p "/nonexistent/parent")))
      "a WAYLAND_DISPLAY naming a socket that is not there is not a parent"))

(deftest the-command-line-runs-on-the-gpu
  ;; A compositor draws with the GPU unless it is told not to (D229): the default is the
  ;; one the command line writes down, and --no-gl is the only way out of it.  --gl is
  ;; still accepted, because a script that names the default it already has is not a
  ;; mistake and should not start failing on an option nobody removed from it.
  (ok (eq t (getf (rattoon::parse-arguments '()) :gl))
      "a session asks for the GPU when the command line says nothing")
  (ok (eq t (getf (rattoon::parse-arguments '("--drm")) :gl))
      "and a VT session asks for it too")
  (ok (null (getf (rattoon::parse-arguments '("--no-gl")) :gl))
      "--no-gl is the reference renderer")
  (ok (eq t (getf (rattoon::parse-arguments '("--gl")) :gl))
      "while --gl, the spelling from before the default, is still accepted")
  (ok (null (getf (rattoon::parse-arguments '("--gl" "--no-gl")) :gl))
      "and the last of the two wins, as every option here works"))

(deftest a-session-takes-the-card-that-has-a-screen
  ;; --card's default used to be /dev/dri/card0, which is a guess: the machine this was
  ;; written on enumerates its only GPU as card1 and has no card0 at all, so the session
  ;; refused to start on the card the person was looking at (D231).  The default asks the
  ;; cards which of them has something plugged in, preferring a real card over a virtual
  ;; one, and falls back to the first card so that a refusal names a device that exists.
  (let* ((directory (make-test-directory))
         (name #'file-namestring))
    (unwind-protect
         (progn
           (dolist (card '("card0" "card1" "card2"))
             (with-open-file (stream (merge-pathnames card directory)
                                     :direction :output :if-exists :supersede
                                     :if-does-not-exist :create)
               (declare (ignore stream))))
           (flet ((choose (&key screens virtuals)
                    (cf.backend.vt:choose-card
                     :directory (namestring directory)
                     :screen-p (lambda (path)
                                 (member (funcall name path) screens :test #'string=))
                     :virtual-p (lambda (path)
                                  (member (funcall name path) virtuals :test #'string=)))))
             (ok (string= "card0" (funcall name (choose :screens '("card0" "card2")
                                                        :virtuals '("card2"))))
                 "a real card with a screen wins over a virtual one")
             (ok (string= "card2" (funcall name (choose :screens '("card2")
                                                        :virtuals '("card2"))))
                 "and a virtual card is better than no screen at all")
             (ok (string= "card1" (funcall name (choose :screens '("card1"))))
                 "a card with a screen wins over the cards without one")
             (ok (string= "card0" (funcall name (choose)))
                 "no screen anywhere leaves the first card, which exists")
             (ok (null (cf.backend.vt:choose-card
                        :directory (namestring (make-test-directory))
                        :screen-p (constantly nil) :virtual-p (constantly nil)))
                 "and a machine with no card at all answers NIL rather than a path")))
      (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))))

;;; ---------------------------------------------------------------------------
;;; Grouping models: desktops and tags
;;; ---------------------------------------------------------------------------

(deftest a-desktop-region-moves-a-client-between-groups
  (with-rattoon (compositor :width 800 :height 600)
    (multiple-value-bind (surface) (fake-window compositor)
      (let* ((region (rattoon:current-region compositor))
             (one (rattoon:region-group region "1"))
             (two (rattoon:region-group region "2")))
        (ok (eq :desktops (rattoon:region-grouping region))
            "an output starts as a set of virtual desktops")
        (ok (equal (list surface) (rattoon:workspace-windows one))
            "the first window is in desktop 1")
        (rattoon:assign-client :client surface :region region :group two
                               :compositor compositor)
        (ok (equal (list surface) (rattoon:workspace-windows two))
            "assigning it to desktop 2 puts it there")
        (ok (null (rattoon:workspace-windows one))
            "and desktop 1 does not keep a copy")
        (ok (= 1 (length (rattoon:client-slots surface compositor)))
            "a client in a desktop region has one membership")))))

(deftest a-tag-region-keeps-a-client-in-two-groups
  (with-rattoon (compositor :width 800 :height 600)
    (multiple-value-bind (surface) (fake-window compositor)
      (let* ((region (rattoon:current-region compositor))
             (one (rattoon:region-group region "1"))
             (two (rattoon:region-group region "2")))
        (setf (rattoon:region-grouping region) :tags)
        (rattoon:assign-client :client surface :region region :group two
                               :compositor compositor)
        (ok (= 2 (length (rattoon:client-slots surface compositor)))
            "the client answers to both tags")
        (ok (equal (list surface) (rattoon:workspace-windows one))
            "tag 1 still arranges it")
        (ok (equal (list surface) (rattoon:workspace-windows two))
            "and tag 2 arranges it too")
        (ok (rattoon:client-displayed-p surface compositor)
            "it is displayed once, in the selected tag")
        (rattoon:switch-workspace one :compositor compositor)
        (ok (rattoon:client-displayed-p surface compositor)
            "and switching tags keeps it displayed once")))))

(deftest a-client-belongs-to-one-region-only
  (with-rattoon (compositor :width 1200 :height 600)
    (multiple-value-bind (surface) (fake-window compositor)
      (let* ((region (rattoon:current-region compositor))
             (tree (rattoon:split-region :region region :direction :row :ratio 1/2))
             (right (second (rattoon:region-leaves tree)))
             (right-group (rattoon:region-selection right)))
        (ok (= 2 (length (rattoon:screens compositor)))
            "the screen is two regions")
        (rattoon:move-client surface right right-group :compositor compositor)
        (ok (eq right (rattoon:client-region surface compositor))
            "the client now belongs to the right half")
        (ok (= 1 (length (rattoon:client-slots surface compositor)))
            "and to nothing in the left half")
        (ok (member surface (rattoon:region-clients right) :test #'eq)
            "the right half shows it")))))

;;; ---------------------------------------------------------------------------
;;; The overview
;;; ---------------------------------------------------------------------------

(deftest the-overview-reports-where-every-client-is
  (with-rattoon (compositor :width 1000 :height 600)
    (fake-window compositor)
    (multiple-value-bind (second-surface) (fake-window compositor)
      (let ((entries (rattoon:overview compositor)))
        (ok (= 2 (length entries))
            "every client on the screen has an entry")
        (ok (rattoon:overview-entry-displayed (first entries))
            "a client in the selected group is displayed")
        (ok (equal '(550 0 450 600)
                   (rattoon:overview-entry-rect (second entries)))
            "the stack slot is the rectangle the overview shows")
        (ok (eq second-surface (rattoon:overview-entry-client (second entries)))
            "and it is that client's rectangle")))))

(deftest the-overview-shows-a-tag-client-twice-with-two-rectangles
  (with-rattoon (compositor :width 800 :height 600)
    (multiple-value-bind (surface) (fake-window compositor)
      (let* ((region (rattoon:current-region compositor))
             (one (rattoon:region-group region "1"))
             (two (rattoon:region-group region "2")))
        (setf (rattoon:region-grouping region) :tags)
        (rattoon:assign-client :client surface :region region :group two
                               :compositor compositor)
        (fake-window compositor)
        (rattoon:switch-workspace one :compositor compositor)
        (let ((entries (remove-if-not (lambda (entry)
                                        (eq surface (rattoon:overview-entry-client entry)))
                                      (rattoon:overview compositor))))
          (ok (= 2 (length entries))
              "the client appears once per tag it answers to")
          (ok (= 1 (count-if #'rattoon:overview-entry-displayed entries))
              "exactly one of the entries is the one on screen")
          (ok (not (equal (rattoon:overview-entry-rect (first entries))
                          (rattoon:overview-entry-rect (second entries))))
              "the two tags arrange it in different places"))))))

(deftest clicking-the-overview-shows-the-group-and-focuses-the-client
  (with-rattoon (compositor :width 800 :height 600)
    (multiple-value-bind (surface) (fake-window compositor)
      (let* ((region (rattoon:current-region compositor))
             (two (rattoon:region-group region "2")))
        (rattoon:assign-client :client surface :region region :group two
                               :compositor compositor)
        (rattoon:switch-workspace (rattoon:region-group region "1") :compositor compositor)
        (let ((entry (find-if (lambda (entry)
                                (eq surface (rattoon:overview-entry-client entry)))
                              (rattoon:overview compositor))))
          (ok (eq surface (rattoon:overview-select entry compositor))
              "selecting the entry returns the client")
          (ok (eq two (rattoon:current-workspace compositor))
              "the group that holds it is shown")
          (ok (rattoon:client-displayed-p surface compositor)
              "and the client is displayed"))))))

(deftest clicking-the-overview-colours-the-client-it-focuses
  ;; The chrome is resolved from the focus stack, and OVERVIEW-SELECT ran the layout
  ;; before giving the client the keyboard.  The window of the group it leaves is still
  ;; at the front of the stack, so without a sync the frame the click chose is drawn
  ;; inactive (D226).
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor
                       "(set-decoration :border-width 4 :bar :never
  :border-active \"#ff0000\" :border-inactive \"#0000ff\")")
    (multiple-value-bind (left) (fake-window compositor)
      (multiple-value-bind (surface) (fake-window compositor)
        (let* ((region (rattoon:current-region compositor))
               (one (rattoon:region-group region "1"))
               (two (rattoon:region-group region "2")))
          ;; LEFT stays in group 1 and takes the keyboard back there, so the stack's front
          ;; is group 1's window when the overview selects group 2's.
          (rattoon:assign-client :client surface :region region :group two
                                :compositor compositor)
          (rattoon:switch-workspace one :compositor compositor)
          (ok (eq left (rattoon:workspace-focused one)))
          (let ((entry (find-if (lambda (entry)
                                  (eq surface (rattoon:overview-entry-client entry)))
                                (rattoon:overview compositor))))
            (ok (eq surface (rattoon:overview-select entry compositor)))
            (cf:inject-pointer-motion compositor 750 550)
            (cf:render-frame compositor)
            (ok (= #xFFFF0000 (cf:frame-pixel compositor 0 0))
                "the frame the click chose is coloured active")))))))


(deftest dragging-in-the-overview-moves-a-client-between-regions
  (with-rattoon (compositor :width 1200 :height 600)
    (multiple-value-bind (surface) (fake-window compositor)
      (let* ((region (rattoon:current-region compositor))
             (tree (rattoon:split-region :region region :direction :row :ratio 1/2))
             (right (second (rattoon:region-leaves tree)))
             (left (first (rattoon:region-leaves tree)))
             (entry (find-if (lambda (entry)
                               (eq surface (rattoon:overview-entry-client entry)))
                             (rattoon:overview compositor))))
        (ok (eq region (rattoon:overview-entry-region entry))
            "the drag starts in the half that holds the client")
        (ok (eq surface (rattoon:overview-move entry right :compositor compositor))
            "the drop returns the client")
        (ok (eq right (rattoon:client-region surface compositor))
            "and it now lives in the other layout")
        (ok (null (rattoon:workspace-windows (rattoon:region-selection left)))
            "the layout it left has no slot for it")))))

(deftest an-empty-frame-is-a-slot-the-overview-reports
  (with-rattoon (compositor :width 800 :height 600)
    (let* ((region (rattoon:current-region compositor))
           (group (rattoon:region-selection region)))
      (rattoon:workspace-split-frame group :direction :row)
      (ok (= 2 (count-if (lambda (entry) (eq group (second entry)))
                         (rattoon:overview-frames compositor)))
          "both frames of the group are reported, the empty one included")
      (ok (null (rattoon:overview compositor))
          "and no client entry is invented for the empty one"))))

(deftest a-launch-fills-the-frame-the-user-focused
  (with-rattoon (compositor :width 800 :height 600)
    (let* ((region (rattoon:current-region compositor))
           (group (rattoon:region-selection region)))
      (rattoon:workspace-split-frame group :direction :row)
      (let* ((frames (rattoon:container-frames (rattoon:workspace-frames group)))
             (right (second frames)))
        (rattoon:workspace-focus-frame group right)
        (multiple-value-bind (surface) (fake-window compositor)
          (declare (ignore surface))
          (let ((frames (rattoon:container-frames (rattoon:workspace-frames group))))
            (ok (rattoon:frame-empty-p (first frames))
                "the left slot is still empty")
            (ok (not (rattoon:frame-empty-p (second frames)))
                "the launched client landed in the slot that was chosen")
            (ok (equal '(440 0 360 600)
                       (rest (second (rattoon:workspace-frame-rects
                                      group 0 0 800 600))))
                "and it takes that slot's rectangle")))))))

(deftest a-desktop-switch-hides-one-group-and-shows-the-other
  (with-rattoon (compositor :width 800 :height 600)
    (multiple-value-bind (surface node) (fake-window compositor)
      (declare (ignore node))
      (let ((region (rattoon:current-region compositor)))
        (rattoon:switch-workspace (rattoon:region-group region "2") :compositor compositor)
        (ok (not (scene:node-visible-p (cf:surface-scene-node surface)))
            "the left group's window is hidden")
        (rattoon:switch-workspace (rattoon:region-group region "1") :compositor compositor)
        (ok (scene:node-visible-p (cf:surface-scene-node surface))
            "and shown again when its group comes back")))))

;;; ---------------------------------------------------------------------------
;;; Group lifecycle on a live compositor
;;; ---------------------------------------------------------------------------

(deftest a-launch-into-the-last-dynamic-group-keeps-one-empty-ahead
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 1
                            :lifecycle :dynamic :minimum 1)
    (let ((region (rattoon:current-region compositor)))
      (multiple-value-bind (surface) (fake-window compositor)
        (ok (member surface
                    (rattoon:workspace-windows (rattoon:region-group region "1"))
                    :test #'eq)
            "the launch went into the group that was selected")
        (ok (= 2 (rattoon:region-group-count region))
            "and the region put an empty group after it")
        (ok (null (rattoon:workspace-windows (rattoon:region-group region "2")))
            "the group ahead is empty, waiting")))))

(deftest closing-the-last-client-of-a-dynamic-group-removes-it
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 1
                            :lifecycle :dynamic :minimum 1)
    (let ((region (rattoon:current-region compositor)))
      (multiple-value-bind (surface) (fake-window compositor)
        ;; The client moves to the group created ahead; the group it leaves is empty and
        ;; is not on screen, so a dynamic region drops it.
        (rattoon:move-client surface region (rattoon:region-group region "2")
                             :compositor compositor)
        (ok (equal '("1" "2") (rattoon:region-group-names region))
            "the emptied group is gone and a fresh empty one is ahead")
        (ok (member surface
                    (rattoon:workspace-windows (rattoon:region-group region "2"))
                    :test #'eq)
            "the client is in the group it moved to")
        (rattoon:switch-workspace (rattoon:region-group region "1") :compositor compositor)
        (setf (srv:surface-mapped-p surface) nil)
        (ok (rattoon:prune-workspaces compositor)
            "the closed window is noticed")
        (ok (= 1 (rattoon:region-group-count region))
            "and a dynamic region is back to its minimum")
        (ok (null (rattoon:region-group region "2"))
            "the group that lost its last client is gone")))))

(deftest a-fixed-region-keeps-a-group-that-lost-its-last-client
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 2)
    (let* ((region (rattoon:current-region compositor))
           (two (rattoon:region-group region "2")))
      (multiple-value-bind (surface) (fake-window compositor)
        (rattoon:assign-client :client surface :region region :group two
                               :compositor compositor)
        (rattoon:switch-workspace (rattoon:region-group region "1") :compositor compositor)
        (setf (srv:surface-mapped-p surface) nil)
        (rattoon:prune-workspaces compositor)
        (ok (= 2 (rattoon:region-group-count region))
            "a fixed region keeps the group it was made with even when empty")))))

(deftest moving-the-last-client-out-of-a-dynamic-group-removes-it
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 1
                            :lifecycle :dynamic :minimum 1)
    (let* ((region (rattoon:current-region compositor))
           (one (rattoon:region-group region "1")))
      (multiple-value-bind (surface) (fake-window compositor)
        (ok (= 2 (rattoon:region-group-count region))
            "the launch left an empty group ahead")
        (rattoon:move-client surface region (rattoon:region-group region "2")
                             :compositor compositor)
        (ok (notany (lambda (group) (eq group one))
                    (coerce (rattoon:region-groups region) 'list))
            "the group it emptied is gone")
        (ok (member surface
                    (rattoon:workspace-windows (rattoon:region-group region "2"))
                    :test #'eq)
            "the client is where it was dragged")
        (ok (= 2 (rattoon:region-group-count region))
            "a fresh empty group is waiting ahead of the one that is showing")))))

(deftest a-config-region-tree-keeps-a-client-in-its-group
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 3)
    (let* ((directory (make-test-directory))
           (path (merge-pathnames "regions.lisp" directory)))
      (unwind-protect
           (progn
             (with-open-file (stream path :direction :output :if-exists :supersede
                                          :if-does-not-exist :create)
               (write-string "(define-region \"left\" :groups '(\"1\" \"2\") :layout :dwindle)
(define-region \"right\" :grouping :tags :groups '(\"chat\"))
(define-split :row 0.5 \"left\" \"right\")" stream))
             (multiple-value-bind (surface) (fake-window compositor)
               (rattoon:assign-client :client surface
                                      :region (rattoon:current-region compositor)
                                      :group (rattoon:workspace-named "2")
                                      :compositor compositor)
               (rattoon.init:load-config compositor path)
               (let* ((screens (rattoon:screens compositor))
                        (left (find "left" screens :key #'rattoon:region-name
                                                :test #'string=)))
                   (ok left "the named region is on the screen")
                   (ok (member surface
                               (rattoon:workspace-windows
                                (rattoon:region-group left "2"))
                               :test #'eq)
                       "the client followed its group name into the new tree")
                   (ok (= 1 (count surface
                                   (loop for leaf in screens
                                         append (rattoon:region-clients leaf :all t))
                                   :test #'eq))
                       "and is still displayed once"))))
        (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t))))))

;;; ---------------------------------------------------------------------------
;;; Dragging a region boundary
;;; ---------------------------------------------------------------------------

(defun split-two-ways (compositor &key (ratio 1/2))
  "Split COMPOSITOR's output into two regions side by side and return the tree.

RATIO is the share of the width the first region takes."
  (rattoon:split-region :region (rattoon:current-region compositor)
                        :compositor compositor
                        :direction :row :ratio ratio))

(deftest super-drag-moves-a-region-boundary
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 2)
    (let ((tree (split-two-ways compositor)))
      (ok (= 400 (rattoon:region-width (first (rattoon:region-leaves tree))))
          "the split is an even division to start with")
      (cf:inject-key compositor "Super_L" :pressed)
      (cf:inject-pointer-motion compositor 400 300)
      (ok (eq t (cf:inject-pointer-button compositor :left :pressed))
          "the press is consumed by the compositor")
      (ok (cf:compositor-grab compositor)
          "and a grab owns the pointer")
      (cf:inject-pointer-motion compositor 500 300)
      (let ((leaves (rattoon:region-leaves tree)))
        (ok (= 500 (rattoon:region-width (first leaves)))
            "the first side follows the pointer")
        (ok (= 300 (rattoon:region-width (second leaves)))
            "and the second takes what is left"))
      (cf:inject-pointer-button compositor :left :released)
      (ok (null (cf:compositor-grab compositor))
          "the release ends the drag")
      (ok (= 500 (rattoon:region-width (first (rattoon:region-leaves tree))))
          "the boundary stays where it was released")
      (cf:inject-key compositor "Super_L" :released))))

(deftest a-drag-stops-at-a-sliver-rather-than-inverting
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 2)
    (let ((tree (split-two-ways compositor)))
      (cf:inject-key compositor "Super_L" :pressed)
      (cf:inject-pointer-motion compositor 400 300)
      (cf:inject-pointer-button compositor :left :pressed)
      (cf:inject-pointer-motion compositor 0 300)
      (ok (<= 0.04 (rattoon:region-split-ratio tree) 0.06)
          "the ratio is clamped at the small end")
      (cf:inject-pointer-motion compositor 799 300)
      (ok (<= 0.94 (rattoon:region-split-ratio tree) 0.96)
          "and at the large end")
      (cf:inject-pointer-button compositor :left :released)
      (cf:inject-key compositor "Super_L" :released))))

(deftest a-boundary-drag-finds-the-inner-split
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 2)
    (let* ((tree (split-two-ways compositor))
           (right (second (rattoon:region-leaves tree)))
           (inner (rattoon:split-region :region right :direction :column :ratio 1/2)))
      (declare (ignore tree))
      (let ((leaves (rattoon:region-leaves inner)))
        (ok (= 300 (rattoon:region-height (second leaves)))
            "the right half is divided again, into two 300-pixel halves")
        (cf:inject-key compositor "Super_L" :pressed)
        (cf:inject-pointer-motion compositor 600 300)
        (ok (eq t (cf:inject-pointer-button compositor :left :pressed))
            "a press where the inner division meets the outer one is taken")
        (cf:inject-pointer-motion compositor 600 450)
        (let ((after (rattoon:region-leaves inner)))
          (ok (= 450 (rattoon:region-height (second after)))
              "the inner boundary moved, not the outer one")
          (ok (= 400 (rattoon:region-width (first after)))
              "and the outer division is where it was"))
        (cf:inject-pointer-button compositor :left :released)
        (cf:inject-key compositor "Super_L" :released)))))

(deftest a-press-without-the-modifier-is-the-client-s
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 2)
    (let ((tree (split-two-ways compositor)))
      (cf:inject-pointer-motion compositor 400 300)
      (cf:inject-pointer-button compositor :left :pressed)
      (ok (null (cf:compositor-grab compositor))
          "no modifier, no drag")
      (ok (= 400 (rattoon:region-width (first (rattoon:region-leaves tree))))
          "and the boundary did not move")
      (cf:inject-pointer-button compositor :left :released))))

(deftest a-press-away-from-a-boundary-is-not-a-drag
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 2)
    (let ((tree (split-two-ways compositor)))
      (cf:inject-key compositor "Super_L" :pressed)
      (cf:inject-pointer-motion compositor 200 300)
      (cf:inject-pointer-button compositor :left :pressed)
      (ok (null (cf:compositor-grab compositor))
          "the modifier alone does not start a drag")
      (cf:inject-pointer-button compositor :left :released)
      (ok (= 400 (rattoon:region-width (first (rattoon:region-leaves tree))))
          "the division is untouched")
      (cf:inject-key compositor "Super_L" :released))))

(deftest end-grab-cancels-a-drag
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 2)
    (let ((tree (split-two-ways compositor)))
      (cf:inject-key compositor "Super_L" :pressed)
      (cf:inject-pointer-motion compositor 400 300)
      (cf:inject-pointer-button compositor :left :pressed)
      (cf:inject-pointer-motion compositor 450 300)
      (ok (= 450 (rattoon:region-width (first (rattoon:region-leaves tree))))
          "the drag had moved the boundary")
      (ok (rattoon:end-grab compositor) "the command ends it")
      (ok (null (cf:compositor-grab compositor)))
      (ok (= 450 (rattoon:region-width (first (rattoon:region-leaves tree))))
          "and the boundary keeps the place it reached")
      (cf:inject-pointer-button compositor :left :released)
      (cf:inject-key compositor "Super_L" :released))))

;;; ---------------------------------------------------------------------------
;;; Dragging a frame split, where the policy says a line exists
;;; ---------------------------------------------------------------------------

(defun dwindle-group (tree layout)
  "A group whose frames are TREE, laid out by LAYOUT, for the arithmetic tests."
  (let ((group (rattoon:make-workspace :name "1" :layout layout)))
    (setf (rattoon:workspace-frames group) tree)
    group))

(deftest a-layout-says-which-lines-a-pointer-may-drag
  (let* ((group (dwindle-group nil (rattoon:make-layout :dwindle)))
         (first (rattoon:make-frame))
         (second (rattoon:make-frame))
         (tree (rattoon:make-frame-split first second :direction :row :ratio 1/2)))
    (setf (rattoon:workspace-frames group) tree)
    (let ((lines (rattoon:layout-boundaries (rattoon:workspace-layout group)
                                            group 0 0 800 600)))
      (ok (= 1 (length lines)) "one split, one line")
      (ok (eq tree (getf (first lines) :target)) "the split the drag writes")
      (ok (eq :x (getf (first lines) :axis)) "a row split's line is vertical")
      (ok (= 400 (getf (first lines) :position)) "it is where the halves meet")
      (ok (= 600 (getf (first lines) :length)) "and runs the region's height")
      (ok (= 800 (getf (first lines) :extent)) "the span a drag divides"))))

(deftest a-layout-with-a-gap-puts-the-line-in-the-middle-of-it
  (let* ((group (dwindle-group nil (rattoon:make-layout :dwindle '(:gaps 10 :margin 0))))
         (tree (rattoon:make-frame-split (rattoon:make-frame) (rattoon:make-frame)
                                         :direction :row :ratio 1/2)))
    (setf (rattoon:workspace-frames group) tree)
    (let ((line (first (rattoon:layout-boundaries (rattoon:workspace-layout group)
                                                  group 0 0 800 600))))
      (ok (= 400 (getf line :position))
          "395 pixels of frame, 5 of gap, then the line")
      (ok (= 790 (getf line :extent))
          "the gap is not part of the space a ratio divides"))))

(deftest a-layout-that-does-not-divide-by-the-tree-has-no-lines
  (let ((group (dwindle-group (rattoon:make-frame) (rattoon:make-layout :master))))
    (ok (null (rattoon:layout-boundaries (rattoon:workspace-layout group)
                                         group 0 0 800 600))
        "master and stack tile by position, so there is no line to drag")))

(deftest super-drag-moves-a-dwindle-split
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 2)
    (let ((group (rattoon:current-workspace compositor)))
      (setf (rattoon:workspace-layout group)
            (rattoon:make-layout :dwindle))
      (multiple-value-bind (first-surface) (fake-window compositor)
        (multiple-value-bind (second-surface) (fake-window compositor)
          (declare (ignore second-surface))
          (let ((tree (rattoon:workspace-frames group)))
            (ok (typep tree 'rattoon:frame-split)
                "two windows under dwindle make a split")
            (ok (= 1/2 (rattoon:split-ratio tree))
                "and start an even one")
            (cf:inject-key compositor "Super_L" :pressed)
            (cf:inject-pointer-motion compositor 400 300)
            (ok (eq t (cf:inject-pointer-button compositor :left :pressed))
                "the press on the line is the compositor's")
            (ok (cf:compositor-grab compositor) "a grab owns the pointer")
            (cf:inject-pointer-motion compositor 500 300)
            (ok (<= 0.62 (rattoon:split-ratio tree) 0.63)
                "the tree's ratio followed the pointer")
            (let ((rects (rattoon:workspace-frame-rects group 0 0 800 600)))
              (ok (equal '(0 0) (node-position first-surface))
                  "the first window stayed at the origin")
              (ok (= 500 (fourth (first rects)))
                  "and its slot is as wide as the new ratio says")
              (ok (= 300 (fourth (second rects)))
                  "the other side takes what is left"))
            (cf:inject-pointer-button compositor :left :released)
            (ok (null (cf:compositor-grab compositor)) "the release ends the drag")
            (cf:inject-key compositor "Super_L" :released)))))))

(deftest a-press-on-a-divider-that-is-not-a-line-is-the-client-s
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 2)
    (setf (rattoon:workspace-layout (rattoon:current-workspace compositor))
          (rattoon:make-layout :monocle))
    (fake-window compositor)
    (fake-window compositor)
    (cf:inject-key compositor "Super_L" :pressed)
    (cf:inject-pointer-motion compositor 400 300)
    (cf:inject-pointer-button compositor :left :pressed)
    (ok (null (cf:compositor-grab compositor))
        "a policy that shows one frame has no line, so the press is the client's")
    (cf:inject-pointer-button compositor :left :released)
    (cf:inject-key compositor "Super_L" :released)))

;;; ---------------------------------------------------------------------------
;;; A master ratio and a column width are the group's own
;;; ---------------------------------------------------------------------------

(defun three-frame-group (layout name)
  "A group of three empty frames, laid out by LAYOUT, for the arithmetic tests."
  (let ((group (rattoon:make-workspace :name name :layout layout)))
    (setf (rattoon:workspace-frames group)
          (rattoon:make-frame-split
           (rattoon:make-frame)
           (rattoon:make-frame-split (rattoon:make-frame) (rattoon:make-frame)
                                     :direction :column :ratio 1/2)
           :direction :row :ratio 1/2))
    group))

(deftest a-master-ratio-and-count-are-a-groups-own
  (let* ((layout (rattoon:make-layout :master))
         (one (three-frame-group layout "1"))
         (two (three-frame-group layout "2")))
    (setf (rattoon:workspace-layout-setting one :master-ratio) 0.7)
    (setf (rattoon:workspace-layout-setting one :master-count) 2)
    (let ((one-rects (rattoon:layout-frame-rects layout one 0 0 800 600))
          (two-rects (rattoon:layout-frame-rects layout two 0 0 800 600)))
      (ok (= 560 (fourth (first one-rects)))
          "the group with a setting uses its own master ratio")
      (ok (= 300 (fifth (first one-rects)))
          "and its own count, which stacks two masters")
      (ok (= 440 (fourth (first two-rects)))
          "the other group of the same region keeps the layout's ratio")
      (ok (= 600 (fifth (first two-rects)))
          "and its single master"))))

(deftest the-master-divider-is-a-line-only-when-there-is-a-stack
  (let* ((layout (rattoon:make-layout :master))
         (group (three-frame-group layout "1"))
         (line (first (rattoon:layout-boundaries layout group 0 0 800 600))))
    (ok line "a master column and a stack are divided by one line")
    (ok (eq :master-ratio (getf line :kind)) "the drag writes the master ratio")
    (ok (eq group (getf line :target)) "on this group")
    (ok (= 440 (getf line :position)) "where the master column ends")
    (ok (= 800 (getf line :extent)) "across the region's width")
    (let ((single (rattoon:make-workspace :name "single" :layout layout)))
      (ok (null (rattoon:layout-boundaries layout single 0 0 800 600))
          "one frame has no stack, so there is nothing to divide"))))

(deftest a-scrolling-column-edge-is-a-line-only-when-two-columns-share-the-strip
  (let* ((layout (rattoon:make-layout :scrolling))
         (group (rattoon:make-workspace :name "1" :layout layout))
         (one (rattoon:make-frame))
         (two (rattoon:make-frame)))
    (setf (rattoon:workspace-frames group)
          (rattoon:make-frame-split one two :direction :row :ratio 1/2))
    (let ((line (first (rattoon:layout-boundaries layout group 0 0 800 600))))
      (ok line "two columns are divided by the first one's right edge")
      (ok (eq :column-width (getf line :kind)) "the drag writes the column width")
      (ok (eq group (getf line :target)) "on this group")
      (ok (= 400 (getf line :position)) "half the region, the default share"))
    (setf (rattoon:workspace-frames group)
          (rattoon:make-frame-split one two :direction :column :ratio 1/2))
    (ok (null (rattoon:layout-boundaries layout group 0 0 800 600))
        "a column split is one column, so the strip is not divided")))

(deftest super-drag-moves-the-master-divider
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 2)
    (let ((group (rattoon:current-workspace compositor)))
      (setf (rattoon:workspace-layout group) (rattoon:make-layout :master))
      (fake-window compositor)
      (fake-window compositor)
      (ok (= 440 (fourth (first (rattoon:workspace-frame-rects group 0 0 800 600))))
          "the master column is 55% of the region to start with")
      (cf:inject-key compositor "Super_L" :pressed)
      (cf:inject-pointer-motion compositor 440 300)
      (ok (eq t (cf:inject-pointer-button compositor :left :pressed))
          "the press on the master divider is the compositor's")
      (cf:inject-pointer-motion compositor 560 300)
      (let ((rects (rattoon:workspace-frame-rects group 0 0 800 600)))
        (ok (= 560 (fourth (first rects))) "the master column follows the pointer")
        (ok (= 240 (fourth (second rects))) "and the stack takes what is left"))
      (ok (<= 0.69 (rattoon:workspace-layout-setting group :master-ratio) 0.71)
          "the drag wrote the group's own setting, not the layout's")
      (cf:inject-pointer-button compositor :left :released)
      (ok (null (cf:compositor-grab compositor)) "the release ends the drag")
      (cf:inject-key compositor "Super_L" :released))))

(deftest super-drag-sets-a-scrolling-column-width
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 2)
    (let ((group (rattoon:current-workspace compositor)))
      (setf (rattoon:workspace-layout group) (rattoon:make-layout :scrolling))
      (fake-window compositor)
      (fake-window compositor)
      (ok (= 2 (length (rattoon:scrolling-columns (rattoon:workspace-frames group))))
          "two windows are two columns")
      (ok (= 400 (fourth (first (rattoon:workspace-frame-rects group 0 0 800 600))))
          "each column takes the default share")
      (cf:inject-key compositor "Super_L" :pressed)
      ;; The focused column is the second, at the right half; the line between the two
      ;; columns is its left edge, at 400, and dragging it left widens the column.
      (cf:inject-pointer-motion compositor 400 300)
      (ok (eq t (cf:inject-pointer-button compositor :left :pressed)))
      (cf:inject-pointer-motion compositor 300 300)
      (ok (= 500 (rattoon:workspace-layout-setting group :column-width))
          "the drag wrote the width in pixels")
      (ok (= 500 (fourth (first (rattoon:workspace-frame-rects group 0 0 800 600))))
          "and the column is that wide")
      (cf:inject-pointer-button compositor :left :released)
      (cf:inject-key compositor "Super_L" :released))))

;;; ---------------------------------------------------------------------------
;;; Column extents: a strip where a column is worth a third, or all of it
;;;
;;; The fractions are the configuration's (EXTENT-PRESETS, DEFAULT-EXTENT) and the choice
;;; is the columns', stored on its frames so it stays with the window the focus leaves.

(defun two-scrolling-columns (compositor &rest layout-options)
  "Give the current group a scrolling layout and map two windows as two columns.

COMPOSITOR is a headless session, and LAYOUT-OPTIONS are the layout's options.  Returns
the group and the frame of each column."
  (let ((group (rattoon:current-workspace compositor)))
    (setf (rattoon:workspace-layout group)
          (rattoon:make-layout :scrolling layout-options))
    (fake-window compositor)
    (fake-window compositor)
    (let ((frames (rattoon:container-frames (rattoon:workspace-frames group))))
      (values group (first frames) (second frames)))))

(deftest a-column-takes-the-extent-the-layout-names
  (with-rattoon (compositor :width 900 :height 600 :workspace-count 1)
    (multiple-value-bind (group) (two-scrolling-columns compositor :default-extent 1/3)
      (let ((rects (rattoon:workspace-frame-rects group 0 0 900 600)))
        (ok (= 2 (length rects)) "two windows are two columns")
        (ok (= 300 (fourth (first rects)))
            "a new column takes the default extent, a third of the region")
        (ok (= 300 (fourth (second rects))) "for every column that names none")
        (ok (and (= 0 (second (first rects)))
                 (= 300 (second (second rects))))
            "and both columns fit, so they lay out left to right from the edge")))))

(deftest a-column-s-own-extent-outranks-the-layout-s-default
  (with-rattoon (compositor :width 900 :height 600 :workspace-count 1)
    (multiple-value-bind (group first) (two-scrolling-columns compositor :default-extent 1/3)
      (setf (rattoon:frame-extent first) 2/3)
      (let ((rects (rattoon:workspace-frame-rects group 0 0 900 600)))
        (ok (= 600 (fourth (first rects)))
            "the column that chose two thirds keeps them")
        (ok (= 300 (fourth (second rects)))
            "while its neighbour still takes the default")
        (ok (= 600 (second (second rects)))
            "and the wide column is on the left, with the focused one beside it")))))

(deftest a-new-scrolling-column-opens-beside-the-one-before-it
  ;; A half-width column's strip fills the screen from the left: the first window takes
  ;; the left half, the second the right, and a third pushes the second left while the
  ;; first goes off the left edge (D248).
  (with-rattoon (compositor :width 900 :height 600 :workspace-count 1)
    (let ((group (rattoon:current-workspace compositor)))
      (setf (rattoon:workspace-layout group)
            (rattoon:make-layout :scrolling (list :default-extent 1/2)))
      (multiple-value-bind (first) (fake-window compositor)
        (ok (= 0 (first (node-position first)))
            "the first window takes the left half")
        (multiple-value-bind (second) (fake-window compositor)
          (ok (and (= 0 (first (node-position first)))
                   (= 450 (first (node-position second))))
              "the second opens in the right half, beside the first")
          (multiple-value-bind (third) (fake-window compositor)
            (ok (and (= 0 (first (node-position second)))
                     (= 450 (first (node-position third))))
                "a third pushes the second to the left half and takes the right")
            (ok (= -450 (first (node-position first)))
                "and the first goes off the left edge")))))))

(deftest a-focus-change-scrolls-a-scrolling-strip
  ;; The strip's geometry follows the focus, so a focus change has to lay the group out:
  ;; the chrome is drawn from the layout's rectangles, so without the layout a new focus
  ;; moved the frames to the new offset and left the clients at the old one -- the
  ;; unfocused window drawn inside the focused frame, and an empty frame beside it (D247).
  (with-rattoon (compositor :width 900 :height 600 :workspace-count 1)
    (multiple-value-bind (group first-frame second-frame)
        (two-scrolling-columns compositor :default-extent 2/3)
      (let ((first (rattoon:frame-shown-client first-frame))
            (second (rattoon:frame-shown-client second-frame)))
        (ok (eq second (rattoon:workspace-focused group))
            "the second column starts focused")
        (ok (and (= 300 (first (node-position second)))
                 (= -300 (first (node-position first))))
            "so the strip is scrolled to put the second column at the right edge")
        (ok (eq first (rattoon:focus-window :direction :previous
                                            :compositor compositor))
            "moving the focus left lands on the first column")
        (ok (and (= 0 (first (node-position first)))
                 (= 600 (first (node-position second))))
            "and the windows move with the strip, not only their frames")))))

(deftest a-click-scrolls-a-scrolling-strip
  ;; A click focuses through the framework's click-to-focus, not a command, so the strip
  ;; is laid out where every press passes: the clicked column scrolls to the right edge
  ;; and its neighbour's window goes with it (D247).
  (with-rattoon (compositor :width 900 :height 600 :workspace-count 1)
    (multiple-value-bind (group first-frame second-frame)
        (two-scrolling-columns compositor :default-extent 2/3)
      (let ((first (rattoon:frame-shown-client first-frame))
            (second (rattoon:frame-shown-client second-frame)))
        (rattoon:focus-window :direction :previous :compositor compositor)
        (ok (and (= 0 (first (node-position first)))
                 (= 600 (first (node-position second))))
            "the first column is at the edge and the second is beside it")
        ;; The fake windows carry a 200x150 buffer, so the press lands inside the
        ;; second column's own pixels (600..800 x 0..150).
        (cf:inject-pointer-motion compositor 650 50)
        (cf:inject-pointer-button compositor :left :pressed)
        (cf:inject-pointer-button compositor :left :released)
        (ok (eq second (rattoon:workspace-focused group))
            "a click on the second column focuses it")
        (ok (and (= 300 (first (node-position second)))
                 (= -300 (first (node-position first))))
            "and the strip scrolls to put the clicked column at the right edge")))))

(deftest switching-a-group-to-floating-leaves-its-windows-where-they-are
  ;; Converting a tiling group into a floating one frees the windows; it must not move
  ;; them.  A tiling layout keeps no FRAME-RECT, so without recording the rectangles in
  ;; force the floating layout cascades every window from the corner (D249).
  (with-rattoon (compositor :width 1000 :height 600 :workspace-count 1)
    (let ((group (rattoon:current-workspace compositor)))
      (rattoon:set-layout :master :group group :compositor compositor)
      (fake-window compositor)
      (fake-window compositor)
      (fake-window compositor)
      (let ((before (mapcar #'rest (rattoon:workspace-frame-rects group 0 0 1000 600))))
        (ok (eq :floating (rattoon:layout-name
                           (rattoon:set-layout :floating :group group
                                               :compositor compositor)))
            "the group now runs the floating layout")
        (ok (equal before
                   (mapcar #'rest (rattoon:workspace-frame-rects group 0 0 1000 600)))
            "and each window is still in the rectangle the master layout gave it")))))

(deftest a-raised-window-carries-its-decoration-with-it
  ;; Focusing a window raises its client node to the top of the stack.  Its background,
  ;; title and border have to travel with it: left behind, overlapping windows show one
  ;; frame's chrome around another frame's pixels (D249).
  (with-rattoon (compositor :width 1000 :height 600)
    (fake-window compositor)
    (let ((middle (fake-window compositor)))
      (fake-window compositor)
      (rattoon:apply-layout compositor)
      (let* ((group (rattoon:current-workspace compositor))
             (focused (rattoon:focus-window :direction :previous
                                            :compositor compositor)))
        (ok (eq middle focused) "the middle window takes the keyboard")
        (let* ((scene (cf:compositor-scene compositor))
               (children (scene:node-children (scene:scene-root scene)))
               (block-of
                 (lambda (frame)
                   (let* ((deco (rattoon::frame-decoration-nodes frame))
                          (client (rattoon::frame-shown-client frame)))
                     (mapcar (lambda (node) (position node children))
                             (list (rattoon::frame-decoration-nodes-background deco)
                                   (rattoon::frame-decoration-nodes-title deco)
                                   (rattoon::frame-decoration-nodes-highlight deco)
                                   (cf:surface-scene-node client)
                                   (rattoon::frame-decoration-nodes-border deco)))))))
          (dolist (frame (rattoon:container-frames
                          (rattoon:workspace-frames group)))
            (let ((block (funcall block-of frame)))
              (ok (and (every #'identity block)
                       (equal block
                              (loop for i from (first block) below (+ (first block) 5)
                                    collect i)))
                  "every frame's chrome and border surround its client in the stack")))
          (let ((middle-client (cf:surface-scene-node middle)))
            (ok (> (position middle-client children)
                   (apply #'max
                          (loop for window in (rattoon:workspace-windows group)
                                unless (eq window middle)
                                  collect (position (cf:surface-scene-node window)
                                                    children))))
                "and the focused window's client is above the other clients")))))))

(deftest cycling-the-extent-steps-through-the-presets
  (with-rattoon (compositor :width 900 :height 600 :workspace-count 1)
    (multiple-value-bind (group first second)
        (two-scrolling-columns compositor :default-extent 1/3)
      (declare (ignore first))
      (ok (eq second (rattoon:scrolling-focused-frame group))
          "the second column has the focus, so it is the one that changes")
      (ok (= 0.5 (rattoon:cycle-extent :compositor compositor))
          "the next preset after the default third")
      (ok (= 450 (fourth (second (rattoon:workspace-frame-rects group 0 0 900 600))))
          "the column is half the region now")
      (ok (= (float 2/3) (rattoon:cycle-extent :compositor compositor)))
      (ok (= 1.0 (rattoon:cycle-extent :compositor compositor))
          "the whole region is the last preset")
      (ok (= 900 (fourth (second (rattoon:workspace-frame-rects group 0 0 900 600))))
          "and the column is as wide as the region")
      (ok (= (float 1/3) (rattoon:cycle-extent :compositor compositor))
          "and the next press wraps to the first")
      (ok (= (float 1) (rattoon:cycle-extent :direction :previous :compositor compositor))
          "stepping back from the first preset wraps to the last"))))

(deftest an-extent-can-be-chosen-outright
  (with-rattoon (compositor :width 900 :height 600 :workspace-count 1)
    (multiple-value-bind (group) (two-scrolling-columns compositor)
      (ok (= 0.25 (rattoon:set-extent 1/4 :compositor compositor)))
      (ok (= 225 (fourth (second (rattoon:workspace-frame-rects group 0 0 900 600))))
          "the focused column is the fraction it was given")
      (ok (handler-case (progn (rattoon:set-extent 2 :compositor compositor) nil)
            (error () t))
          "a column wider than its region is refused")
      (ok (handler-case (progn (rattoon:set-extent 0 :compositor compositor) nil)
            (error () t))
          "and so is a column with no width at all"))))

(deftest a-layout-that-does-not-scroll-has-no-extent-to-cycle
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 1)
    (let ((group (rattoon:current-workspace compositor)))
      (setf (rattoon:workspace-layout group) (rattoon:make-layout :master))
      (fake-window compositor)
      (ok (null (rattoon:cycle-extent :compositor compositor))
          "a master layout answers nothing rather than failing a key"))))

;;; ---------------------------------------------------------------------------
;;; A modifier and the wheel
;;;
;;; The binding is a key binding under a scroll's name, so the table, the reload diff and
;;; the command checker are the ones the key map already uses; what is new is that one
;;; gesture is one command, and that an ordinary scroll is still the client's.

(deftest a-modifier-and-the-wheel-is-a-command
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 3)
    (let ((calls 0))
      (cf:add-keybinding compositor "ScrollDown" (lambda () (incf calls))
                         :modifiers input:+modifier-mod4+)
      (ok (null (cf:inject-pointer-axis compositor :vertical 120))
          "with no modifier the scroll belongs to the window")
      (ok (zerop calls))
      (cf:inject-key compositor "Super_L" :pressed)
      (ok (eq t (cf:inject-pointer-axis compositor :vertical 120))
          "with the modifier it is the compositor's")
      (ok (= 1 calls) "and the command ran")
      (ok (eq t (cf:inject-pointer-axis compositor :vertical 120))
          "a second event in the same gesture is still consumed")
      (ok (= 1 calls) "but the command runs once per gesture")
      (setf (rattoon:compositor-scroll-binding-until compositor) 0d0)
      (ok (eq t (cf:inject-pointer-axis compositor :vertical 120)))
      (ok (= 2 calls) "once the cooldown is over, the next event is another step")
      (cf:inject-key compositor "Super_L" :released)
      (ok (null (cf:inject-pointer-axis compositor :horizontal 120))
          "a direction nothing is bound to is the client's"))))

(deftest the-wheel-s-direction-picks-the-binding
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 3)
    (let ((seen '()))
      (setf (rattoon:compositor-scroll-binding-interval compositor) 0d0)
      (dolist (name '("ScrollUp" "ScrollDown" "ScrollLeft" "ScrollRight"))
        (cf:add-keybinding compositor name (lambda () (push name seen))
                           :modifiers input:+modifier-mod4+))
      (cf:inject-key compositor "Super_L" :pressed)
      (cf:inject-pointer-axis compositor :vertical -120)
      (cf:inject-pointer-axis compositor :vertical 120)
      (cf:inject-pointer-axis compositor :horizontal -120)
      (cf:inject-pointer-axis compositor :horizontal 120)
      (cf:inject-key compositor "Super_L" :released)
      (ok (equal '("ScrollRight" "ScrollLeft" "ScrollDown" "ScrollUp")
                 seen)
          "down and right are the positive axis values, as wl_pointer means them"))))

(deftest a-scroll-binding-can-switch-the-groups
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 3)
    (apply-rule-config compositor
                       "(define-key \"Super+ScrollDown\" (switch-workspace :next))
(define-key \"Super+ScrollUp\" (switch-workspace :previous))")
    (setf (rattoon:compositor-scroll-binding-interval compositor) 0d0)
    (ok (string= "1" (current-group-name compositor)))
    (cf:inject-key compositor "Super_L" :pressed)
    (cf:inject-pointer-axis compositor :vertical 120)
    (ok (string= "2" (current-group-name compositor))
        "a notch down shows the next group")
    (cf:inject-pointer-axis compositor :vertical -120)
    (ok (string= "1" (current-group-name compositor))
        "and a notch up the one before it")
    (cf:inject-key compositor "Super_L" :released)
    (cf:inject-pointer-axis compositor :vertical 120)
    (ok (string= "1" (current-group-name compositor))
        "while an ordinary scroll leaves the groups alone")))

(deftest a-config-binding-can-walk-the-windows
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 2)
    (let* ((directory (make-test-directory))
           (path (merge-pathnames "bindings.lisp" directory)))
      (unwind-protect
           (progn
             (with-open-file (stream path :direction :output :if-exists :supersede
                                          :if-does-not-exist :create)
               (write-string "(define-key \"Super+n\" (focus-window :direction :next))" stream))
             (multiple-value-bind (first-surface) (fake-window compositor)
               (multiple-value-bind (second-surface) (fake-window compositor)
                 (let ((group (rattoon:current-workspace compositor)))
                   (rattoon.init:load-config compositor path)
                   (ok (eq second-surface (rattoon:workspace-focused group))
                       "the second window has the keyboard")
                   (cf:inject-key compositor "Super_L" :pressed)
                   (ok (eq t (cf:inject-key compositor "n" :pressed))
                       "the binding consumed the key")
                   (cf:inject-key compositor "n" :released)
                   (cf:inject-key compositor "Super_L" :released)
                   (ok (eq first-surface (rattoon:workspace-focused group))
                       "and the command moved the focus to the other window")))))
        (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t))))))

(deftest a-key-can-widen-the-master-column
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 2)
    (let ((group (rattoon:current-workspace compositor)))
      (setf (rattoon:workspace-layout group) (rattoon:make-layout :master))
      (fake-window compositor)
      (fake-window compositor)
      (ok (<= 0.54 (rattoon:adjust-master-ratio 0.1 :compositor compositor) 0.66)
          "the ratio moves by the delta")
      (ok (= 520 (fourth (first (rattoon:workspace-frame-rects group 0 0 800 600))))
          "and the master column is laid out wider")
      (ok (<= 0.09 (rattoon:adjust-master-ratio -0.9 :compositor compositor) 0.11)
          "a delta past the range clamps at 0.1")
      (ok (<= 0.09 (rattoon:workspace-layout-setting group :master-ratio) 0.11)
          "the value is the group's own setting"))))

(deftest a-key-can-widen-a-scrolling-column
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 2)
    (let ((group (rattoon:current-workspace compositor)))
      (setf (rattoon:workspace-layout group) (rattoon:make-layout :scrolling))
      (fake-window compositor)
      (fake-window compositor)
      (ok (= 500 (rattoon:resize-column 100 :compositor compositor))
          "the default column width is half the region, plus the delta")
      (ok (= 500 (rattoon:workspace-layout-setting group :column-width))
          "stored as the group's own setting")
      (ok (= 100 (rattoon:resize-column -400 :compositor compositor))
          "and a narrow drag stops at a tenth of the region"))))

(deftest a-key-can-consume-and-expel-a-scrolling-column
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 2)
    (let ((group (rattoon:current-workspace compositor)))
      (setf (rattoon:workspace-layout group) (rattoon:make-layout :scrolling))
      (fake-window compositor)
      (fake-window compositor)
      (ok (= 2 (length (rattoon:scrolling-columns (rattoon:workspace-frames group))))
          "two windows are two columns")
      (ok (rattoon:consume-frame :compositor compositor)
          "the focused column is consumed into the one before it")
      (let ((columns (rattoon:scrolling-columns (rattoon:workspace-frames group))))
        (ok (= 1 (length columns)) "the strip is one column now")
        (ok (= 2 (length (first columns))) "with both frames stacked in it"))
      (ok (rattoon:expel-frame :compositor compositor)
          "and the focused frame is expelled again")
      (ok (= 2 (length (rattoon:scrolling-columns (rattoon:workspace-frames group))))
          "back to two columns"))))

;;; ---------------------------------------------------------------------------
;;; Window rules, and a window that floats over its group
;;; ---------------------------------------------------------------------------
;;
;; A rule is matched when a window maps, and it decides where the window goes.  The
;; tests use the same faked toplevels as the placement tests, with the app id and title
;; a real client would set, because a rule that matches nothing is invisible and a rule
;; that matches the wrong window is the failure worth catching.

(defun apply-rule-config (compositor text)
  "Load TEXT as a configuration into COMPOSITOR and return COMPOSITOR."
  (let* ((directory (make-test-directory))
         (path (merge-pathnames "init.lisp" directory)))
    (unwind-protect
         (progn
           (with-open-file (stream path :direction :output :if-exists :supersede
                                        :if-does-not-exist :create)
             (write-string text stream))
           (rattoon.init:load-config compositor path))
      (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))))

(defun current-group-name (compositor)
  "The name of the group the focused region is showing."
  (and (rattoon:current-workspace compositor)
       (rattoon:workspace-name (rattoon:current-workspace compositor))))

(deftest a-rule-sends-a-window-to-the-region-and-group-it-names
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor
                       "(define-region \"left\" :groups '(\"main\"))
(define-region \"right\" :groups '(\"chat\"))
(define-split :row 1/2 \"left\" \"right\")
(add-window-rule :app-id \"chatty\" :region \"right\" :workspace \"chat\")")
    (let ((left (first (rattoon:screens compositor)))
          (right (second (rattoon:screens compositor))))
      (ok (eq left (rattoon:current-region compositor))
          "the left region has the keyboard before the launch")
      (multiple-value-bind (surface) (fake-window compositor :app-id "chatty")
        (ok (eq right (rattoon:current-region compositor))
            "the rule moved the window to the region it names")
        (ok (equal (list surface)
                   (rattoon:workspace-windows (rattoon:region-group right "chat")))
            "and into that region's named group")
        (ok (null (rattoon:workspace-windows (rattoon:region-group left "main")))
            "while the region that had the focus stayed empty")))))

(deftest a-rule-names-the-group-a-window-joins
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 3)
    (apply-rule-config compositor "(add-window-rule :app-id \"editor\" :workspace \"2\")")
    (multiple-value-bind (surface) (fake-window compositor :app-id "editor")
      (ok (string= "2" (current-group-name compositor))
          "the group the rule names is shown")
      (ok (member surface
                  (rattoon:workspace-windows
                   (rattoon:workspace-named "2" compositor))
                  :test #'eq)
          "and holds the window"))))

(deftest the-first-matching-rule-wins
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 3)
    (apply-rule-config compositor
                       "(add-window-rule :app-id \"editor\" :workspace \"2\")
(add-window-rule :title \"Save\" :workspace \"3\")")
    (fake-window compositor :app-id "editor" :title "Save")
    (ok (string= "2" (current-group-name compositor))
        "a window both rules name goes where the earlier one says")))

(deftest a-window-no-rule-names-goes-where-it-always-did
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 3)
    (apply-rule-config compositor "(add-window-rule :app-id \"other\" :workspace \"3\")")
    (fake-window compositor :app-id "editor")
    (ok (string= "1" (current-group-name compositor))
        "a window no rule names lands in the group that had the focus")))

(deftest a-rule-can-float-a-window-over-the-group
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 2)
    (apply-rule-config compositor "(add-window-rule :app-id \"dialog\" :float t)")
    (fake-window compositor :app-id "editor")
    (multiple-value-bind (surface) (fake-window compositor :app-id "dialog")
      (let* ((group (rattoon:current-workspace compositor))
             (floating (rattoon:workspace-floating-frames group)))
        (ok (= 1 (length floating)) "the rule made one floating frame")
        (ok (eq surface (rattoon:frame-shown-client (first floating)))
            "holding the window the rule named")
        (ok (= 1 (length (rattoon:workspace-tiled-frames group)))
            "beside the one tile the group already had")
        (ok (equal '(300 225) (node-position surface))
            "in the middle of the region, over the tile rather than given a share of it")
        (ok (equal '(300 225 200 150) (rattoon:frame-rect (first floating)))
            "sized to what the client asked for, in the middle of the region")
        (ok (scene:node-visible-p (cf:surface-scene-node surface))
            "and on screen")))))

(deftest a-second-floating-window-steps-away-from-the-middle
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(add-window-rule :app-id \"dialog\" :float t)")
    (fake-window compositor :app-id "dialog" :width 200 :height 150)
    (fake-window compositor :app-id "dialog" :width 200 :height 150)
    (let ((frames (rattoon:workspace-floating-frames
                   (rattoon:current-workspace compositor))))
      (ok (= 2 (length frames)) "both dialogs float over the group")
      (ok (equal '(300 225 200 150) (rattoon:frame-rect (first frames)))
          "the first is centred")
      (ok (equal '(332 257 200 150) (rattoon:frame-rect (second frames)))
          "and the second steps away from the middle, so neither hides the other"))))

(deftest a-rule-that-floats-an-open-window-takes-it-out-of-the-stack
  (with-rattoon (compositor :width 800 :height 600)
    (multiple-value-bind (surface) (fake-window compositor :app-id "editor")
      (let ((group (rattoon:current-workspace compositor)))
        (ok (= 1 (length (rattoon:workspace-tiled-frames group)))
            "the window is in a tile to begin with")
        (apply-rule-config compositor
                           "(add-window-rule :app-id \"editor\" :float t :reapply t)")
        (let ((floating (rattoon:workspace-floating-frames group)))
          (ok (= 1 (length floating)) "the reapply rule made a floating frame")
          (ok (eq surface (rattoon:frame-shown-client (first floating)))
              "holding the window that was already on screen")
          (ok (= 1 (length (rattoon:workspace-tiled-frames group)))
              "and the tile it left is the empty one the group keeps")
          (ok (equal (list surface) (rattoon:workspace-windows group))
              "the group holds it once, not once in each"))))))

(deftest a-rule-gives-its-layout-to-the-destination-group
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 2)
    (apply-rule-config compositor
                       "(add-window-rule :app-id \"pic\" :workspace \"2\" :layout :dwindle)")
    (multiple-value-bind (surface) (fake-window compositor :app-id "pic")
      (let ((group (rattoon:workspace-named "2" compositor)))
        (ok (eq :dwindle (rattoon:layout-name (rattoon:workspace-layout group)))
            "the group the rule names got the rule's layout")
        (ok (member surface (rattoon:workspace-windows group) :test #'eq)
            "and the window is arranged by it")))))

(deftest a-rule-that-names-no-known-region-still-places-the-window
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 3)
    (apply-rule-config compositor
                       "(add-window-rule :app-id \"lost\" :region \"nowhere\" :workspace \"2\")")
    (fake-window compositor :app-id "lost")
    (ok (string= "2" (current-group-name compositor))
        "the group part of the rule still applies to the focused region")))

(deftest applying-a-configuration-replaces-the-rules
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 3)
    (apply-rule-config compositor "(add-window-rule :app-id \"editor\" :workspace \"2\")")
    (ok (= 1 (length (rattoon:compositor-rules compositor)))
        "the applied rule is remembered on the compositor")
    (rattoon::begin-configuration compositor)
    (ok (null (rattoon:compositor-rules compositor))
        "a configuration with no rules leaves none behind")
    (fake-window compositor :app-id "editor")
    (ok (string= "1" (current-group-name compositor))
        "so the window goes where it did before the rule existed")))

(deftest a-client-moved-between-frames-keeps-one-slot
  (with-rattoon (compositor :width 800 :height 600)
    (let ((group (rattoon:current-workspace compositor))
          (region (rattoon:current-region compositor)))
      (multiple-value-bind (first) (fake-window compositor)
        (multiple-value-bind (second) (fake-window compositor)
          (let ((first-frame (rattoon:workspace-frame-of group first))
                (second-frame (rattoon:workspace-frame-of group second)))
            (ok (not (eq first-frame second-frame)) "two windows, two frames")
            (rattoon:assign-client :client first :region region :group group
                                   :frame second-frame :compositor compositor)
            (ok (eq second-frame (rattoon:workspace-frame-of group first))
                "the moved window is in the frame it was dropped in")
            (ok (null (rattoon:frame-stack first-frame))
                "the frame it left is empty")
            (ok (null (member first-frame
                              (rattoon:container-frames
                               (rattoon:workspace-frames group))
                              :test #'eq))
                "and it is not left behind in the tree")))))))

(deftest a-client-can-be-dropped-into-a-floating-frame
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(add-window-rule :app-id \"dialog\" :float t)")
    (let ((group (rattoon:current-workspace compositor))
          (region (rattoon:current-region compositor)))
      (multiple-value-bind (tiled) (fake-window compositor :app-id "editor")
        (multiple-value-bind (dialog) (fake-window compositor :app-id "dialog")
          (let ((floating (first (rattoon:workspace-floating-frames group))))
            (ok (eq dialog (rattoon:frame-shown-client floating))
                "the floating frame holds the window that floated")
            (rattoon:assign-client :client tiled :region region :group group
                                   :frame floating :compositor compositor)
            (ok (equal (list dialog tiled) (rattoon:frame-stack floating))
                "a client dropped on it joins as a tab")
            (ok (null (rattoon:container-frame-of
                       (rattoon:workspace-frames group) tiled))
                "and leaves the tiled tree")
            (ok (= 1 (length (rattoon:workspace-tiled-frames group)))
                "which keeps its one empty frame for the next launch")))))))

;;; ---------------------------------------------------------------------------
;;; Moving and resizing a floating window
;;; ---------------------------------------------------------------------------
;;
;; Super and the left button make the same gesture that drags a boundary; on a
;; floating window the press lands inside the rectangle rather than on a line, so the
;; window moves, and on an edge or corner it resizes.  The floating window's size is
;; the client's, so the first rectangle comes from the buffer it committed.

(defun launch-a-floating-window (compositor &key (width 200) (height 150))
  "Launch a window the rules float, and return (values SURFACE FRAME TOPLEVEL).

WIDTH and HEIGHT are the size the client asks for."
  (multiple-value-bind (surface node toplevel) (fake-window compositor :app-id "dialog"
                                                             :width width
                                                             :height height)
    (declare (ignore node))
    (values surface
            (first (rattoon:workspace-floating-frames
                    (rattoon:current-workspace compositor)))
            toplevel)))

(deftest a-floating-window-starts-at-the-size-its-client-asked-for
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(add-window-rule :app-id \"dialog\" :float t)")
    (multiple-value-bind (surface frame) (launch-a-floating-window compositor
                                                                    :width 320 :height 240)
      (ok (equal '(240 180 320 240) (rattoon:frame-rect frame))
          "the frame is the client's own size, centred in the region")
      (ok (equal '(240 180) (node-position surface))
          "and the window is drawn there"))))

(deftest a-floating-window-is-dragged-with-super-and-the-left-button
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(add-window-rule :app-id \"dialog\" :float t)")
    (multiple-value-bind (surface frame) (launch-a-floating-window compositor)
      (cf:inject-key compositor "Super_L" :pressed)
      (cf:inject-pointer-motion compositor 400 300)
      (ok (eq t (cf:inject-pointer-button compositor :left :pressed))
          "a press inside the window starts a drag")
      (cf:inject-pointer-motion compositor 450 325)
      (ok (equal '(350 250 200 150) (rattoon:frame-rect frame))
          "the rectangle follows the pointer's movement")
      (ok (equal '(350 250) (node-position surface))
          "and the window is drawn where the rectangle says")
      (cf:inject-pointer-button compositor :left :released)
      (cf:inject-key compositor "Super_L" :released)
      (ok (null (cf:compositor-grab compositor)) "the release ends the drag")
      (cf:inject-pointer-motion compositor 400 400)
      (ok (equal '(350 250 200 150) (rattoon:frame-rect frame))
          "and a later motion does not move it"))))

(deftest a-floating-window-is-resized-from-its-corner
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(add-window-rule :app-id \"dialog\" :float t)")
    (multiple-value-bind (surface frame) (launch-a-floating-window compositor)
      (cf:inject-key compositor "Super_L" :pressed)
      (cf:inject-pointer-motion compositor 498 373)
      (cf:inject-pointer-button compositor :left :pressed)
      (cf:inject-pointer-motion compositor 600 475)
      (ok (equal '(300 225 302 252) (rattoon:frame-rect frame))
          "the bottom-right corner follows the pointer")
      (ok (equal '(300 225) (node-position surface)) "the opposite corner stayed put")
      (cf:inject-pointer-button compositor :left :released)
      (cf:inject-key compositor "Super_L" :released))))

(deftest a-floating-window-resized-from-the-left-edge-keeps-its-right-edge
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(add-window-rule :app-id \"dialog\" :float t)")
    (multiple-value-bind (surface frame) (launch-a-floating-window compositor)
      (declare (ignore surface))
      (cf:inject-key compositor "Super_L" :pressed)
      (cf:inject-pointer-motion compositor 302 300)
      (cf:inject-pointer-button compositor :left :pressed)
      (cf:inject-pointer-motion compositor 350 300)
      (ok (equal '(348 225 152 150) (rattoon:frame-rect frame))
          "the left edge moves while the right edge stays where it was")
      (cf:inject-pointer-button compositor :left :released)
      (cf:inject-key compositor "Super_L" :released))))

(deftest a-floating-window-cannot-be-dragged-out-of-the-region
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(add-window-rule :app-id \"dialog\" :float t)")
    (multiple-value-bind (surface frame) (launch-a-floating-window compositor)
      (declare (ignore surface))
      (cf:inject-key compositor "Super_L" :pressed)
      (cf:inject-pointer-motion compositor 400 300)
      (cf:inject-pointer-button compositor :left :pressed)
      (cf:inject-pointer-motion compositor 900 700)
      (ok (equal '(600 450 200 150) (rattoon:frame-rect frame))
          "the far edge stops at the region's")
      (cf:inject-pointer-motion compositor 0 0)
      (ok (equal '(0 0 200 150) (rattoon:frame-rect frame))
          "and the near corner at the region's origin")
      (cf:inject-pointer-button compositor :left :released)
      (cf:inject-key compositor "Super_L" :released))))

(deftest a-press-on-a-floating-window-without-the-modifier-is-the-clients
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(add-window-rule :app-id \"dialog\" :float t)")
    (multiple-value-bind (surface frame) (launch-a-floating-window compositor)
      (cf:inject-pointer-motion compositor 400 300)
      (cf:inject-pointer-button compositor :left :pressed)
      (ok (null (cf:compositor-grab compositor)) "no drag started")
      (cf:inject-pointer-motion compositor 450 325)
      (ok (equal '(300 225 200 150) (rattoon:frame-rect frame))
          "the window did not move")
      (ok (eq surface (first (cf:compositor-focus-stack compositor)))
          "the click focused the window, as before")
      (cf:inject-pointer-button compositor :left :released))))

(deftest a-window-in-a-floating-layout-is-dragged-with-super-and-the-left-button
  ;; The :floating layout leaves frames in the group's tree but draws each at its own
  ;; rectangle.  Dragging one has to treat those frames as free too, not only the frames
  ;; in WORKSPACE-FLOATING-FRAMES, or switching a workspace to floating gives windows
  ;; that look loose and cannot be moved (D249's walk).
  (with-rattoon (compositor :width 1000 :height 600 :workspace-count 1)
    (let ((group (rattoon:current-workspace compositor)))
      (fake-window compositor)
      (multiple-value-bind (second) (fake-window compositor)
        (declare (ignore second))
        (rattoon:set-layout :floating :group group :compositor compositor)
        (let* ((frame (rattoon:window-frame (first (rattoon:workspace-windows group))
                                            compositor))
               (rect (rest (find frame (rattoon:workspace-frame-rects group 0 0 1000 600)
                                 :key #'first :test #'eq))))
          (cf:inject-key compositor "Super_L" :pressed)
          (cf:inject-pointer-motion compositor
                                    (+ (first rect) (floor (third rect) 2))
                                    (+ (second rect) (floor (fourth rect) 2)))
          (ok (eq t (cf:inject-pointer-button compositor :left :pressed))
              "a press inside a floating-layout window starts a drag")
          (cf:inject-pointer-motion compositor
                                    (+ (first rect) (floor (third rect) 2) 50)
                                    (+ (second rect) (floor (fourth rect) 2)))
          (ok (equal (list (+ (first rect) 50) (second rect)
                           (third rect) (fourth rect))
                     (rattoon:frame-rect frame))
              "and the window follows the pointer")
          (cf:inject-pointer-button compositor :left :released)
          (cf:inject-key compositor "Super_L" :released)
          (ok (null (cf:compositor-grab compositor)) "the release ends the drag"))))))

(deftest a-floating-layout-window-is-nudged-from-where-it-is-drawn
  ;; A frame that joined a :floating layout with no remembered rectangle is cascaded on
  ;; screen.  A key nudge has to start from that drawn rectangle instead of doing nothing
  ;; because FRAME-RECT is still NIL.
  (with-rattoon (compositor :width 1000 :height 600 :workspace-count 1)
    (let ((group (rattoon:current-workspace compositor)))
      (rattoon:set-layout :floating :group group :compositor compositor)
      (fake-window compositor)
      (let* ((frame (first (rattoon:container-frames (rattoon:workspace-frames group))))
             (drawn (rest (find frame (rattoon:workspace-frame-rects group 0 0 1000 600)
                                :key #'first :test #'eq))))
        (ok (null (rattoon:frame-rect frame)) "the frame starts with no rectangle of its own")
        (ok (equal (list (+ (first drawn) 10) (second drawn)
                         (third drawn) (fourth drawn))
                   (rattoon:move-floating :right :step 10 :snap nil
                                          :compositor compositor))
            "the nudge moves it from the rectangle the layout draws")))))

(deftest a-floating-window-is-dragged-by-its-title-bar-without-the-modifier
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(set-decoration :border-width 2 :bar :always :bar-height 26)
(add-window-rule :app-id \"dialog\" :float t)")
    (multiple-value-bind (surface frame) (launch-a-floating-window compositor)
      (declare (ignore surface))
      ;; The frame is (300 225 200 150); its bar is (302 227 196 26).
      (cf:inject-pointer-motion compositor 400 240)
      (ok (eq t (cf:inject-pointer-button compositor :left :pressed))
          "a bare press on the title bar is the compositor's")
      (ok (not (null (cf:compositor-grab compositor))) "and starts a move grab")
      (cf:inject-pointer-motion compositor 450 265)
      (ok (equal '(350 250 200 150) (rattoon:frame-rect frame))
          "the window follows the pointer from its bar")
      (cf:inject-pointer-button compositor :left :released)
      (ok (null (cf:compositor-grab compositor)) "the release ends the drag"))))

(deftest a-floating-window-resizes-from-its-border-without-the-modifier
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(set-decoration :border-width 2 :bar :always :bar-height 26)
(add-window-rule :app-id \"dialog\" :float t)")
    (multiple-value-bind (surface frame) (launch-a-floating-window compositor)
      (declare (ignore surface))
      ;; The frame is (300 225 200 150); its left border is at x = 300, below the bar.
      (cf:inject-pointer-motion compositor 300 300)
      (cf:inject-pointer-button compositor :left :pressed)
      (cf:inject-pointer-motion compositor 350 300)
      (ok (equal '(350 225 150 150) (rattoon:frame-rect frame))
          "the left border moves while the right edge stays put")
      (cf:inject-pointer-button compositor :left :released))))

(deftest clicking-a-title-bar-focuses-and-raises-the-window
  ;; The bar is chrome the compositor drew, but its nodes are not hit-testable, so the
  ;; framework's press path found no surface there and the click did nothing.  A bar
  ;; press has to choose its frame the way a tab does.
  (with-rattoon (compositor :width 1000 :height 600)
    (apply-rule-config compositor "(set-decoration :border-width 2 :bar :always :bar-height 26)")
    (let* ((group (rattoon:current-workspace compositor))
           (first (fake-window compositor :title "first")))
      (multiple-value-bind (second) (fake-window compositor :title "second")
        (declare (ignore second))
        (rattoon:apply-layout compositor)
        (let* ((frame (rattoon:window-frame first compositor))
               (rect (rest (find frame (rattoon:workspace-frame-rects group 0 0 1000 600)
                                 :key #'first :test #'eq)))
               (x (+ (first rect) (floor (third rect) 2)))
               (y (+ (second rect) 2 (floor 26 2))))
          (ok (eq second (rattoon:workspace-focused group))
              "the second window starts with the keyboard")
          (cf:inject-pointer-motion compositor x y)
          (ok (eq t (cf:inject-pointer-button compositor :left :pressed))
              "a press on the title bar is the compositor's")
          (cf:inject-pointer-button compositor :left :released)
          (ok (eq first (rattoon:workspace-focused group))
              "the frame whose bar was pressed takes the model's focus")
          (ok (eq first (first (cf:compositor-focus-stack compositor)))
              "and the seat's keyboard focus"))))))

(deftest a-client-move-request-of-a-floating-window-becomes-its-rectangle
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(add-window-rule :app-id \"dialog\" :float t)")
    (multiple-value-bind (surface frame toplevel) (launch-a-floating-window compositor)
      (cf:inject-pointer-motion compositor 400 300)
      (cf:inject-pointer-button compositor :left :pressed)
      (ok (srv:toplevel-move-requested surface toplevel 1
                                       (cf:compositor-seat compositor))
          "the client's xdg_toplevel.move starts a drag")
      (cf:inject-pointer-motion compositor 500 375)
      (cf:inject-pointer-button compositor :left :released)
      (ok (equal '(400 300 200 150) (rattoon:frame-rect frame))
          "the release writes the drag into the frame's rectangle")
      (rattoon:apply-layout compositor)
      (ok (equal '(400 300) (node-position surface))
          "so a later layout pass leaves the window where it was dragged"))))

(deftest a-client-move-of-a-decorated-window-writes-the-window-s-rectangle
  ;; The grab moves the scene node, which draws the buffer, and a floating frame's
  ;; rectangle is the visible window plus the frame's own border and bar.  A
  ;; client-side decoration's shadow is outside both, so neither may be counted as
  ;; part of the drag: the window lands where the pointer put it, and the next layout
  ;; pass leaves it there rather than moving it by the chrome and the shadow again.
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor
                       "(set-decoration :border-width 2 :bar-height 26)
(add-window-rule :app-id \"dialog\" :float t)")
    (multiple-value-bind (surface node toplevel shell)
        (fake-window compositor :app-id "dialog" :width 232 :height 249)
      (declare (ignore node))
      (setf (srv:xdg-surface-window-geometry shell) (list 16 25 200 200))
      (rattoon:apply-layout compositor)
      (let* ((frame (first (rattoon:workspace-floating-frames
                            (rattoon:current-workspace compositor)))))
        (ok (equal '(270 178) (node-position surface))
            "the buffer sits above and left of the frame's content")
        (cf:inject-pointer-motion compositor 400 300)
        (cf:inject-pointer-button compositor :left :pressed)
        (ok (srv:toplevel-move-requested surface toplevel 1
                                         (cf:compositor-seat compositor))
            "the client's own title bar starts a drag")
        (cf:inject-pointer-motion compositor 500 375)
        (cf:inject-pointer-button compositor :left :released)
        (ok (equal '(384 250 232 249) (rattoon:frame-rect frame))
            "the frame's rectangle follows the pointer, not the buffer")
        (rattoon:apply-layout compositor)
        (ok (equal '(370 253) (node-position surface))
            "and a layout pass leaves the window exactly where it was dragged")
        (ok (equal '(386 278) (rattoon::frame-content-origin frame))
            "which is the content origin the frame remembers")))))

(deftest a-client-that-changes-its-window-geometry-is-put-back-at-its-slot
  ;; A client can change the window geometry after it mapped: GTK allocates its
  ;; shadow a commit or two late, and a state change can drop it.  The node was placed
  ;; from the old offset, so the commit puts it back at the frame's content origin with
  ;; the new one -- the window stays in its slot instead of jumping by the difference.
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor
                       "(set-decoration :border-width 2 :bar-height 26)
(add-window-rule :app-id \"dialog\" :float t)")
    (multiple-value-bind (surface node toplevel shell)
        (fake-window compositor :app-id "dialog" :width 232 :height 249)
      (declare (ignore node toplevel))
      (setf (srv:xdg-surface-window-geometry shell) (list 16 25 200 200))
      (rattoon:apply-layout compositor)
      (ok (equal '(270 178) (node-position surface))
          "placed by the window geometry the client first declared")
      ;; The shadow goes away: the whole buffer is now the window.
      (setf (srv:xdg-surface-window-geometry shell) (list 0 0 232 249))
      (cf:on-surface-commit compositor surface)
      (ok (equal '(286 203) (node-position surface))
          "the commit puts the buffer where the whole window is the slot")
      (ok (equal '(0 0 232 249) (scene:buffer-node-clip
                                 (cf:surface-scene-node surface)))
          "and its clip follows the geometry it declared"))))

(deftest a-client-resize-request-of-a-floating-window-becomes-its-rectangle
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(add-window-rule :app-id \"dialog\" :float t)")
    (multiple-value-bind (surface frame toplevel) (launch-a-floating-window compositor)
      (cf:inject-pointer-motion compositor 498 373)
      (cf:inject-pointer-button compositor :left :pressed)
      (ok (srv:toplevel-resize-requested
           surface toplevel 1
           (cf:compositor-seat compositor)
           (logior cf.grab:+edge-right+ cf.grab:+edge-bottom+))
          "the client's xdg_toplevel.resize starts a resize")
      (cf:inject-pointer-motion compositor 600 475)
      (cf:inject-pointer-button compositor :left :released)
      (ok (equal '(300 225 302 252) (rattoon:frame-rect frame))
          "the size the drag asked for is the frame's rectangle"))))

(deftest a-client-move-request-of-a-tiled-window-is-refused
  (with-rattoon (compositor :width 800 :height 600)
    (multiple-value-bind (surface node toplevel) (fake-window compositor)
      (declare (ignore node))
      (cf:inject-pointer-motion compositor 100 75)
      (cf:inject-pointer-button compositor :left :pressed)
      (ok (null (srv:toplevel-move-requested surface toplevel 1
                                             (cf:compositor-seat compositor)))
          "a tiled client's own move request starts no drag")
      (ok (null (cf:compositor-grab compositor)) "the compositor is in no grab")
      (cf:inject-pointer-motion compositor 300 300)
      (ok (equal '(0 0) (node-position surface))
          "the window stayed in its tile rather than sliding out of its frame")
      (cf:inject-pointer-button compositor :left :released))))

(deftest a-client-resize-request-of-a-tiled-window-is-refused
  (with-rattoon (compositor :width 800 :height 600)
    (multiple-value-bind (surface node toplevel) (fake-window compositor)
      (declare (ignore node))
      (cf:inject-pointer-motion compositor 398 298)
      (cf:inject-pointer-button compositor :left :pressed)
      (ok (null (srv:toplevel-resize-requested
                 surface toplevel 1
                 (cf:compositor-seat compositor)
                 (logior cf.grab:+edge-right+ cf.grab:+edge-bottom+)))
          "a tiled client's own resize request starts no drag either")
      (cf:inject-pointer-motion compositor 500 400)
      (cf:inject-pointer-button compositor :left :released)
      (ok (null (cf:compositor-grab compositor)) "and no grab was left behind"))))

(deftest a-drag-modifier-section-moves-the-gesture-to-another-modifier
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(add-window-rule :app-id \"dialog\" :float t)
(set-drag-modifier :alt)")
    (ok (= 8 (rattoon:compositor-drag-modifier compositor))
        "the section puts Alt (Mod1) on the gesture")
    (multiple-value-bind (surface frame) (launch-a-floating-window compositor)
      (declare (ignore surface))
      (cf:inject-key compositor "Super_L" :pressed)
      (cf:inject-pointer-motion compositor 400 300)
      (cf:inject-pointer-button compositor :left :pressed)
      (ok (null (cf:compositor-grab compositor))
          "a press with Super no longer starts a drag")
      (cf:inject-pointer-motion compositor 450 325)
      (ok (equal '(300 225 200 150) (rattoon:frame-rect frame))
          "so the window stays where it was")
      (cf:inject-pointer-button compositor :left :released)
      (cf:inject-key compositor "Super_L" :released)
      (cf:inject-key compositor "Alt_L" :pressed)
      (cf:inject-pointer-motion compositor 400 300)
      (ok (eq t (cf:inject-pointer-button compositor :left :pressed))
          "and a press with Alt starts one")
      (cf:inject-pointer-motion compositor 450 325)
      (ok (equal '(350 250 200 150) (rattoon:frame-rect frame))
          "the rectangle follows the pointer")
      (cf:inject-pointer-button compositor :left :released)
      (cf:inject-key compositor "Alt_L" :released))))

;;; ---------------------------------------------------------------------------
;;; Nudging a floating window from the keyboard
;;;
;; A key is a direction and a step, and the step is the pointer's own tolerance, so a nudge
;; that lands within reach of the region's edge lands on it.  The window is the focused
;; one, because that is what a person means by "this window".

(deftest a-key-moves-the-focused-floating-window
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(add-window-rule :app-id \"dialog\" :float t)")
    (multiple-value-bind (surface frame) (launch-a-floating-window compositor)
      (ok (equal '(308 225 200 150)
                 (rattoon:move-floating :right :compositor compositor))
          "one press moves the window by the default step")
      (ok (equal '(308 225) (node-position surface))
          "and the window is drawn where the rectangle says")
      (ok (equal '(308 265 200 150)
                 (rattoon:move-floating :down :step 40 :compositor compositor))
          "a press may name its step, and the size is untouched")
      (ok (equal '(308 265 200 150) (rattoon:frame-rect frame))
          "the rectangle is the state, so the next layout pass agrees"))))

(deftest a-key-nudge-snaps-to-the-region-edge
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(add-window-rule :app-id \"dialog\" :float t)")
    (multiple-value-bind (surface frame) (launch-a-floating-window compositor)
      (declare (ignore surface))
      (ok (equal '(600 225 200 150)
                 (rattoon:move-floating :right :step 595 :compositor compositor))
          "five pixels short of the edge is the edge")
      (ok (equal '(592 225 200 150)
                 (rattoon:move-floating :left :compositor compositor))
          "a step away from the edge is a step, not a snap")
      (ok (equal '(596 225 200 150)
                 (rattoon:move-floating :right :step 4 :snap nil :compositor compositor))
          "with snapping off the window stops where the arithmetic puts it")
      (ok (equal '(600 225 200 150)
                 (rattoon:move-floating :right :step 4 :compositor compositor))
          "and with it on that same nudge is the edge")
      (ok (equal '(200 150) (cddr (rattoon:frame-rect frame)))
          "no nudge changes the size"))))

(deftest a-key-resize-moves-the-edge-it-names-and-holds-the-other
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(add-window-rule :app-id \"dialog\" :float t)")
    (multiple-value-bind (surface frame) (launch-a-floating-window compositor)
      (declare (ignore surface))
      (rattoon:move-floating :right :step 100 :snap nil :compositor compositor)
      (ok (equal '(400 225 200 150) (rattoon:frame-rect frame))
          "the window starts a hundred pixels in")
      (ok (equal '(360 225 240 150)
                 (rattoon:resize-floating :left :step 40 :compositor compositor))
          "the left edge moves and the right edge stays")
      (ok (equal '(360 225 300 150)
                 (rattoon:resize-floating :right :step 60 :snap nil
                                          :compositor compositor))
          "the right edge moves and the left edge stays"))))

(deftest a-key-resize-snaps-to-the-edge-and-can-leave-it-again
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(add-window-rule :app-id \"dialog\" :float t)")
    (multiple-value-bind (surface frame) (launch-a-floating-window compositor)
      (declare (ignore surface))
      (ok (equal '(300 225 500 150)
                 (rattoon:resize-floating :right :step 1000 :compositor compositor))
          "a step past the edge stops at it")
      (ok (equal '(300 225 492 150)
                 (rattoon:resize-floating :right :step -8 :compositor compositor))
          "shrinking from the edge moves by the step, not back onto it")
      (ok (equal '(300 225 64 150)
                 (rattoon:resize-floating :right :step -1000 :compositor compositor))
          "and a step in stops at the smallest window")
      (ok (equal '(300 225 64 150) (rattoon:frame-rect frame))
          "the frame's rectangle is what the next layout pass reads"))))

(deftest a-key-nudge-leaves-a-tiled-window-alone
  (with-rattoon (compositor :width 800 :height 600)
    (multiple-value-bind (surface node toplevel) (fake-window compositor)
      (declare (ignore surface node toplevel))
      (let ((frame (first (rattoon:workspace-tiled-frames
                           (rattoon:current-workspace compositor)))))
        (let ((before (rattoon:frame-rect frame)))
          (ok (null (rattoon:move-floating :left :compositor compositor))
              "a key that moves a floating window does nothing to a tile")
          (ok (null (rattoon:resize-floating :right :compositor compositor)))
          (ok (equal before (rattoon:frame-rect frame))
              "and the tiled frame keeps its rectangle"))))))

(deftest a-binding-can-nudge-a-floating-window
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config
     compositor
     "(add-window-rule :app-id \"dialog\" :float t)
(define-key \"Super+Left\" (move-floating :left :step 24))
(define-key \"Super+Shift+Right\" (resize-floating :right :step 40 :snap nil))")
    (multiple-value-bind (surface frame) (launch-a-floating-window compositor)
      (declare (ignore surface))
      (rattoon:move-floating :right :step 100 :snap nil :compositor compositor)
      (cf:inject-key compositor "Super_L" :pressed)
      (ok (eq t (cf:inject-key compositor "Left" :pressed))
          "the binding consumed the key")
      (cf:inject-key compositor "Left" :released)
      (cf:inject-key compositor "Super_L" :released)
      (ok (equal '(376 225 200 150) (rattoon:frame-rect frame))
          "the window moved by the step the binding names")
      (cf:inject-key compositor "Super_L" :pressed)
      (cf:inject-key compositor "Shift_L" :pressed)
      (cf:inject-key compositor "Right" :pressed)
      (cf:inject-key compositor "Right" :released)
      (cf:inject-key compositor "Shift_L" :released)
      (cf:inject-key compositor "Super_L" :released)
      (ok (equal '(376 225 240 150) (rattoon:frame-rect frame))
          "and a resize binding grows the edge it names"))))

(defun launch-another-floating-window (compositor &key (width 200) (height 150))
  "Launch a window the rules float and return the frame made for it.

LAUNCH-A-FLOATING-WINDOW answers the group's first floating frame, which is what a test
with one window wants; a test with a neighbour needs the frame the new window got."
  (let ((count (length (rattoon:workspace-floating-frames
                        (rattoon:current-workspace compositor)))))
    (fake-window compositor :app-id "dialog" :width width :height height)
    (nth count (rattoon:workspace-floating-frames
                (rattoon:current-workspace compositor)))))

;;; ---------------------------------------------------------------------------
;;; The lines a nudge may land on
;;
;; The region's edge is one line; another window is two more -- flush against it, or in
;; line with it -- and a grid is what a binding adds when it names one.  A window's edge
;; beats the grid, because the window is what the person is looking at.

(deftest a-nudge-lands-flush-against-another-window
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(add-window-rule :app-id \"dialog\" :float t)")
    (let ((neighbour (launch-another-floating-window compositor)))
      (setf (rattoon:frame-rect neighbour) '(400 100 200 150))
      (let ((moving (launch-another-floating-window compositor)))
        (setf (rattoon:frame-rect moving) '(0 0 200 150))
        (ok (equal '(200 0 200 150)
                   (rattoon:move-floating :right :step 195 :compositor compositor))
            "five pixels short of the neighbour's left edge is that edge")
        (ok (equal '(200 0 200 150) (rattoon:frame-rect moving))
            "and the rectangle the frame keeps is the snapped one")
        (ok (equal '(200 40 200 150)
                   (rattoon:move-floating :down :step 40 :compositor compositor))
            "a step that reaches no line is just a step")))))

(deftest a-nudge-lines-up-with-another-window-s-edge
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(add-window-rule :app-id \"dialog\" :float t)")
    (let ((narrow (launch-another-floating-window compositor :width 100)))
      (setf (rattoon:frame-rect narrow) '(400 0 100 150))
      (let ((moving (launch-another-floating-window compositor)))
        (setf (rattoon:frame-rect moving) '(0 0 200 150))
        (ok (equal '(300 0 200 150)
                   (rattoon:move-floating :right :step 295 :compositor compositor))
            "the moving window's right edge lines up with the narrow one's right")))))

(deftest a-nudge-lands-on-a-grid-when-the-binding-asks-for-one
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(add-window-rule :app-id \"dialog\" :float t)")
    (let ((neighbour (launch-another-floating-window compositor)))
      ;; A neighbour is present from the start, so the checks read the same way they do
      ;; with one: far away it offers no line within reach, and it is moved into reach
      ;; for the one check that is about which line wins.
      (setf (rattoon:frame-rect neighbour) '(600 400 100 150))
      (let ((frame (launch-another-floating-window compositor)))
        (setf (rattoon:frame-rect frame) '(0 0 200 150))
        (ok (equal '(13 0 200 150)
                   (rattoon:move-floating :right :step 13 :compositor compositor))
            "with no grid a nudge is exactly the step")
        (setf (rattoon:frame-rect frame) '(0 0 200 150))
        (ok (equal '(8 0 200 150)
                   (rattoon:move-floating :right :step 13 :grid 16
                                          :compositor compositor))
            "with a grid the edge lands on the nearest line")
        (setf (rattoon:frame-rect neighbour) '(216 0 100 150))
        (ok (equal '(16 0 200 150)
                   (rattoon:move-floating :right :step 8 :grid 16
                                          :compositor compositor))
            "a neighbour's edge beats a grid line that is further away")
        (setf (rattoon:frame-rect neighbour) '(600 400 100 150))
        (setf (rattoon:frame-rect frame) '(0 0 200 150))
        (ok (equal '(0 0 208 150)
                   (rattoon:resize-floating :right :step 10 :grid 16
                                            :compositor compositor))
            "a resize lands its moving edge on the grid too")))))

(deftest a-resize-lands-flush-against-another-window
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(add-window-rule :app-id \"dialog\" :float t)")
    (let ((neighbour (launch-another-floating-window compositor)))
      (setf (rattoon:frame-rect neighbour) '(400 0 200 150))
      (let ((moving (launch-another-floating-window compositor)))
        (setf (rattoon:frame-rect moving) '(0 0 200 150))
        (ok (equal '(0 0 400 150)
                   (rattoon:resize-floating :right :step 195 :compositor compositor))
            "a right edge five pixels short of a neighbour's left lands on it")
        (ok (equal '(400 0 200 150) (rattoon:frame-rect neighbour))
            "and the neighbour itself did not move")))))

;;; ---------------------------------------------------------------------------
;;; What the pointer looks like
;;; ---------------------------------------------------------------------------
;;
;; The shapes themselves are images, so a test checks their size and hotspot; what
;; matters more is which one is chosen, and that the choice appears only while the
;; gesture it announces would actually take place.

(deftest every-resize-shape-is-a-sixteen-pixel-image-centred-on-the-pointer
  (dolist (shape '(:ew :ns :nw :ne :sw :se :nwse :nesw :move))
    (multiple-value-bind (octets width height hotspot-x hotspot-y)
        (rattoon:cursor-image shape)
      (ok (= (* 4 16 16) (length octets))
          (format nil "~S is 16 by 16 pixels of four bytes" shape))
      (ok (and (= 16 width) (= 16 height)) (format nil "~S is 16 by 16" shape))
      (ok (and (= 8 hotspot-x) (= 8 hotspot-y))
          (format nil "~S is centred on the pointer" shape))
      (ok (some #'plusp octets) (format nil "~S has opaque pixels" shape))))
  (multiple-value-bind (octets width height hotspot-x hotspot-y)
      (rattoon:cursor-image :arrow)
    (ok (and (= 16 width) (= 16 height) (= 0 hotspot-x) (= 0 hotspot-y))
        "the arrow points with its corner, as the framework draws it")
    (ok (some #'plusp octets) "and has opaque pixels")))

(deftest two-different-shapes-are-two-different-pictures
  (ok (not (equalp (rattoon:cursor-image :ew) (rattoon:cursor-image :ns)))
      "the horizontal and vertical arrows differ")
  (ok (not (equalp (rattoon:cursor-image :nwse) (rattoon:cursor-image :nesw)))
      "and the two diagonals differ")
  (ok (not (equalp (rattoon:cursor-image :sw) (rattoon:cursor-image :se)))
      "the bottom corners use the two diagonal directions, not the same picture")
  (ok (equalp (rattoon:cursor-image :nw) (rattoon:cursor-image :se))
      "the built-in NW and SE corners share the symmetric diagonal")
  (ok (equalp (rattoon:cursor-image :ne) (rattoon:cursor-image :sw))
      "and NE and SW share the other one")
  (ok (eq (nth-value 0 (rattoon:cursor-image :ew))
          (nth-value 0 (rattoon:cursor-image :ew)))
      "a shape is built once and kept"))

(deftest the-pointer-shows-a-resize-arrow-over-a-boundary
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(define-region \"left\" :groups '(\"1\"))
(define-region \"right\" :groups '(\"1\"))
(define-split :row 1/2 \"left\" \"right\")")
    (let ((scene (cf:compositor-scene compositor)))
      (cf:inject-key compositor "Super_L" :pressed)
      (cf:inject-pointer-motion compositor 400 300)
      (ok (eq :ew (rattoon:compositor-cursor-shape compositor))
          "a vertical line is a horizontal arrow")
      (ok (eq t (scene:scene-cursor-override-p scene))
          "the compositor's picture wins over a client's, because the gesture is its own")
      (ok (equalp (nth-value 0 (rattoon:cursor-image :ew))
                  (scene:bitmap-node-octets (scene:scene-cursor scene)))
          "and it is the shape the scene is drawing")
      (cf:inject-key compositor "Super_L" :released)
      (cf:inject-pointer-motion compositor 401 300)
      (ok (eq :arrow (rattoon:compositor-cursor-shape compositor))
          "without the modifier the arrow is back, because the press would be the client's")
      (ok (null (scene:scene-cursor-override-p scene))
          "and a client's own cursor is drawn again"))))

(deftest the-pointer-shows-a-shape-for-each-edge-and-corner-of-a-floating-window
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(add-window-rule :app-id \"dialog\" :float t)")
    (launch-a-floating-window compositor)
    (cf:inject-key compositor "Super_L" :pressed)
    (flet ((shape-at (x y)
             (cf:inject-pointer-motion compositor x y)
             (rattoon:compositor-cursor-shape compositor)))
      (ok (eq :ew (shape-at 301 300)) "the left edge resizes horizontally")
      (ok (eq :ew (shape-at 499 300)) "the right edge too")
      (ok (eq :ns (shape-at 400 226)) "the top edge resizes vertically")
      (ok (eq :ns (shape-at 400 374)) "the bottom edge too")
      (ok (eq :nw (shape-at 301 226)) "the top-left corner resizes both ways")
      (ok (eq :ne (shape-at 499 226)) "so does the top-right")
      (ok (eq :sw (shape-at 301 374)) "and the bottom-left points the other way")
      (ok (eq :se (shape-at 499 374)) "and the bottom-right points the other way")
      (ok (eq :move (shape-at 400 300)) "and the body of the window moves it")
      (ok (eq :arrow (shape-at 600 500)) "the bare region has no gesture"))
    (cf:inject-key compositor "Super_L" :released)))

(deftest the-pointer-has-no-shape-without-the-modifier
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(add-window-rule :app-id \"dialog\" :float t)")
    (launch-a-floating-window compositor)
    (cf:inject-pointer-motion compositor 301 300)
    (ok (eq :arrow (rattoon:compositor-cursor-shape compositor))
        "over a floating window's edge, without Super, the pointer is the client's")))

(deftest a-drag-keeps-its-arrow-while-the-button-is-down
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(define-region \"left\" :groups '(\"1\"))
(define-region \"right\" :groups '(\"1\"))
(define-split :row 1/2 \"left\" \"right\")")
    (cf:inject-key compositor "Super_L" :pressed)
    (cf:inject-pointer-motion compositor 400 300)
    (cf:inject-pointer-button compositor :left :pressed)
    (cf:inject-key compositor "Super_L" :released)
    (cf:inject-pointer-motion compositor 450 300)
    (ok (eq :ew (rattoon:compositor-cursor-shape compositor))
        "the grab owns the pointer, so its arrow stays even after the modifier is let go")
    (cf:inject-pointer-button compositor :left :released)
    (ok (eq :arrow (rattoon:compositor-cursor-shape compositor))
        "and the release asks the pointer what it is over now")))

;;; ---------------------------------------------------------------------------
;;; The rendered overview
;;;
;;; The grid arithmetic is checked on numbers, because a tile's shape is arithmetic;
;;; what a press does is checked through injected pointer and key events, because the
;;; overview is modal -- the press that lands on it must not reach a client and the
;;; key that walks it must not reach a binding.  The pixels are a gate's business;
;;; here the overlay is walked as nodes.
;;; ---------------------------------------------------------------------------

(defun overlay-children (compositor)
  "The nodes the compositor's overlay currently holds, in draw order."
  (scene:node-children (scene:scene-overlay (cf:compositor-scene compositor))))

(defun overlay-texts (compositor)
  "The text the overlay is drawing, in draw order."
  (loop for node in (overlay-children compositor)
        when (typep node 'scene:text-node)
          collect (scene:text-node-text node)))

(defun rect-centre (rect)
  "The (X, Y) in the middle of RECT, as two values."
  (values (+ (first rect) (floor (third rect) 2))
          (+ (second rect) (floor (fourth rect) 2))))

(defun rectangles-overlap-p (a b)
  "True when rectangles A and B share any area."
  (destructuring-bind (ax ay aw ah) a
    (destructuring-bind (bx by bw bh) b
      (and (< ax (+ bx bw)) (< bx (+ ax aw))
           (< ay (+ by bh)) (< by (+ ay ah))))))

(defun press-at (compositor rect)
  "Move the pointer to the middle of RECT and press the left button there."
  (multiple-value-bind (x y) (rect-centre rect)
    (cf:inject-pointer-motion compositor x y)
    (cf:inject-pointer-button compositor :left :pressed)))

(defun release-at (compositor rect)
  "Move the pointer to the middle of RECT and release the left button there."
  (multiple-value-bind (x y) (rect-centre rect)
    (cf:inject-pointer-motion compositor x y)
    (cf:inject-pointer-button compositor :left :released)))

(defun entry-of-client (view client)
  "The overview entry of VIEW whose client is CLIENT, or NIL."
  (find client (getf (rattoon:overview-view-layout view) :entries)
        :key (lambda (entry) (getf entry :client)) :test #'eq))

(defun tile-of-group (view group)
  "The overview tile of VIEW that shows GROUP, or NIL."
  (find group (getf (rattoon:overview-view-layout view) :tiles)
        :key (lambda (tile) (getf tile :group)) :test #'eq))

(deftest the-overview-grid-follows-the-screens-shape
  (multiple-value-bind (columns rows) (rattoon:overview-grid 4 800 600)
    (ok (= 2 columns) "four groups on a 16:9 screen are two columns")
    (ok (= 2 rows) "and two rows"))
  (multiple-value-bind (columns rows) (rattoon:overview-grid 9 800 600)
    (ok (= 3 columns) "nine groups are a three-by-three grid")
    (ok (= 3 rows)))
  (multiple-value-bind (columns rows) (rattoon:overview-grid 2 1600 400)
    (ok (= 2 columns) "a wide screen puts two groups side by side")
    (ok (= 1 rows) "rather than stacked"))
  (multiple-value-bind (columns rows) (rattoon:overview-grid 1 800 600)
    (ok (= 1 columns)) (ok (= 1 rows)))
  (multiple-value-bind (columns rows) (rattoon:overview-grid 0 800 600)
    (ok (= 1 columns) "a grid with nothing in it is still a grid")
    (ok (= 1 rows))))

(deftest overview-tiles-are-equal-on-the-screen-and-apart
  (let ((rects (rattoon:overview-tile-rects 4 800 600)))
    (ok (= 4 (length rects)) "one rectangle per tile")
    (ok (= 1 (length (remove-duplicates
                      (mapcar (lambda (rect) (list (third rect) (fourth rect))) rects)
                      :test #'equal)))
        "every tile is the same size")
    (ok (every (lambda (rect)
                 (and (plusp (third rect)) (plusp (fourth rect))
                      (<= 0 (first rect))
                      (<= (+ (first rect) (third rect)) 800)
                      (<= (+ (second rect) (fourth rect)) 600)))
               rects)
        "and every tile is on the screen")
    (ok (loop for (rect . rest) on rects
              always (loop for other in rest
                           never (rectangles-overlap-p rect other)))
        "no two tiles overlap")))

(deftest a-group-is-fitted-inside-its-tile
  (multiple-value-bind (scale x y) (rattoon:overview-fit 800 600 100 100)
    (ok (< (abs (- scale 1/8)) 1d-6)
        "an 800x600 region in a 100x100 box is scaled by an eighth")
    (ok (= 0 x) "the box is filled across")
    (ok (= 12 y) "and the region is centred down it"))
  (multiple-value-bind (scale x y) (rattoon:overview-fit 100 100 400 400)
    (ok (= 1 scale) "a region smaller than its box is not blown up")
    (ok (and (= 150 x) (= 150 y)) "it is centred instead")))

(deftest the-overview-draws-a-tile-for-every-group-of-every-region
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(define-region \"left\" :groups '(\"1\" \"2\"))
(define-region \"right\" :groups '(\"1\"))
(define-split :row 1/2 \"left\" \"right\")")
    (let ((view (rattoon:overview-show compositor)))
      (ok (= 3 (length (getf (rattoon:overview-view-layout view) :tiles)))
          "two groups of the left region and one of the right")
      (let ((labels (overlay-texts compositor)))
        (ok (member "left/1" labels :test #'string=)
            "a tile is labelled with its region and group")
        (ok (member "left/2" labels :test #'string=))
        (ok (member "right/1" labels :test #'string=)))
      (ok (plusp (length (overlay-children compositor)))
          "and the overlay is drawing something")
      (rattoon:overview-hide compositor)
      (ok (null (overlay-children compositor))
          "hiding it leaves nothing of it in the scene"))))

(deftest the-overview-lists-every-client-of-every-group
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 2)
    (multiple-value-bind (shown) (fake-window compositor)
      (rattoon:switch-workspace "2" :compositor compositor)
      (multiple-value-bind (hidden) (fake-window compositor)
        (rattoon:switch-workspace "1" :compositor compositor)
        (let* ((view (rattoon:overview-show compositor))
               (entries (getf (rattoon:overview-view-layout view) :entries)))
          (ok (= 2 (length entries))
              "a window of a group that is not shown is still an entry")
          (ok (entry-of-client view shown))
          (ok (entry-of-client view hidden))
          (ok (= 0 (rattoon:overview-view-index view)) "the ring starts on the first entry")
          (rattoon:overview-next compositor)
          (ok (= 1 (rattoon:overview-view-index view)) "a step forward moves it")
          (rattoon:overview-next compositor)
          (ok (= 0 (rattoon:overview-view-index view)) "and it wraps at the end")
          (rattoon:overview-previous compositor)
          (ok (= 1 (rattoon:overview-view-index view)) "backwards from the first is the last"))))))

(deftest a-key-chooses-the-window-under-the-overview-ring
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 2)
    (multiple-value-bind (shown) (fake-window compositor)
      (rattoon:switch-workspace "2" :compositor compositor)
      (multiple-value-bind (hidden) (fake-window compositor)
        (rattoon:switch-workspace "1" :compositor compositor)
        (rattoon:overview-show compositor)
        (ok (eq t (cf:inject-key compositor "Tab" :pressed))
            "the overview takes the Tab, so no binding or client sees it")
        (cf:inject-key compositor "Tab" :released)
        (ok (eq t (cf:inject-key compositor "Return" :pressed)))
        (cf:inject-key compositor "Return" :released)
        (ok (null (rattoon:compositor-overview compositor))
            "choosing takes the overview away")
        (ok (string= "2" (rattoon:workspace-name
                          (rattoon:current-workspace compositor)))
            "the chosen window's group is shown")
        (ok (eq hidden (first (cf:compositor-focus-stack compositor)))
            "and its window has the keyboard")
        (ok (not (scene:node-visible-p (cf:surface-scene-node shown)))
            "the group that was showing is hidden")))))

(deftest a-tile-key-walks-the-groups-of-a-region
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 3)
    (fake-window compositor)
    (rattoon:switch-workspace "2" :compositor compositor)
    (fake-window compositor)
    (rattoon:switch-workspace "1" :compositor compositor)
    (let ((view (rattoon:overview-show compositor)))
      (ok (= 0 (getf (rattoon:overview-view-selected view) :tile))
          "the ring starts in the tile of the group on screen")
      (ok (eq t (cf:inject-key compositor "l" :pressed)))
      (cf:inject-key compositor "l" :released)
      (ok (= 1 (getf (rattoon:overview-view-selected view) :tile))
          "l moves to the next tile that has a client")
      (cf:inject-key compositor "h" :pressed)
      (cf:inject-key compositor "h" :released)
      (ok (= 0 (getf (rattoon:overview-view-selected view) :tile))
          "and h moves back"))))

(deftest a-click-chooses-the-entry-it-lands-on
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 2)
    (multiple-value-bind (shown) (fake-window compositor)
      (rattoon:switch-workspace "2" :compositor compositor)
      (multiple-value-bind (hidden) (fake-window compositor)
        (rattoon:switch-workspace "1" :compositor compositor)
        (let* ((view (rattoon:overview-show compositor))
               (entry (entry-of-client view hidden)))
          (press-at compositor (getf entry :rect))
          (cf:inject-pointer-button compositor :left :released)
          (ok (null (rattoon:compositor-overview compositor))
              "the click takes the overview away")
          (ok (string= "2" (rattoon:workspace-name
                            (rattoon:current-workspace compositor)))
              "and shows the group of the picture that was clicked")
          (ok (eq hidden (first (cf:compositor-focus-stack compositor)))
              "with the window under the keyboard")
          (ok (not (scene:node-visible-p (cf:surface-scene-node shown)))
              "the group it replaced is hidden"))))))

(deftest a-drag-moves-a-window-into-another-groups-frame
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 2)
    (multiple-value-bind (moving) (fake-window compositor)
      (let ((source (rattoon:current-workspace compositor)))
        (rattoon:switch-workspace "2" :compositor compositor)
        (let* ((target (rattoon:current-workspace compositor))
               (view (progn (rattoon:switch-workspace "1" :compositor compositor)
                            (rattoon:overview-show compositor)))
               (entry (entry-of-client view moving))
               (tile (tile-of-group view target))
               (target-frame (first (getf tile :frames))))
          (press-at compositor (getf entry :rect))
          (cf:inject-pointer-motion compositor 100 100)
          (release-at compositor (getf target-frame :rect))
          (ok (null (rattoon:compositor-overview compositor))
              "dropping takes the overview away")
          (ok (eq (getf target-frame :frame)
                  (rattoon:workspace-frame-of target moving))
              "the window is in the frame it was dropped on")
          (ok (null (rattoon:workspace-frame-of source moving))
              "and has left the group it came from"))))))

(deftest a-close-box-asks-the-window-to-close
  (with-rattoon (compositor :width 800 :height 600)
    (multiple-value-bind (surface node toplevel) (fake-window compositor)
      (declare (ignore node))
      (let* ((view (rattoon:overview-show compositor))
             (tile (first (getf (rattoon:overview-view-layout view) :tiles)))
             (close (getf (first (getf tile :frames)) :close)))
        (ok close "a frame wide enough carries a close box")
        (press-at compositor close)
        (cf:inject-pointer-button compositor :left :released)
        (ok (recording-toplevel-closed toplevel)
            "the press asked the window to close")
        (ok (rattoon:compositor-overview compositor)
            "the overview stays up while the client decides")
        (rattoon:workspace-remove-window (rattoon:current-workspace compositor) surface)
        (let ((fresh (rattoon:compositor-overview compositor)))
          (ok fresh "and follows the window when it goes")
          (ok (null (entry-of-client fresh surface))
              "the picture of the window that closed is gone"))))))

(deftest an-overview-tile-shows-a-strip-for-a-stacked-frame
  (with-rattoon (compositor :width 800 :height 600)
    (multiple-value-bind (one) (fake-window compositor :title "one")
      (let* ((group (rattoon:current-workspace compositor))
             (region (rattoon:current-region compositor))
             (frame (rattoon:workspace-frame-of group one)))
        (multiple-value-bind (two) (fake-window compositor :title "two")
          (rattoon:assign-client :client two :region region :group group :frame frame
                                 :compositor compositor)
          (rattoon:frame-show-client frame one)
          (let* ((view (rattoon:overview-show compositor))
                 (tile (first (getf (rattoon:overview-view-layout view) :tiles)))
                 (tabs (getf (first (getf tile :frames)) :tabs)))
            (ok (= 2 (length tabs))
                "a frame with two windows is drawn with a strip of two tabs")
            (ok (getf (first tabs) :shown) "the shown tab is the marked one")
            (ok (not (getf (second tabs) :shown)))
            (ok (member "one" (overlay-texts compositor) :test #'string=)
                "each tab carries the title of the window it stands for")
            (ok (member "two" (overlay-texts compositor) :test #'string=))
            (press-at compositor (getf (second tabs) :rect))
            (cf:inject-pointer-button compositor :left :released)
            (ok (eq two (rattoon:frame-shown-client frame))
                "the tab chosen becomes the frame's shown client")
            (ok (null (rattoon:compositor-overview compositor))
                "and choosing a tab is choosing a window")))))))

(deftest a-drag-carries-a-ghost-of-the-window
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 2)
    (multiple-value-bind (moving) (fake-window compositor)
      (rattoon:switch-workspace "2" :compositor compositor)
      (let* ((view (progn (rattoon:switch-workspace "1" :compositor compositor)
                          (rattoon:overview-show compositor)))
             (entry (entry-of-client view moving))
             (ghost (rattoon:overview-view-ghost view)))
        (ok ghost "the view draws a ghost node")
        (ok (not (scene:node-visible-p ghost)) "hidden while nothing is being dragged")
        (press-at compositor (getf entry :rect))
        (cf:inject-pointer-motion compositor 100 100)
        (ok (scene:node-visible-p ghost) "a drag shows the window's footprint")
        (ok (= (third (getf entry :rect)) (scene:node-width ghost))
            "at the size the window occupies in the grid")
        (ok (= (fourth (getf entry :rect)) (scene:node-height ghost)))
        (cf:inject-pointer-button compositor :left :released)
        (ok (not (scene:node-visible-p ghost)) "and a release puts it down")))))

(deftest escape-takes-the-overview-away
  (with-rattoon (compositor :width 800 :height 600)
    (let ((view (rattoon:overview-show compositor)))
      (ok (typep view 'rattoon:overview-view) "the command answers the view it made")
      (ok (eq t (cf:inject-key compositor "Escape" :pressed)))
      (cf:inject-key compositor "Escape" :released)
      (ok (null (rattoon:compositor-overview compositor)) "Escape hides it")
      (ok (null (overlay-children compositor)) "and takes its nodes away")
      (ok (null (rattoon:overview-next compositor))
          "with nothing to walk, the walking commands answer NIL"))))

(deftest a-press-with-the-overview-down-does-not-reach-the-client
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 2)
    (fake-window compositor)
    (rattoon:switch-workspace "2" :compositor compositor)
    (multiple-value-bind (hidden) (fake-window compositor)
      (rattoon:switch-workspace "1" :compositor compositor)
      (let* ((view (rattoon:overview-show compositor))
             (entry (entry-of-client view hidden))
             (before (first (cf:compositor-focus-stack compositor)))
             (group (rattoon:current-workspace compositor)))
        (press-at compositor (getf entry :rect))
        (ok (eq before (first (cf:compositor-focus-stack compositor)))
            "a press on a picture is not a press on the window: the keyboard does not move")
        (ok (rattoon:compositor-overview compositor)
            "and the press keeps the overview up")
        (cf:inject-key compositor "Escape" :pressed)
        (cf:inject-key compositor "Escape" :released)
        (ok (null (rattoon:compositor-overview compositor)) "Escape hides it")
        (ok (eq group (rattoon:current-workspace compositor))
            "and cancelling leaves the group it was showing alone")))))

(deftest the-overview-toggle-shows-and-hides-it
  (with-rattoon (compositor :width 800 :height 600)
    (ok (typep (rattoon:overview-toggle compositor) 'rattoon:overview-view)
        "the first call shows it")
    (ok (null (rattoon:overview-toggle compositor)) "the second hides it")
    (ok (null (rattoon:compositor-overview compositor)))))

(deftest a-tile-draws-a-picture-of-the-window-it-holds
  (with-rattoon (compositor :width 800 :height 600)
    (fake-window compositor :width 200 :height 150)
    (rattoon:overview-show compositor)
    (let ((pictures (remove-if-not (lambda (node) (typep node 'scene:snapshot-node))
                                   (overlay-children compositor))))
      (ok (= 1 (length pictures)) "the window is drawn as a snapshot, not as itself")
      (ok (plusp (scene:node-width (first pictures)))
          "and the picture has the size of the frame it sits in"))))

(deftest a-frame-without-a-bar-draws-no-title-in-an-overview
  ;; The overview shows what the screen shows.  A decoration that draws no bar has no band
  ;; for a title, so the window's name appears nowhere -- and the picture is the whole
  ;; frame, because the client's pixels are the whole frame.
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(set-decoration :bar :never :border-width 0)")
    (fake-window compositor :title "not on screen" :width 200 :height 150)
    (let* ((view (rattoon:overview-show compositor))
           (tile (first (getf (rattoon:overview-view-layout view) :tiles)))
           (frame (first (getf tile :frames))))
      (ok (not (member "not on screen" (overlay-texts compositor) :test #'string=))
          "the window's title is nowhere in the overlay")
      (ok (null (getf frame :bar)) "the frame has no bar to put one in")
      (ok (equal (getf frame :content) (getf frame :rect))
          "and its picture is the whole frame, as the client's pixels are"))))

(deftest a-frame-with-a-bar-puts-the-title-in-the-bar
  ;; A frame that draws a bar draws its title inside it and the picture below: the bar is
  ;; part of the frame, so it is scaled with the frame instead of being laid over the
  ;; client's pixels at the overlay's own font size.
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor
                       "(set-decoration :bar :always :bar-height 26 :border-width 0)")
    (fake-window compositor :title "in the bar" :width 200 :height 150)
    (let* ((view (rattoon:overview-show compositor))
           (tile (first (getf (rattoon:overview-view-layout view) :tiles)))
           (frame (first (getf tile :frames)))
           (bar (getf frame :bar))
           (content (getf frame :content)))
      (ok (member "in the bar" (overlay-texts compositor) :test #'string=)
          "the title is drawn")
      (ok bar "because the frame has a bar")
      (ok (> (second content) (second (getf frame :rect)))
          "the picture starts below the frame's top")
      (ok (<= (+ (second bar) (fourth bar)) (second content))
          "and where the bar ends: no pixel of the client is under the title")
      (let* ((title (find-if (lambda (node)
                               (and (typep node 'scene:text-node)
                                    (string= "in the bar" (scene:text-node-text node))))
                             (overlay-children compositor)))
             (font (scene:text-node-font title))
             (size (and font
                        (parse-integer font :start (1+ (position #\Space font
                                                                 :from-end t))
                                            :junk-allowed t))))
        (ok (< (scene:node-y title) (second content))
            "the title is in the bar, not over the picture")
        (ok font "and it is shaped, so its size is the picture's")
        (ok (and size (< size 10))
            "at the scaled bar's height, not at the screen font's 10")))))

(deftest an-overview-s-close-box-is-sized-to-its-frame
  ;; The close box is the frame's scale, not eight layout pixels: an eight-pixel square in
  ;; an eight-pixel bar is a red block the width of the bar, and one press target does not
  ;; need to be drawn as though the picture were life size.
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 9)
    (apply-rule-config compositor
                       "(set-decoration :bar :always :bar-height 26 :border-width 0)")
    (fake-window compositor :title "close me" :width 200 :height 150)
    (let* ((view (rattoon:overview-show compositor))
           (tile (first (getf (rattoon:overview-view-layout view) :tiles)))
           (frame (first (getf tile :frames)))
           (bar (getf frame :bar))
           (close (getf frame :close)))
      (ok close "the frame has a close box")
      (ok (< (third close) 8) "smaller than the eight-pixel box it used to be")
      (ok (>= (third close) 2) "and still something to press")
      (ok (and bar (>= (second close) (second bar))
               (<= (+ (second close) (fourth close))
                   (+ (second bar) (fourth bar))))
          "drawn inside the bar, where a title bar's own control is"))))

(deftest a-bound-key-still-runs-behind-the-overview
  ;; The overlay covers the screen, and the configuration's own keys are not its to eat:
  ;; the console chord is the way out of a session whose keyboard is grabbed (D240), and
  ;; a screenshot binding is how a person shows what the overlay looks like.  Both are
  ;; bindings, and an overlay that swallowed them would trap the person behind it.
  (with-rattoon (compositor :width 800 :height 600)
    (fake-window compositor :width 200 :height 150)
    (let ((calls 0)
          (vt (logior input:+modifier-control+ input:+modifier-mod1+)))
      (cf:add-keybinding compositor "F1" (lambda () (incf calls)) :modifiers vt)
      (rattoon:overview-show compositor)
      (cf:inject-key compositor "Control_L" :pressed)
      (cf:inject-key compositor "Alt_L" :pressed)
      (ok (eq t (cf:inject-key compositor "F1" :pressed))
          "the chord is consumed, by its binding")
      (ok (= 1 calls) "Ctrl+Alt+F1 still runs its command")
      (ok (rattoon:compositor-overview compositor) "and the overview stays up")
      (cf:inject-key compositor "F1" :released)
      (cf:inject-key compositor "Alt_L" :released)
      (cf:inject-key compositor "Control_L" :released)
      (ok (eq t (cf:inject-key compositor "j" :pressed))
          "a key the overview answers itself is still its own")
      (cf:inject-key compositor "j" :released)
      (ok (eq t (cf:inject-key compositor "Escape" :pressed)) "Escape is the overview's")
      (ok (null (rattoon:compositor-overview compositor)) "and closes it")
      (cf:inject-key compositor "Escape" :released))))

(deftest the-overview-paints-the-screen-under-it
  ;; The nodes are what the overview builds; this is what reaches a pixel.  The
  ;; pointer is moved off the corner first, because the arrow is drawn over everything
  ;; and a 16x16 arrow at the origin would be the thing being read.
  (with-rattoon (compositor :width 320 :height 240 :workspace-count 2)
    (fake-window compositor :width 100 :height 80)
    (rattoon:overview-show compositor)
    (cf:inject-pointer-motion compositor 300 220)
    (cf:render-frame compositor)
    (ok (= #xFF101010 (cf:frame-pixel compositor 2 220))
        "the gap between tiles is the overview's own sheet, not the desktop")
    (ok (= #xFF4A4A4A (cf:frame-pixel compositor 100 100))
        "and a frame with a window in it is the frame's rectangle")
    (rattoon:overview-hide compositor)
    (cf:render-frame compositor)
    (ok (not (= #xFF101010 (cf:frame-pixel compositor 2 220)))
        "hiding it gives the screen back")))

;;; ---------------------------------------------------------------------------
;;; Per-output region trees
;;;
;; A session here has one output, because a headless compositor has one screen; a second
;; output is a RATTOON-OUTPUT added to the session's list, which is what a docked machine
;; adds.  Its regions are model objects with no scene of their own, so these tests read
;; the model -- which leaf is where, which group a window joined -- and not pixels.

(defun add-second-output (compositor &key (name "HDMI-A-1") (width 800) (height 600)
                                       (workspace-count 3))
  "Give COMPOSITOR a second output with the default one-region tree, and return it.

NAME is the output's connector name, WIDTH and HEIGHT its size, and WORKSPACE-COUNT
the groups its region starts with."
  (let ((output (rattoon:make-rattoon-output :name name :width width :height height
                                             :workspace-count workspace-count)))
    (setf (rattoon:compositor-outputs compositor)
          (append (rattoon:compositor-outputs compositor) (list output)))
    output))

(defun region-leaf-names (output)
  (mapcar #'rattoon:region-name (rattoon:region-leaves
                                 (first (rattoon:output-regions output)))))

(deftest a-file-describes-each-output-on-its-own
  (with-rattoon (compositor :width 800 :height 600)
    (let ((second (add-second-output compositor)))
      (apply-rule-config
       compositor
       "(configure-output \"output-1\")(define-region \"main\" :groups '(\"1\" \"2\") :output \"output-1\")(define-region \"aux\" :groups '(\"1\") :output \"output-1\")(define-split :row 0.5 \"main\" \"aux\" :output \"output-1\")
(configure-output \"HDMI-A-1\")(define-region \"main\" :groups '(\"1\" \"2\" \"3\") :layout :scrolling :output \"HDMI-A-1\")")
      (let ((first (first (rattoon:compositor-outputs compositor))))
        (ok (equal '("main" "aux") (region-leaf-names first))
            "the first output has the split its block describes")
        (ok (equal '("main") (region-leaf-names second))
            "the second has the one region its block describes")
        (ok (typep (rattoon:workspace-effective-layout
                    (rattoon:region-selection
                     (first (rattoon:region-leaves
                             (first (rattoon:output-regions second))))))
                   'rattoon:scrolling)
            "with the layout its block names")
        (ok (= 3 (length (rattoon:region-groups
                          (first (rattoon:region-leaves
                                  (first (rattoon:output-regions second)))))))
            "and the groups it names")))))

(deftest an-output-the-file-does-not-name-keeps-the-tree-it-had
  (with-rattoon (compositor :width 800 :height 600)
    (let ((second (add-second-output compositor :workspace-count 4)))
      ;; The first file splits both outputs, so the second one has a tree to lose.
      (apply-rule-config
       compositor
       "(configure-output \"output-1\")(define-region \"main\" :groups '(\"1\") :output \"output-1\")(define-region \"aux\" :groups '(\"1\") :output \"output-1\")(define-split :row 0.5 \"main\" \"aux\" :output \"output-1\")
(configure-output \"HDMI-A-1\")(define-region \"main\" :groups '(\"1\" \"2\" \"3\" \"4\") :output \"HDMI-A-1\")(define-region \"aux\" :groups '(\"1\") :output \"HDMI-A-1\")(define-split :column 0.5 \"main\" \"aux\" :output \"HDMI-A-1\")")
      (ok (equal '("main" "aux") (region-leaf-names second))
          "the second output starts split in two")
      (apply-rule-config
       compositor
       "(configure-output \"output-1\")(define-region \"main\" :groups '(\"1\") :output \"output-1\")(define-region \"aux\" :groups '(\"1\") :output \"output-1\")(define-split :column 0.25 \"main\" \"aux\" :output \"output-1\")")
      (ok (equal '("main" "aux") (region-leaf-names second))
          "a file that does not name it leaves the tree it had")
      (ok (= 4 (length (rattoon:region-groups
                        (first (rattoon:region-leaves
                                (first (rattoon:output-regions second)))))))
          "with the groups it already had"))))

(deftest a-file-with-no-output-section-describes-every-output
  (with-rattoon (compositor :width 800 :height 600)
    (let ((second (add-second-output compositor)))
      (apply-rule-config compositor "(define-region \"left\" :groups '(\"1\"))
(define-region \"right\" :groups '(\"1\"))
(define-split :row 0.5 \"left\" \"right\")")
      (ok (equal '("left" "right")
                 (region-leaf-names (first (rattoon:compositor-outputs compositor))))
          "the one tree divides the first output")
      (ok (equal '("left" "right") (region-leaf-names second))
          "and the second, as it always did"))))

;;; ---------------------------------------------------------------------------
;;; A second screen: where it goes, and what happens to its windows
;;;
;;; A card with two connectors gives the session two outputs, the second beside the
;;; first in the shared layout space.  These tests are the model's half: the positions,
;;; the windows a vanished screen leaves behind, and the tree a screen that appears
;;; gets from the file.

(deftest a-relayout-puts-the-outputs-side-by-side
  (with-rattoon (compositor :width 400 :height 300)
    (let ((first (first (rattoon:compositor-outputs compositor)))
          (second (rattoon:add-output :compositor compositor :name "SECOND-1"
                                      :x 0 :y 0 :width 320 :height 240
                                      :workspace-count 2)))
      (rattoon:relayout-outputs compositor)
      (ok (= 0 (rattoon:output-x first)) "the first output is at the origin")
      (ok (= 400 (rattoon:output-x second))
          "the second starts where the first one ends")
      (ok (= 400 (cf:output-x (rattoon:output-headless second)))
          "and the framework draws it there, in the shared layout space")
      (ok (equal (list 400 0 320 240)
                 (multiple-value-list
                  (cf:layer-usable-area compositor
                                        :output (rattoon:output-headless second))))
          "its usable area moved with it")
      (ok (= 400 (rattoon:region-x (rattoon:output-primary-region second)))
          "and its region tree is where its pixels are"))))

(deftest removing-an-output-files-its-windows-onto-the-first
  (with-rattoon (compositor :width 400 :height 300)
    (let* ((second (rattoon:add-output :compositor compositor :name "SECOND-1"
                                       :width 320 :height 240 :workspace-count 3))
           (region (rattoon:output-primary-region second)))
      (multiple-value-bind (surface node toplevel) (fake-window compositor)
        (declare (ignore node toplevel))
        (rattoon:assign-client :client surface :region region
                               :group (rattoon:region-group region "2")
                               :compositor compositor)
        (ok (= 1 (length (rattoon:workspace-windows
                          (rattoon:region-group region "2"))))
            "the window is on the second screen's group 2")
        (rattoon:remove-output second compositor)
        (let ((slots (rattoon:client-slots surface compositor))
              (primary (rattoon:output-primary-region
                        (first (rattoon:compositor-outputs compositor)))))
          (ok (= 1 (length slots))
              "it has exactly one membership left")
          (ok (eq primary (first (first slots)))
              "and that membership is on the screen that is left")
          (ok (string= "2" (rattoon:workspace-name (second (first slots))))
              "in the group of the same name"))))))

(deftest a-vanished-output-gives-its-windows-back-when-it-returns
  (with-rattoon (compositor :width 400 :height 300)
    (let* ((second (rattoon:add-output :compositor compositor :name "HDMI-A-1"
                                       :width 320 :height 240 :workspace-count 3))
           (region (rattoon:output-primary-region second)))
      (multiple-value-bind (surface node toplevel) (fake-window compositor)
        (declare (ignore node toplevel))
        (rattoon:assign-client :client surface :region region
                               :group (rattoon:region-group region "2")
                               :compositor compositor)
        (rattoon:remove-output second compositor)
        (ok (string= "2" (rattoon:workspace-name
                           (second (first (rattoon:client-slots surface compositor)))))
            "a vanished output files its window into the same-named group of the first")
        (let ((returned (rattoon:add-output :compositor compositor :name "HDMI-A-1"
                                            :width 320 :height 240
                                            :workspace-count 3)))
          (destructuring-bind (leaf group frame)
              (first (rattoon:client-slots surface compositor))
            (declare (ignore frame))
            (ok (eq leaf (rattoon:output-primary-region returned))
                "the window is back in the returning output's region")
            (ok (string= "2" (rattoon:workspace-name group))
                "and in the group it was in")))))))

(deftest a-returning-output-shows-the-group-it-was-showing
  (with-rattoon (compositor :width 400 :height 300)
    (let ((second (rattoon:add-output :compositor compositor :name "HDMI-A-1"
                                      :width 320 :height 240 :workspace-count 3)))
      (rattoon:switch-workspace "3"
                                :region (rattoon:output-primary-region second)
                                :compositor compositor)
      (rattoon:remove-output second compositor)
      (let* ((returned (rattoon:add-output :compositor compositor :name "HDMI-A-1"
                                           :width 320 :height 240 :workspace-count 3))
             (region (rattoon:output-primary-region returned)))
        (ok (string= "3" (rattoon:workspace-name (rattoon:region-selection region)))
            "the output shows the group it was showing when it went away")))))

(deftest a-connector-becomes-a-screen-of-its-own
  (with-rattoon (compositor :width 400 :height 300)
    (let ((vt-output (make-instance 'cf.backend.vt:vt-output :path "/dev/dri/card0")))
      (setf (cf.backend.vt:vt-output-connector-name vt-output) "DP-1"
            (cf.backend.vt:vt-output-width vt-output) 640
            (cf.backend.vt:vt-output-height vt-output) 480)
      ;; A VT session always has its first screen; a headless one has none, so the
      ;; test gives the session the screen it would have had on a card.
      (setf (rattoon:session-screens rattoon:*session*)
            (list (rattoon:make-vt-screen
                   :output (first (rattoon:compositor-outputs compositor)))))
      (let* ((screen (rattoon:add-vt-screen rattoon:*session* vt-output))
             (output (rattoon:vt-screen-output screen))
             (state (rattoon:output-headless output)))
        (ok (= 2 (length (rattoon:compositor-outputs compositor)))
            "the session has a second output")
        (ok (= 2 (length (rattoon:session-screens rattoon:*session*)))
            "and a second screen behind it")
        (ok (string= "DP-1" (rattoon:output-name output))
            "named after its connector")
        (ok (= 640 (rattoon:output-width output)))
        (ok (= 400 (rattoon:output-x output))
            "placed beside the first screen")
        (ok (null (cf:output-target state))
            "the framework makes no target: the card prepares every frame")
        (ok (functionp (cf.backend.headless:output-frame-preparer state))
            "the screen has its own frame seam")
        (ok (functionp (cf.backend.headless:output-power-hook state))
            "and its own signal switch")
        (ok (null (cf.backend.headless:compositor-frame-preparer compositor))
            "the compositor's seam was not overwritten by the second screen")
        (multiple-value-bind (surface node toplevel) (fake-window compositor)
          (declare (ignore node toplevel))
          (let ((region (rattoon:output-primary-region output)))
            (rattoon:assign-client :client surface :region region
                                   :group (rattoon:region-selection region)
                                   :compositor compositor))
          (rattoon:remove-vt-screen rattoon:*session* screen)
          (ok (= 1 (length (rattoon:compositor-outputs compositor)))
              "the screen is gone from the model")
          (ok (= 1 (length (rattoon:session-screens rattoon:*session*)))
              "and from the session")
          (ok (eq (rattoon:output-primary-region
                   (first (rattoon:compositor-outputs compositor)))
                  (first (first (rattoon:client-slots surface compositor))))
              "its window came with it, filed onto the first screen"))))))

(defclass fake-card ()
  ((connectors :initarg :connectors :initform nil :accessor fake-card-connectors))
  (:documentation "A card whose connector list a test decides."))

(defmethod cf.backend.drm:drm-inventory ((device fake-card) &key (probe t))
  (declare (ignore probe))
  (cf.backend.drm::%make-drm-inventory
   :connectors (loop for name in (fake-card-connectors device)
                     collect (cf.backend.drm::%make-drm-connector
                              :name name :status :connected
                              :encoder-id 5 :encoders '(5)))))

(deftest a-plugged-in-connector-is-found-by-its-name
  (let* ((vt-output (make-instance 'cf.backend.vt:vt-output :path "/dev/dri/card0"))
         (card (make-instance 'fake-card :connectors '("HDMI-A-1" "DP-1"))))
    (setf (cf.backend.vt:vt-output-device vt-output) card)
    (ok (equal '("HDMI-A-1" "DP-1") (rattoon:vt-connected-connectors vt-output))
        "the card's connected connectors, in its own order")
    (setf (fake-card-connectors card) '("HDMI-A-1"))
    (ok (equal '("HDMI-A-1") (rattoon:vt-connected-connectors vt-output))
        "and a cable that went is no longer listed")))

(deftest a-connector-poll-with-no-card-changes-nothing
  (with-rattoon (compositor :width 400 :height 300)
    (setf (rattoon:session-screens rattoon:*session*)
          (list (rattoon:make-vt-screen
                 :vt-output (make-instance 'cf.backend.vt:vt-output
                                           :path "/dev/dri/card0"
                                           :device (make-instance
                                                    'fake-card :connectors '()))
                 :output (first (rattoon:compositor-outputs compositor)))))
    (ok (null (rattoon:poll-connectors rattoon:*session*))
        "a card with no connector answers no change")
    (ok (null (rattoon:poll-connectors rattoon:*session*))
        "and so does the next poll, however soon it comes")))

(deftest two-screens-do-not-share-one-cursor-plane
  (with-rattoon (compositor :width 400 :height 300)
    (let ((session rattoon:*session*)
          (output (first (rattoon:compositor-outputs compositor))))
      (setf (rattoon:session-screens session)
            (list (rattoon:make-vt-screen
                   :vt-output (make-instance 'cf.backend.vt:vt-output :path "one")
                   :output output)))
      (rattoon:sync-screen-cursor-plane session)
      (ok (functionp (cf:compositor-cursor-mover compositor))
          "one screen gets the card's cursor plane")
      (setf (rattoon:session-screens session)
            (append (rattoon:session-screens session)
                    (list (rattoon:make-vt-screen
                           :vt-output (make-instance 'cf.backend.vt:vt-output :path "two")
                           :output output))))
      (rattoon:sync-screen-cursor-plane session)
      (ok (null (cf:compositor-cursor-mover compositor))
          "two screens have no one plane to share, so the frames paint the pointer")
      (setf (rattoon:session-screens session)
            (list (first (rattoon:session-screens session))))
      (rattoon:sync-screen-cursor-plane session)
      (ok (functionp (cf:compositor-cursor-mover compositor))
          "and the plane comes back when one screen is left"))))

;;; ---------------------------------------------------------------------------
;;; Session settings: an output's mode and scale, and the keyboard
;;;
;;; Both are session-wide facts a file may name: the screen's size and the layout the
;;; keyboard produces.  A headless session is the test's screen, so a mode is a resize
;;; and a scale is a bigger target; the card's half is the VT backend's own tests.

(deftest applying-an-output-setting-resizes-the-screen
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(configure-output \"output-1\" :mode \"640x480\")")
    (let ((output (first (rattoon:compositor-outputs compositor))))
      (ok (= 640 (rattoon:output-width output)))
      (ok (= 480 (rattoon:output-height output)))
      (ok (= 640 (cf:output-width (rattoon:output-headless output)))
          "the framework output is the same size")
      (ok (= 640 (rattoon:region-width (rattoon:output-primary-region output)))
          "and the region tree fits the new screen"))))

(deftest configure-output-can-turn-adaptive-sync-on-and-off
  (with-rattoon (compositor :width 400 :height 300)
    (let ((output (first (cf:compositor-outputs compositor))))
      (ok (not (cf:output-adaptive-sync-p output))
          "adaptive sync is off unless asked for")
      (apply-rule-config compositor
                         "(configure-output \"output-1\" :adaptive-sync t)")
      (ok (cf:output-adaptive-sync-p output)
          ":adaptive-sync t records the request on the output")
      (apply-rule-config compositor
                         "(configure-output \"output-1\" :adaptive-sync nil)")
      (ok (not (cf:output-adaptive-sync-p output))
          ":adaptive-sync nil turns it back off")
      (apply-rule-config compositor
                         "(configure-output \"output-1\" :adaptive-sync-p t)")
      (ok (cf:output-adaptive-sync-p output)
          "the -p spelling is accepted too"))))

(deftest applying-a-scale-makes-the-target-bigger
  (with-rattoon (compositor :width 400 :height 300)
    (apply-rule-config compositor "(configure-output \"output-1\" :scale 2)")
    (let ((output (first (rattoon:compositor-outputs compositor))))
      (ok (= 2 (rattoon:output-scale output)))
      (ok (= 2 (cf:output-scale (rattoon:output-headless output))))
      (ok (= 400 (rattoon:output-width output))
          "the layout size is unchanged")
      (ok (= 800 (cf.render:target-width
                  (cf:output-target (rattoon:output-headless output))))
          "while the target is twice as many device pixels"))))

(deftest a-fractional-scale-is-a-positive-ratio-the-model-keeps-exactly
  ;; 1.5 read by the Lisp reader is a single float; the setter stores the ratio it names
  ;; so that a configuration, a query and a state file all say 3/2 rather than two
  ;; slightly different numbers.  The layout size is unchanged and the target is the
  ;; layout times the ratio, rounded.
  (with-rattoon (compositor :width 400 :height 300)
    (apply-rule-config compositor "(configure-output \"output-1\" :scale 1.5)")
    (let ((output (first (rattoon:compositor-outputs compositor))))
      (ok (= 3/2 (rattoon:output-scale output))
          "1.5 is the ratio 3/2 in the model")
      (ok (= 3/2 (cf:output-scale (rattoon:output-headless output)))
          "and the framework output draws at it")
      (ok (= 400 (rattoon:output-width output))
          "the layout size is unchanged")
      (ok (= 600 (cf.render:target-width
                  (cf:output-target (rattoon:output-headless output))))
          "while the target is 400 times 3/2 device pixels")
      (ok (= 450 (cf.render:target-height
                  (cf:output-target (rattoon:output-headless output))))))
    (apply-rule-config compositor "(configure-output \"output-1\" :scale 3/2)")
    (ok (= 3/2 (rattoon:output-scale (first (rattoon:compositor-outputs compositor))))
        "a ratio written as a ratio is the same scale")))

(deftest a-mode-becomes-a-layout-size-by-dividing-by-the-scale
  ;; A card's mode is device pixels; a layout, a region tree and a configuration work in
  ;; layout coordinates, so every caller that turns one into the other divides by the
  ;; scale, and rounds up: a screen one device pixel past a whole multiple keeps a layout
  ;; column for that pixel.  A caller that skipped the division -- the branch a VT switch
  ;; takes when the screen comes back -- laid a 3840x2160 panel out as 3840x2160 at 3/2
  ;; and drew a 5760x3240 desktop into it (D235).
  (multiple-value-bind (width height) (rattoon:layout-size-for-mode 3840 2160 3/2)
    (ok (= 2560 width) "3840x2160 at 3/2 is a 2560-wide layout")
    (ok (= 1440 height) "and 1440 tall"))
  (multiple-value-bind (width height) (rattoon:layout-size-for-mode 3840 2160 2)
    (ok (= 1920 width) "the same panel at 2 is 1920 wide")
    (ok (= 1080 height) "and 1080 tall"))
  (multiple-value-bind (width height) (rattoon:layout-size-for-mode 1001 667 3/2)
    (ok (= 668 width) "a mode one pixel past a whole multiple rounds up, not down")
    (ok (= 445 height) "and so does the other axis")))

(deftest a-scale-that-is-not-positive-is-refused
  (with-rattoon (compositor :width 400 :height 300)
    (dolist (text '("(configure-output \"output-1\" :scale 0)"
                    "(configure-output \"output-1\" :scale -2)"
                    "(configure-output \"output-1\" :scale \"big\")"))
      (ok (handler-case (progn (apply-rule-config compositor text) nil)
            (error () t))
          (format nil "~A is not a scale" text)))
    (ok (= 1 (rattoon:output-scale (first (rattoon:compositor-outputs compositor))))
        "and the session keeps the scale it had")))

(deftest applying-a-keyboard-section-installs-the-layout
  (with-rattoon (compositor :width 400 :height 300)
    (ok (eq (cf:compositor-keymap compositor) (input:default-keymap))
        "a session with no keyboard section reads the environment's layout")
    (apply-rule-config compositor "(set-keyboard :layout \"de\")")
    (let ((keymap (cf:compositor-keymap compositor)))
      (ok (equal "de" (input:keymap-layout keymap)))
      (ok (string= (input:keymap-text keymap)
                   (srv:seat-keymap (cf:compositor-seat compositor)))
          "clients are handed the keymap the compositor reads")
      (ok (equal "z" (input:key-name-for-code 21 keymap))
          "and a key is named by this layout: evdev 21 is z on a German keyboard"))))

(deftest a-layout-that-does-not-compile-leaves-the-keyboard-alone
  (with-rattoon (compositor :width 400 :height 300)
    (let ((before (cf:compositor-keymap compositor)))
      (apply-rule-config compositor "(set-keyboard :layout \"zz\")")
      (ok (eq before (cf:compositor-keymap compositor))
          "a typo in a layout is logged, and the working keymap stays"))))

;;; ---------------------------------------------------------------------------
;;; The pointer: what the mice are told, and who the keyboard follows
;;;
;; The device half of these settings is libinput's and is tested where the decisions are
;; (tests/unit/libinput.lisp); here the claim is that a file's section becomes the
;; settings the compositor holds and the policy it follows.

(deftest applying-a-pointer-section-sets-the-mouse-and-the-focus-policy
  (with-rattoon (compositor :width 800 :height 600)
    (ok (null (cf:compositor-pointer-settings compositor))
        "a session with no pointer section asks each device for its own answer")
    (ok (null (rattoon:compositor-focus-follows-mouse compositor))
        "and click-to-focus is the built-in policy")
    (apply-rule-config compositor
                       "(set-pointer :accel-speed 0.3 :accel-profile :flat
                                 :natural-scroll t :focus-follows-mouse t :focus-delay 0.2)")
    (let ((settings (cf:compositor-pointer-settings compositor)))
      (ok (= 0.3 (getf settings :accel-speed))
          "the speed the file names is what the devices are told")
      (ok (eq :flat (getf settings :accel-profile)))
      (ok (eq t (getf settings :natural-scroll))
          "including a scrolling direction a device would not choose itself"))
    (ok (eq t (rattoon:compositor-focus-follows-mouse compositor))
        "and the keyboard now follows the pointer")
    (ok (= 0.2 (rattoon:compositor-focus-follow-delay compositor))
        "after the delay the file names")))

(deftest a-pointer-section-may-turn-follow-the-mouse-off-again
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(set-pointer :focus-follows-mouse t)")
    (ok (eq t (rattoon:compositor-focus-follows-mouse compositor)))
    (apply-rule-config compositor "(set-pointer :focus-follows-mouse nil)")
    (ok (null (rattoon:compositor-focus-follows-mouse compositor))
        "a later file says no, and that is a setting rather than a silence")))

(defun window-at (compositor surface x y)
  "Put SURFACE's scene node at (X, Y) so a test knows where the pointer will find it.

Returns the node."
  (declare (ignore compositor))
  (let ((node (cf:surface-scene-node surface)))
    (scene:set-node-position node x y)
    node))

(deftest a-motion-does-not-steal-the-keyboard-unless-the-file-asks
  (with-rattoon (compositor :width 800 :height 600)
    (let ((left (fake-window compositor :width 300 :height 200))
          (right (fake-window compositor :width 300 :height 200)))
      (window-at compositor left 0 0)
      (window-at compositor right 400 0)
      (let ((seat (cf:compositor-seat compositor)))
        (ok (eq right (srv:seat-keyboard-focus seat))
            "the newest window has the keyboard")
        (cf:inject-pointer-motion compositor 100 100)
        (ok (eq right (srv:seat-keyboard-focus seat))
            "hovering the other window changes the pointer's focus, not the keyboard's")))))

(deftest the-keyboard-follows-the-pointer
  (with-rattoon (compositor :width 800 :height 600)
    (let ((left (fake-window compositor :width 300 :height 200))
          (right (fake-window compositor :width 300 :height 200)))
      (window-at compositor left 0 0)
      (window-at compositor right 400 0)
      (apply-rule-config compositor "(set-pointer :focus-follows-mouse t)")
      (let ((seat (cf:compositor-seat compositor)))
        (cf:inject-pointer-motion compositor 100 100)
        (ok (eq left (srv:seat-keyboard-focus seat))
            "the window under the pointer takes the keys")
        (ok (null (rattoon:compositor-focus-follow-timer compositor))
            "with no delay, nothing is waiting")
        (cf:inject-pointer-motion compositor 500 100)
        (ok (eq right (srv:seat-keyboard-focus seat))
            "and moving across the screen moves them again")
        (cf:inject-pointer-leave compositor)
        (ok (eq right (srv:seat-keyboard-focus seat))
            "a pointer that leaves the output leaves the keyboard where it was")))))

(deftest a-delay-waits-for-the-pointer-to-rest
  (with-rattoon (compositor :width 800 :height 600)
    (let ((left (fake-window compositor :width 300 :height 200))
          (right (fake-window compositor :width 300 :height 200)))
      (window-at compositor left 0 0)
      (window-at compositor right 400 0)
      (apply-rule-config compositor
                         "(set-pointer :focus-follows-mouse t :focus-delay 0.2)")
      (let ((seat (cf:compositor-seat compositor)))
        (cf:inject-pointer-motion compositor 100 100)
        (ok (eq right (srv:seat-keyboard-focus seat))
            "a pointer on its way somewhere does not take the keyboard with it")
        (let ((first-timer (rattoon:compositor-focus-follow-timer compositor)))
          (ok first-timer "the rest is being timed")
          (cf:inject-pointer-motion compositor 120 100)
          (ok (not (eq first-timer (rattoon:compositor-focus-follow-timer compositor)))
              "and another motion restarts the clock, so passing over a window is free")
          (rattoon:focus-follow-fired compositor)
          (ok (eq left (srv:seat-keyboard-focus seat))
              "when the pointer has rested, the keys arrive")
          (ok (null (rattoon:compositor-focus-follow-timer compositor))
              "and nothing is left armed"))))))

(deftest a-delay-alone-does-not-turn-following-on
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(set-pointer :focus-delay 0.2)")
    (ok (null (rattoon:compositor-focus-follows-mouse compositor))
        "a section that gives no :focus-follows-mouse is not a request to follow")
    (ok (= 0.2 (rattoon:compositor-focus-follow-delay compositor))
        "but the delay is remembered for when it is")))

(deftest a-hidden-window-does-not-take-the-keyboard-by-hovering
  ;; A window in another group, or on the scratchpad, keeps its scene node, so "what is
  ;; under the pointer" has to mean "what is drawn there": hovering where a hidden window
  ;; was must not move the keys off the window the person can see.
  (with-rattoon (compositor :width 800 :height 600)
    (let ((left (fake-window compositor :width 300 :height 200))
          (right (fake-window compositor :width 300 :height 200)))
      (window-at compositor left 0 0)
      (window-at compositor right 400 0)
      (apply-rule-config compositor "(set-pointer :focus-follows-mouse t)")
      (rattoon:move-window-to-scratchpad compositor)
      (ok (not (scene:node-visible-p (cf:surface-scene-node right)))
          "the window left the arrangement")
      (let ((seat (cf:compositor-seat compositor)))
        (ok (eq left (srv:seat-keyboard-focus seat))
            "and the keys went to the window that stayed")
        (cf:inject-pointer-motion compositor 500 100)
        (ok (eq left (srv:seat-keyboard-focus seat))
            "hovering where it was does not take them back")))))

(deftest the-delay-must-be-a-number-of-seconds
  (with-rattoon (compositor :width 400 :height 300)
    (ok (handler-case (progn (rattoon:set-focus-follows-mouse compositor t :delay -1)
                             nil)
          (error () t))
        "a negative delay is refused rather than treated as no delay")
    (ok (null (rattoon:compositor-focus-follows-mouse compositor))
        "and a refused setting changes nothing")))

;;; ---------------------------------------------------------------------------
;;; The session's spacing, and who draws the chrome
;;;
;;; A (gaps ...) section is the one place a file says "eight everywhere"; a layout that
;;; names gaps of its own keeps them.  A (decoration ... :client-side t) section changes
;;; what the protocol negotiation is told, and the frame follows the answer.

(deftest a-gaps-section-spaces-every-layout-that-names-none
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 1)
    (apply-rule-config compositor "(set-gaps :width 8 :margin 12)")
    (ok (= 8 (rattoon:compositor-gaps compositor))
        "the session keeps the width the file named")
    (ok (= 12 (rattoon:compositor-margin compositor)))
    (let ((layout (rattoon:workspace-layout (rattoon:workspace-named "1" compositor))))
      (ok (= 8 (rattoon:layout-gap layout))
          "and a group whose layout names none inherits it")
      (ok (= 12 (rattoon:layout-margin layout))))
    (multiple-value-bind (surface node toplevel)
        (fake-window compositor :width 100 :height 100)
      (declare (ignore node))
      (rattoon:apply-layout compositor)
      (run-idles compositor)
      (ok (equal '(12 12) (node-position surface))
          "the first frame sits a margin in from the region's edge")
      (ok (some (lambda (configure)
                  (and (= 776 (first configure)) (= 576 (second configure))))
                (configure-shapes toplevel))
          (format nil "the client is asked for the space the margin leaves, got ~S"
                  (configure-shapes toplevel))))))

(deftest a-layout-that-names-its-gaps-keeps-them
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 1)
    (apply-rule-config compositor "(set-gaps :width 8 :margin 12)
(define-region \"main\" :groups '(\"1\") :layout :master :gaps 2 :margin 0)")
    (let ((layout (rattoon:workspace-layout (rattoon:workspace-named "1" compositor))))
      (ok (= 2 (rattoon:layout-gap layout))
          "a region that says two means two, not the session's eight")
      (ok (= 0 (rattoon:layout-margin layout))
          "and a zero it wrote is a statement, not silence"))))

(deftest editing-the-gaps-section-re-spaces-the-screen
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 1)
    (apply-rule-config compositor "(set-gaps :width 8)")
    (let ((first (rattoon:workspace-layout (rattoon:workspace-named "1" compositor))))
      (ok (= 8 (rattoon:layout-gap first)))
      (apply-rule-config compositor "(set-gaps :width 3)")
      (let ((second (rattoon:workspace-layout (rattoon:workspace-named "1" compositor))))
        (ok (= 3 (rattoon:layout-gap second))
            "a reload that edits only the spacing rebuilds the layouts")))))

(deftest a-client-side-decorations-session-answers-the-negotiation
  (with-rattoon (compositor :width 400 :height 300 :workspace-count 1)
    (multiple-value-bind (surface node toplevel shell)
        (fake-window compositor :title "its own bar")
      (declare (ignore node shell))
      (ok (eq :server-side
              (srv:toplevel-decoration-mode-answer surface toplevel :server-side))
          "with no section the compositor agrees with the client")
      (apply-rule-config compositor
                         "(set-decoration :bar :auto :bar-height 20 :client-side t)")
      (ok (eq :client-side
              (srv:toplevel-decoration-mode-answer surface toplevel :server-side))
          "a session that expects client-side decorations answers that instead")
      (apply-rule-config compositor "(set-decoration :bar :auto :bar-height 20)")
      (ok (eq :server-side
              (srv:toplevel-decoration-mode-answer surface toplevel :server-side))
          "and takes the policy back when the section stops asking"))))

(deftest the-mode-in-force-decides-the-bar
  (with-rattoon (compositor :width 400 :height 300 :workspace-count 1)
    (apply-rule-config compositor "(set-decoration :border-width 0 :bar :auto :bar-height 20)")
    (multiple-value-bind (surface node toplevel)
        (fake-window compositor :title "its own")
      (declare (ignore node))
      (rattoon:apply-layout compositor)
      (ok (equal '(0 20) (node-position surface))
          "a window nobody has answered for gets the compositor's bar")
      (setf (srv:xdg-toplevel-decoration-mode-in-force toplevel) :client-side)
      (rattoon:apply-layout compositor)
      (ok (equal '(0 0) (node-position surface))
          "the mode the compositor configured decides, even with no request from the client"))))

;;; ---------------------------------------------------------------------------
;;; The pointer's picture: its size, and a theme's files
;;;
;;; The art is data, so what is checked is the size a session asked for, which file a
;;; theme answered with, and that a theme which does not have a shape -- or has a broken
;;; file -- falls back to the built-in picture instead of failing the session.

(defun write-test-xcursor (path size hotspot-x hotspot-y &key (pixel #xFF112233))
  "Write a one-picture Xcursor file at PATH, SIZE pixels square, and return PATH.

The picture is one solid colour, so a test can tell it from the built-in tables by its
pixels as well as by its size.  HOTSPOT-X and HOTSPOT-Y are in pixels."
  (let ((bytes (make-array (+ 16 12 36 (* 4 size size))
                           :element-type '(unsigned-byte 8))))
    (flet ((put (offset value)
             (setf (aref bytes offset) (ldb (byte 8 0) value)
                   (aref bytes (+ offset 1)) (ldb (byte 8 8) value)
                   (aref bytes (+ offset 2)) (ldb (byte 8 16) value)
                   (aref bytes (+ offset 3)) (ldb (byte 8 24) value))))
      (put 0 #x72756358)
      (put 4 16)
      (put 8 #x00010000)
      (put 12 1)
      (put 16 #xfffd0002)
      (put 20 size)
      (put 24 28)
      (put 28 36)
      (put 32 #xfffd0002)
      (put 36 size)
      (put 40 1)
      (put 44 size)
      (put 48 size)
      (put 52 hotspot-x)
      (put 56 hotspot-y)
      (put 60 0)
      (loop for offset from 64 below (length bytes) by 4
            do (put offset pixel)))
    (with-open-file (stream path :direction :output :if-exists :supersede
                                 :if-does-not-exist :create
                                 :element-type '(unsigned-byte 8))
      (write-sequence bytes stream))
    path))

(defun test-theme-directory (directory theme &rest names)
  "Make DIRECTORY/THEME/cursors with one file per entry of NAMES, each 24 pixels.

NAMES is a list of (NAME SIZE HOTSPOT-X HOTSPOT-Y).  Returns the directory to hand to
RATTOON:*CURSOR-THEME-DIRECTORIES*."
  (let ((cursors (merge-pathnames (format nil "~A/cursors/" theme) directory)))
    (ensure-directories-exist cursors)
    (dolist (entry names)
      (destructuring-bind (name size hotspot-x hotspot-y) entry
        (write-test-xcursor (merge-pathnames name cursors) size hotspot-x hotspot-y)))
    (list (namestring directory))))

(deftest a-cursor-size-is-the-session-s
  (with-rattoon (compositor :width 400 :height 300)
    (ok (= 16 (rattoon:cursor-size compositor))
        "a session with no cursor section draws the built-in 16-pixel pictures")
    (apply-rule-config compositor "(set-cursor :size 32)")
    (ok (= 32 (rattoon:compositor-cursor-size compositor))
        "and one that names a size draws at it")
    (multiple-value-bind (octets width height hotspot-x hotspot-y)
        (rattoon:cursor-image :ew compositor)
      (ok (= (* 4 32 32) (length octets)) "the shape is 32 by 32 pixels")
      (ok (and (= 32 width) (= 32 height)))
      (ok (and (= 16 hotspot-x) (= 16 hotspot-y))
          "and still centred on the pointer"))
    (multiple-value-bind (octets width height hotspot-x hotspot-y)
        (rattoon:cursor-image :arrow compositor)
      (ok (= (* 4 32 32) (length octets)) "the arrow is resized too")
      (ok (and (= 32 width) (= 32 height)))
      (ok (and (= 0 hotspot-x) (= 0 hotspot-y))
          "and still points with its corner"))))

(deftest a-theme-supplies-the-pictures-when-it-has-the-name
  (with-rattoon (compositor :width 400 :height 300)
    (let* ((directory (make-test-directory))
           (rattoon:*cursor-theme-directories*
             (test-theme-directory directory "Test" '("sb_h_double_arrow" 24 3 4))))
      (unwind-protect
           (progn
             (apply-rule-config compositor "(set-cursor :size 24 :theme \"Test\")")
             (multiple-value-bind (octets width height hotspot-x hotspot-y)
                 (rattoon:cursor-image :ew compositor)
               (ok (and (= 24 width) (= 24 height))
                   "the theme's picture is presented at the size the session asked for")
               (ok (= #x11 (aref octets 2))
                   "and its pixels are the file's, premultiplied")
               (ok (and (= 3 hotspot-x) (= 4 hotspot-y))
                   "with the hotspot the file states"))
             (multiple-value-bind (octets width height)
                 (rattoon:cursor-image :ns compositor)
               (ok (and (= 24 width) (= 24 height))
                   "a shape the theme does not have comes from the built-in table")
               (ok (not (= #x11 (aref octets 2)))
                   "and is not the theme's picture"))
             (ok (= 24 (nth-value 1 (rattoon:cursor-image :ew compositor)))
                 "a picture is built once per shape, size and theme"))
        (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t))))))

(deftest a-theme-s-distinct-corner-files-are-used-for-the-four-corners
  (with-rattoon (compositor :width 400 :height 300)
    (let* ((directory (make-test-directory))
           (cursors (merge-pathnames "Corners/cursors/" directory))
           (rattoon:*cursor-theme-directories* (list (namestring directory))))
      (unwind-protect
           (progn
             (ensure-directories-exist cursors)
             (write-test-xcursor (merge-pathnames "top_left_corner" cursors)
                                 24 2 2 :pixel #xFF110000)
             (write-test-xcursor (merge-pathnames "top_right_corner" cursors)
                                 24 2 2 :pixel #xFF220000)
             (write-test-xcursor (merge-pathnames "bottom_left_corner" cursors)
                                 24 2 2 :pixel #xFF330000)
             (write-test-xcursor (merge-pathnames "bottom_right_corner" cursors)
                                 24 2 2 :pixel #xFF440000)
             (apply-rule-config compositor "(set-cursor :size 24 :theme \"Corners\")")
             (flet ((red (shape)
                      (aref (nth-value 0 (rattoon:cursor-image shape compositor)) 2)))
               (ok (= #x11 (red :nw)) "top-left uses top_left_corner")
               (ok (= #x22 (red :ne)) "top-right uses top_right_corner")
               (ok (= #x33 (red :sw)) "bottom-left uses bottom_left_corner")
               (ok (= #x44 (red :se)) "bottom-right uses bottom_right_corner")))
        (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t))))))

(deftest a-theme-with-a-broken-file-is-a-fallback
  (with-rattoon (compositor :width 400 :height 300)
    (let* ((directory (make-test-directory))
           (cursors (merge-pathnames "Broken/cursors/" directory)))
      (unwind-protect
           (progn
             (ensure-directories-exist cursors)
             (with-open-file (stream (merge-pathnames "sb_h_double_arrow" cursors)
                                     :direction :output :if-exists :supersede
                                     :if-does-not-exist :create)
               (write-string "not a cursor at all" stream))
             (let ((rattoon:*cursor-theme-directories* (list (namestring directory))))
               (apply-rule-config compositor "(set-cursor :size 24 :theme \"Broken\")")
               (multiple-value-bind (octets width height)
                   (rattoon:cursor-image :ew compositor)
                 (declare (ignore octets))
                 (ok (and (= 24 width) (= 24 height))
                     "a file that cannot be read leaves the built-in picture, at the size asked for"))))
        (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t))))))

(deftest a-named-client-shape-comes-from-the-theme-too
  (with-rattoon (compositor :width 400 :height 300)
    (let* ((directory (make-test-directory))
           (rattoon:*cursor-theme-directories*
             (test-theme-directory directory "Test" '("sb_h_double_arrow" 24 2 2))))
      (unwind-protect
           (progn
             (apply-rule-config compositor "(set-cursor :size 24 :theme \"Test\")")
             (ok (= 24 (nth-value 1 (cf:cursor-shape-image-for compositor :ew-resize)))
                 "cursor-shape-v1's name is answered by the theme's file")
             (ok (= 24 (nth-value 1 (cf:cursor-shape-image-for compositor :text)))
                 "and a name the theme lacks by the framework's table, at the session's size"))
        (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t))))))

(deftest a-cursor-section-reaches-the-scene
  (with-rattoon (compositor :width 800 :height 600)
    (let ((scene (cf:compositor-scene compositor))
          (split-again "(define-region \"left\" :groups '(\"1\"))
(define-region \"right\" :groups '(\"1\"))
(define-split :row 1/2 \"left\" \"right\")"))
      (apply-rule-config compositor split-again)
      (apply-rule-config compositor (format nil "(set-cursor :size 32)~%~A" split-again))
      (cf:inject-key compositor "Super_L" :pressed)
      (cf:inject-pointer-motion compositor 400 300)
      (ok (eq :ew (rattoon:compositor-cursor-shape compositor))
          "the pointer is over a boundary, so the resize arrow is the picture")
      (ok (= 32 (scene:node-width (scene:scene-cursor scene)))
          "and the scene's cursor is the size the file asked for")
      (cf:inject-key compositor "Super_L" :released))))

(deftest a-plugged-in-output-gets-the-tree-the-file-describes-for-it
  (with-rattoon (compositor :width 800 :height 600)
    (let ((config (apply-rule-config
                   compositor
                   "(configure-output \"output-1\")(define-region \"main\" :groups '(\"1\" \"2\") :output \"output-1\")
(configure-output \"DP-1\")(define-region \"main\" :groups '(\"a\" \"b\" \"c\") :layout :dwindle :output \"DP-1\")")))
      (let ((first (first (rattoon:compositor-outputs compositor)))
            (output (rattoon:add-output :compositor compositor :name "DP-1"
                                        :width 640 :height 480 :workspace-count 1)))
        (rattoon:install-output-region-tree compositor output)
        (ok (equal '("main") (region-leaf-names output))
            "the new screen has the tree its block describes")
        (ok (equal '("a" "b" "c")
                   (map 'list #'rattoon:workspace-name
                        (rattoon:region-groups
                         (rattoon:output-primary-region output))))
            "with the groups it names")
        (ok (equal '("1" "2")
                   (map 'list #'rattoon:workspace-name
                        (rattoon:region-groups
                         (rattoon:output-primary-region first))))
            "and the first screen's tree is untouched")))))

(deftest a-rule-sends-a-window-to-the-output-it-names
  (with-rattoon (compositor :width 800 :height 600)
    (let ((second (add-second-output compositor)))
      (apply-rule-config
       compositor
       "(configure-output \"output-1\")(define-region \"main\" :groups '(\"1\") :output \"output-1\")
(configure-output \"HDMI-A-1\")(define-region \"main\" :groups '(\"1\") :output \"HDMI-A-1\")
(add-window-rule :app-id \"video\" :output \"HDMI-A-1\")")
      (multiple-value-bind (window) (fake-window compositor :app-id "video")
        (let ((hdmi-main (first (rattoon:region-leaves
                                 (first (rattoon:output-regions second))))))
          (ok (rattoon:workspace-frame-of (rattoon:region-selection hdmi-main) window)
              "the window joined a group of the output the rule names")
          (ok (eq second (rattoon:region-output hdmi-main))
              "which is the output's own region"))))))

(deftest a-rule-names-a-region-on-the-output-it-names
  (with-rattoon (compositor :width 800 :height 600)
    (let ((second (add-second-output compositor)))
      (apply-rule-config
       compositor
       "(configure-output \"output-1\")(define-region \"left\" :groups '(\"1\") :output \"output-1\")(define-region \"right\" :groups '(\"1\") :output \"output-1\")(define-split :row 0.5 \"left\" \"right\" :output \"output-1\")
(configure-output \"HDMI-A-1\")(define-region \"left\" :groups '(\"1\") :output \"HDMI-A-1\")(define-region \"right\" :groups '(\"1\") :output \"HDMI-A-1\")(define-split :row 0.5 \"left\" \"right\" :output \"HDMI-A-1\")
(add-window-rule :app-id \"video\" :output \"HDMI-A-1\" :region \"right\")")
      (multiple-value-bind (window) (fake-window compositor :app-id "video")
        (let ((hdmi-right (find "right" (rattoon:region-leaves
                                         (first (rattoon:output-regions second)))
                                :key #'rattoon:region-name :test #'string=)))
          (ok (rattoon:workspace-frame-of (rattoon:region-selection hdmi-right) window)
              "the region name is looked up on the named output")
          (ok (= 1 (length (rattoon:region-clients hdmi-right)))
              "and only there"))))))

(deftest a-binding-switches-a-group-on-the-output-it-names
  (with-rattoon (compositor :width 800 :height 600)
    (let ((second (add-second-output compositor)))
      (apply-rule-config
       compositor
       "(configure-output \"output-1\")(define-region \"main\" :groups '(\"1\" \"2\") :output \"output-1\")
(configure-output \"HDMI-A-1\")(define-region \"main\" :groups '(\"1\" \"2\") :output \"HDMI-A-1\")
(define-key \"Super+F1\" (switch-workspace \"2\" :region \"main\" :output \"HDMI-A-1\"))
(define-key \"Super+F2\" (switch-workspace \"2\" :output \"output-1\"))")
      (let* ((first-main
               (first (rattoon:region-leaves
                       (first (rattoon:output-regions
                               (first (rattoon:compositor-outputs compositor)))))))
             (hdmi-main (first (rattoon:region-leaves
                                (first (rattoon:output-regions second))))))
        (flet ((shown (region)
                 (rattoon:workspace-name (rattoon:region-selection region))))
          (ok (string= "1" (shown first-main)) "both screens start on group 1")
          (ok (string= "1" (shown hdmi-main)))
          (cf:inject-key compositor "Super_L" :pressed)
          (ok (eq t (cf:inject-key compositor "F1" :pressed))
              "the binding consumed the key")
          (cf:inject-key compositor "F1" :released)
          (cf:inject-key compositor "Super_L" :released)
          (ok (string= "2" (shown hdmi-main))
              "the region name is looked up on the output the binding names")
          (ok (string= "1" (shown first-main))
              "and the first screen is left alone")
          (cf:inject-key compositor "Super_L" :pressed)
          (cf:inject-key compositor "F2" :pressed)
          (cf:inject-key compositor "F2" :released)
          (cf:inject-key compositor "Super_L" :released)
          (ok (string= "2" (shown first-main))
              "an output with no region name means its primary region"))))))

(deftest a-rule-that-names-an-output-nobody-has-goes-where-it-would-have
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(add-window-rule :app-id \"video\" :output \"DP-9\")")
    (multiple-value-bind (window) (fake-window compositor :app-id "video")
      (ok (rattoon:workspace-frame-of (rattoon:current-workspace compositor) window)
          "an output name the session does not have is ignored, like a region name"))))

(deftest a-session-names-its-output
  (let* ((directory (make-test-directory))
         (session (rattoon:start :mode :headless :width 320 :height 240
                                 :workspace-count 2
                                 :display-name "rattoon-output-name-test"
                                 :runtime-dir directory :state-file nil
                                 :config-path nil
                                 :output-name "eDP-1")))
    (unwind-protect
         (ok (string= "eDP-1"
                      (rattoon:output-name
                       (first (rattoon:compositor-outputs
                               (rattoon:session-compositor session)))))
             "the output is called what the session was told")
      (rattoon:stop session)
      (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))))

;;; ---------------------------------------------------------------------------
;;; Frame decorations
;;;
;;; The geometry is checked on numbers, because an inset is arithmetic.  The drawing is
;;; checked on pixels, because "the border is drawn in the active colour" is a claim
;;; about a picture, and the scene's own diff is what turns node changes into one.

(defun find-title-node (frame)
  "The text node FRAME's bar draws, or NIL."
  (rattoon:frame-decoration-title frame))

(deftest a-plain-frame-has-no-chrome
  (let ((decoration rattoon:+plain-decoration+))
    (ok (zerop (rattoon:decoration-border-width decoration))
        "a session that asks for nothing draws no border")
    (ok (not (rattoon:decoration-bar-drawn-p decoration))
        "and no bar")
    (ok (equal '(10 20 300 200)
               (multiple-value-list
                (rattoon:frame-content-rect decoration 10 20 300 200)))
        "so its content is the whole frame")))

(deftest an-unconfigured-frame-leaves-the-output-alone
  ;; A session that asks for no chrome draws the compositor's background and no frame
  ;; chrome, so an empty plain frame must paint nothing.
  (with-rattoon (compositor :width 200 :height 200 :workspace-count 1)
    (rattoon:apply-layout compositor)
    (cf:inject-pointer-motion compositor 190 190)
    (cf:render-frame compositor)
    (ok (= #xFF000000 (cf:frame-pixel compositor 100 100))
        "an empty frame with the plain decoration paints nothing")))

(deftest a-border-and-a-bar-inset-the-content
  (let ((decoration (rattoon:make-decoration :border-width 2 :bar :always
                                             :bar-height 26)))
    (ok (equal '(2 28 996 570)
               (multiple-value-list
                (rattoon:frame-content-rect decoration 0 0 1000 600)))
        "the client starts inside the border and below the top bar")
    (let ((bottom (rattoon:make-decoration :border-width 2 :bar :always
                                           :bar-height 26 :bar-position :bottom)))
      (ok (equal '(2 2 996 570)
                 (multiple-value-list
                  (rattoon:frame-content-rect bottom 0 0 1000 600)))
          "a bottom bar is taken from the bottom instead"))))

(deftest a-bar-mode-decides-whether-the-bar-is-reserved
  (let ((never (rattoon:make-decoration :border-width 2 :bar :never :bar-height 26)))
    (ok (equal '(2 2 996 596)
               (multiple-value-list
                (rattoon:frame-content-rect never 0 0 1000 600)))
        "a bar that is never drawn takes no room")
    (ok (null (rattoon:frame-bar-rect never 0 0 1000 600))
        "and has no rectangle")
    (let ((always (rattoon:make-decoration :border-width 2 :bar :always :bar-height 26)))
      (ok (equal '(2 2 996 26) (rattoon:frame-bar-rect always 0 0 1000 600))
          "the bar spans the frame's inner width, inside the border"))))

(deftest a-decoration-section-is-the-frame-default
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(set-decoration :border-width 3 :bar :never)")
    (multiple-value-bind (surface node toplevel) (fake-window compositor)
      (declare (ignore node))
      (rattoon:apply-layout compositor)
      (ok (equal '(3 3) (node-position surface))
          "the client is placed inside the border")
      (run-idles compositor)
      (ok (some (lambda (configure)
                  (and (= 794 (first configure)) (= 594 (second configure))))
                (configure-shapes toplevel))
          (format nil "and is asked for the inner size, got ~S"
                  (configure-shapes toplevel))))))

(deftest a-new-window-is-placed-inside-its-chrome-at-once
  ;; The frame's decoration is the client's inset, so the map path has to resolve it
  ;; before the layout that places the client: otherwise the new window is given the whole
  ;; frame rectangle, covers the border the compositor then draws, and shows square
  ;; corners until the *next* layout -- which is a second window's map, so the window
  ;; that was already there got its chrome and the new one never did (D214).
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(set-decoration :border-width 2 :radius 6 :bar :never)")
    (multiple-value-bind (surface) (fake-window compositor)
      (let ((frame (rattoon:window-frame surface compositor)))
        (ok (eq :never (rattoon:decoration-bar (rattoon:frame-decoration frame)))
            "the frame's decoration is resolved when the client joins it")
        (ok (= 2 (rattoon:decoration-border-width (rattoon:frame-decoration frame)))
            "with the session's border width")
        (ok (equal '(2 2) (node-position surface))
            "so the client is inset by the border on the very first layout")))))

(deftest a-rule-overrides-the-decoration-of-the-window-it-names
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(set-decoration :border-width 2 :bar :never)
(add-window-rule :app-id \"firefox\" :decoration '(:border-width 6))")
    (multiple-value-bind (surface) (fake-window compositor :app-id "firefox")
      (rattoon:apply-layout compositor)
      (let ((frame (rattoon:window-frame surface compositor)))
        (ok (= 6 (rattoon:decoration-border-width
                  (rattoon:frame-decoration frame)))
            "the rule's width is the frame's")
        (ok (equal '(6 6) (node-position surface))
            "and the client is inset by it")))))

(deftest a-rule-can-take-a-window-s-title-bar-away
  ;; GTK draws its own header bar and never negotiates zxdg-decoration, so :bar :auto has
  ;; nothing to agree with and draws a second title bar; the rule is the answer (D209).
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(set-decoration :border-width 2 :bar :always :bar-height 26)
(add-window-rule :app-id \"pavucontrol\" :decoration '(:bar :never))")
    (multiple-value-bind (plain) (fake-window compositor :app-id "kitty")
      (multiple-value-bind (ruled) (fake-window compositor :app-id "pavucontrol")
        (rattoon:apply-layout compositor)
        (let ((plain-frame (rattoon:window-frame plain compositor))
              (ruled-frame (rattoon:window-frame ruled compositor)))
          (ok (eq :never (rattoon:decoration-bar
                          (rattoon:frame-decoration ruled-frame)))
              "the rule's bar mode is the frame's")
          (ok (eq :always (rattoon:decoration-bar
                           (rattoon:frame-decoration plain-frame)))
              "and a window the rule does not name keeps the session's")
          (ok (= 2 (second (node-position ruled)))
              "so the ruled client is inset by the border alone")
          (ok (= 28 (second (node-position plain)))
              "while the other keeps the bar's row above it"))))))

(deftest clicking-a-window-colours-its-border-active
  ;; A click focuses through the framework's own path, not a command, so the chrome has to
  ;; be resolved where every press passes: without that the clicked window keeps the
  ;; inactive colours until some other event lays the screen out (D215).
  (with-rattoon (compositor :width 1000 :height 600)
    (apply-rule-config compositor
                       "(set-decoration :border-width 4 :bar :never
  :border-active \"#ff0000\" :border-inactive \"#0000ff\")")
    (fake-window compositor)
    (multiple-value-bind (first-surface) (fake-window compositor)
      (declare (ignore first-surface))
      (rattoon:apply-layout compositor)
      ;; The pointer starts at the origin and its own picture is drawn over the corner
      ;; pixel; park it away from both frames before reading pixels.
      (cf:inject-pointer-motion compositor 950 550)
      (cf:render-frame compositor)
      (ok (= #xFFFF0000 (cf:frame-pixel compositor 550 0))
          "the window that mapped last starts with the active border")
      (ok (= #xFF0000FF (cf:frame-pixel compositor 0 0))
          "and the other is inactive")
      ;; A press on the first window, with no modifier: the framework focuses it.
      (cf:inject-pointer-motion compositor 100 100)
      (cf:inject-pointer-button compositor :left :pressed)
      (cf:inject-pointer-button compositor :left :released)
      (cf:render-frame compositor)
      (ok (= #xFFFF0000 (cf:frame-pixel compositor 0 0))
          "the clicked window's border is the active colour")
      (ok (= #xFF0000FF (cf:frame-pixel compositor 550 0))
          "while the one it left is inactive"))))

(deftest the-focused-frame-uses-the-active-colours
  (with-rattoon (compositor :width 1000 :height 600)
    (apply-rule-config compositor
                       "(set-decoration :border-width 4 :bar :never
  :border-active \"#ff0000\" :border-inactive \"#0000ff\")")
    (fake-window compositor)
    (fake-window compositor)
    (rattoon:apply-layout compositor)
    (cf:inject-pointer-motion compositor 950 550)
    (cf:render-frame compositor)
    (ok (= #xFFFF0000 (cf:frame-pixel compositor 550 0))
        "the focused frame's border is the active colour")
    (ok (= #xFF0000FF (cf:frame-pixel compositor 0 0))
        "the other frame's border is the inactive one")
    (rattoon:focus-window :direction :previous :compositor compositor)
    (cf:render-frame compositor)
    (ok (= #xFFFF0000 (cf:frame-pixel compositor 0 0))
        "focusing a frame colours its border active")
    (ok (= #xFF0000FF (cf:frame-pixel compositor 550 0))
        "and colours the frame it left inactive")))

(deftest a-group-switch-colours-the-group-it-returns-to
  ;; The bug this covers: SELECT-GROUP laid the screen out and gave the remembered window
  ;; the keyboard afterwards, and the chrome asks the focus stack which frame is active --
  ;; so the frame holding the keys was drawn with the inactive colours and stayed that way
  ;; until some other event redrew the chrome.  The keys went to the right window; every
  ;; border said none did, which reads as "no window is focused".
  (with-rattoon (compositor :width 1000 :height 600)
    (apply-rule-config compositor
                       "(set-decoration :border-width 4 :bar :never
  :border-active \"#ff0000\" :border-inactive \"#0000ff\")")
    (fake-window compositor)
    (fake-window compositor)
    (rattoon:apply-layout compositor)
    (rattoon:switch-workspace "2" :compositor compositor)
    (fake-window compositor)
    (rattoon:switch-workspace "1" :compositor compositor)
    (cf:inject-pointer-motion compositor 950 550)
    (cf:render-frame compositor)
    (ok (= #xFFFF0000 (cf:frame-pixel compositor 550 0))
        "the frame holding the keyboard is coloured active again")
    (ok (= #xFF0000FF (cf:frame-pixel compositor 0 0))
        "and the other frame is inactive")))

;;; Tabs

(defun two-tabs-in-one-frame (compositor)
  "Two fake windows in one frame, the second shown; returns the frame."
  (multiple-value-bind (first) (fake-window compositor :app-id "one" :title "first")
    (multiple-value-bind (second) (fake-window compositor :app-id "two" :title "second")
      (let* ((group (rattoon:current-workspace compositor))
             (frame (rattoon:workspace-frame-of group first)))
        (rattoon:workspace-add-window group second :frame frame)
        frame))))

(defun tab-titles (frame)
  (let ((tabs (rattoon:frame-tab-layout frame (rattoon:frame-decoration frame)
                                       0 0 400 300)))
    (mapcar #'sixth tabs)))

(deftest a-frame-with-several-clients-lays-out-tabs
  (with-rattoon (compositor :width 400 :height 300 :workspace-count 1)
    (apply-rule-config compositor
                       "(set-decoration :border-width 0 :bar :always :bar-height 20
  :tab-max-width 100 :tab-gap 4 :title-colour-active \"#ffffff\"
  :title-colour-inactive \"#a0a0a0\" :border-active \"#ff0000\")")
    (let ((frame (two-tabs-in-one-frame compositor)))
      (rattoon:apply-layout compositor)
      (let* ((tabs (rattoon:frame-tab-layout frame (rattoon:frame-decoration frame)
                                             0 0 400 300))
             (shown-tab (find (rattoon:frame-shown-client frame) tabs
                              :key #'first :test #'eq))
             (other-tab (first (remove shown-tab tabs :test #'eq))))
        (ok (= 2 (length tabs)) "two clients are two tabs")
        (destructuring-bind ((a ax ay aw ah atext) (b bx by bw bh btext)) tabs
          (ok (equal '("first" "second") (list atext btext))
              (format nil "each tab says its client's title, got ~S" (list atext btext)))
          (ok (and (= 4 ax) (= 0 ay)) "the strip starts at the bar's padding")
          (ok (= (+ ax aw 4) bx) "and the gap separates the two tabs")
          (ok (and (= aw 100) (= bw 100)) "a tab is capped by :tab-max-width"))
        (cf:inject-pointer-motion compositor 390 250)
        (cf:render-frame compositor)
        (destructuring-bind (client sx sy sw sh stext) shown-tab
          (declare (ignore client stext))
          (ok (loop for x from sx below (+ sx sw)
                    thereis (= #xFFFF0000 (cf:frame-pixel compositor x (- (+ sy sh) 2))))
              "the shown tab's accent runs under it")
          (ok (loop for x from sx below (+ sx sw)
                    thereis (= #xFFFFFFFF (cf:frame-pixel compositor x 8)))
              "the shown tab's title is drawn in the active colour"))
        (destructuring-bind (client ox oy ow oh otext) other-tab
          (declare (ignore client oy oh otext))
          (ok (loop for x from ox below (+ ox ow)
                    thereis (= #xFFA0A0A0 (cf:frame-pixel compositor x 8)))
              "the other tab's title is in the inactive colour"))))))

(deftest a-press-on-a-tab-chooses-it
  (with-rattoon (compositor :width 400 :height 300 :workspace-count 1)
    (apply-rule-config compositor
                       "(set-decoration :border-width 0 :bar :always :bar-height 20
  :tab-max-width 100 :tab-gap 4)")
    (let* ((frame (two-tabs-in-one-frame compositor))
           (shown (rattoon:frame-shown-client frame)))
      (rattoon:apply-layout compositor)
      (let* ((tabs (rattoon:frame-tab-layout frame (rattoon:frame-decoration frame)
                                             0 0 400 300))
             (other (first (remove shown tabs :key #'first))))
        (destructuring-bind (client tab-x tab-y tab-width tab-height text) other
          (declare (ignore text))
          (cf:inject-pointer-motion compositor (+ tab-x 10) (+ tab-y 8))
          (ok (eq t (cf:inject-pointer-button compositor :left :pressed))
              "the press is the bar's, not the client's")
          (cf:inject-pointer-button compositor :left :released)
          (ok (eq client (rattoon:frame-shown-client frame))
              "the tab the press landed on is shown")
          (ok (eq client (rattoon:workspace-focused
                          (rattoon:current-workspace compositor)))
              "and the group focuses that client")
          (ok (eq client (first (cf:compositor-focus-stack compositor)))
              "and the keyboard is on it"))))))

(deftest tabs-narrow-so-that-all-of-them-fit
  (with-rattoon (compositor :width 400 :height 300 :workspace-count 1)
    (apply-rule-config compositor
                       "(set-decoration :border-width 0 :bar :always :bar-height 20
  :tab-max-width 200 :tab-gap 2)")
    (let* ((group (rattoon:current-workspace compositor)))
      (fake-window compositor)
      (let ((frame (rattoon:workspace-frame-of
                    group (first (rattoon:workspace-windows group)))))
      (dotimes (index 5)
        (fake-window compositor :title (format nil "window ~D" (1+ index))))
      ;; Every window goes into the one frame, so the test reads a tab strip rather than
      ;; six tiles.
      (dolist (window (rattoon:workspace-windows group))
        (unless (member window (rattoon:frame-stack frame) :test #'eq)
          (rattoon:workspace-add-window group window :frame frame)))
      (rattoon:apply-layout compositor)
      (let* ((tabs (rattoon:frame-tab-layout frame (rattoon:frame-decoration frame)
                                             0 0 400 300))
             (last (car (last tabs))))
        (ok (= 6 (length tabs)) "six clients are six tabs")
        (ok (= 1 (length (remove-duplicates (mapcar #'fourth tabs))))
            "they are all the same width")
        (ok (<= (+ (second last) (fourth last)) 400)
            "and the last one ends inside the bar"))))))

(deftest a-client-that-decorates-itself-loses-the-bar
  (with-rattoon (compositor :width 400 :height 300 :workspace-count 1)
    (apply-rule-config compositor
                       "(set-decoration :border-width 0 :bar :auto :bar-height 20)")
    (multiple-value-bind (surface node toplevel)
        (fake-window compositor :app-id "csd" :title "its own bar")
      (declare (ignore node))
      (rattoon:apply-layout compositor)
      (cf:inject-pointer-motion compositor 350 250)
      (cf:render-frame compositor)
      (ok (equal '(0 20) (node-position surface))
          "a client with no preference gets the bar and is placed below it")
      (ok (loop for x below 200
                thereis (= #xFFFFFFFF (cf:frame-pixel compositor x 8)))
          "and the bar says its title")
      (setf (srv:xdg-toplevel-decoration-mode toplevel) :client-side)
      (srv:toplevel-decoration-mode-changed surface toplevel :client-side)
      (cf:render-frame compositor)
      (ok (equal '(0 0) (node-position surface))
          "a client that draws its own decorations gets the row back")
      (ok (not (loop for x below 200
                     thereis (= #xFFFFFFFF (cf:frame-pixel compositor x 8))))
          "and the compositor's bar, title and all, is gone")
      (setf (srv:xdg-toplevel-decoration-mode toplevel) :server-side)
      (srv:toplevel-decoration-mode-changed surface toplevel :server-side)
      (cf:render-frame compositor)
      (ok (equal '(0 20) (node-position surface))
          "asking for server-side decorations brings the bar back"))))

(deftest the-bar-mode-outranks-the-clients-preference
  (with-rattoon (compositor :width 400 :height 300 :workspace-count 1)
    (apply-rule-config compositor
                       "(set-decoration :border-width 0 :bar :always :bar-height 20)")
    (multiple-value-bind (surface node toplevel)
        (fake-window compositor :app-id "csd" :title "mine")
      (declare (ignore node))
      (setf (srv:xdg-toplevel-decoration-mode toplevel) :client-side)
      (rattoon:apply-layout compositor)
      (ok (equal '(0 20) (node-position surface))
          ":always draws the bar even for a client that decorates itself")))
  (with-rattoon (compositor :width 400 :height 300 :workspace-count 1)
    (apply-rule-config compositor
                       "(set-decoration :border-width 0 :bar :never :bar-height 20)")
    (multiple-value-bind (surface node)
        (fake-window compositor :app-id "ssd" :title "theirs")
      (declare (ignore node))
      (rattoon:apply-layout compositor)
      (ok (equal '(0 0) (node-position surface))
          ":never leaves even a server-side client the whole frame"))))

(deftest the-compositor-offers-decoration-negotiation
  (with-rattoon (compositor :width 320 :height 240 :workspace-count 1)
    (let ((global (find "zxdg_decoration_manager_v1"
                        (srv:display-globals (cf:compositor-display compositor))
                        :key #'srv:global-interface :test #'string=)))
      (ok global "the decoration manager is a global")
      (ok (= 1 (srv:global-version global)) "advertised at version 1"))))

(deftest a-configured-radius-rounds-the-frame-corners
  (with-rattoon (compositor :width 400 :height 300 :workspace-count 1)
    (apply-rule-config compositor
                       "(set-decoration :border-width 2 :radius 12 :bar :never
  :border-active \"#ff0000\" :border-inactive \"#ff0000\"
  :background-active \"#101010\" :background-inactive \"#101010\")")
    (rattoon:apply-layout compositor)
    (cf:inject-pointer-motion compositor 350 250)
    (cf:render-frame compositor)
    (ok (= #xFF000000 (cf:frame-pixel compositor 0 0))
        "the corner is outside the rounded frame")
    (ok (= #xFFFF0000 (cf:frame-pixel compositor 200 0))
        "the middle of the top border is still drawn")
    (ok (= #xFF101010 (cf:frame-pixel compositor 200 100))
        "and the frame's background is inside")))

(deftest a-hidden-group-takes-its-chrome-with-it
  (with-rattoon (compositor :width 400 :height 300 :workspace-count 2)
    (apply-rule-config compositor
                       "(set-decoration :border-width 4 :bar :never
  :border-active \"#00ff00\" :border-inactive \"#0000ff\")")
    (fake-window compositor)
    (rattoon:apply-layout compositor)
    (cf:inject-pointer-motion compositor 350 250)
    (cf:render-frame compositor)
    (ok (= #xFF00FF00 (cf:frame-pixel compositor 0 0))
        "the shown group's frame is active and green")
    (rattoon:switch-workspace "2" :compositor compositor)
    (cf:render-frame compositor)
    (ok (= #xFF0000FF (cf:frame-pixel compositor 0 0))
        "the empty group's frame is drawn inactive, so the green border is gone")
    (rattoon:switch-workspace "1" :compositor compositor)
    (cf:render-frame compositor)
    (ok (= #xFF00FF00 (cf:frame-pixel compositor 0 0))
        "switching back draws the active border again")))

(deftest a-commit-in-a-hidden-group-does-not-bring-its-chrome-back
  (with-rattoon (compositor :width 400 :height 300 :workspace-count 2)
    (apply-rule-config compositor
                       "(set-decoration :border-width 4 :bar :always :bar-height 20
  :border-active \"#00ff00\" :border-inactive \"#0000ff\"
  :background-active \"#101010\" :background-inactive \"#202020\")")
    (multiple-value-bind (surface node toplevel)
        (fake-window compositor :app-id "demo" :title "a demo window")
      (declare (ignore node))
      (rattoon:apply-layout compositor)
      (rattoon:switch-workspace "2" :compositor compositor)
      (cf:inject-pointer-motion compositor 350 250)
      (cf:render-frame compositor)
      (ok (= #xFF0000FF (cf:frame-pixel compositor 0 0))
          "the shown group's empty frame is the only chrome on screen")
      ;; A terminal renames itself with every prompt, so a commit from a window in a
      ;; group nobody is looking at is the common case.  The frame it commits in is
      ;; still there, and its bar has to be updated -- without the frame's border,
      ;; background and old title coming back over the shown group (D216).
      (setf (srv:xdg-toplevel-title toplevel) "a prompt, renamed")
      (cf:on-surface-commit compositor surface)
      (cf:render-frame compositor)
      (ok (= #xFF0000FF (cf:frame-pixel compositor 0 0))
          "a commit in a hidden group leaves the shown frame's border alone")
      (ok (= #xFF202020 (cf:frame-pixel compositor 200 100))
          "and does not paint the hidden frame's background over it")
      (rattoon:switch-workspace "1" :compositor compositor)
      (cf:render-frame compositor)
      (ok (= #xFF00FF00 (cf:frame-pixel compositor 0 0))
          "showing the group again draws its own chrome, not a leftover")
      (ok (equal "a prompt, renamed"
                 (scene:text-node-text
                  (find-title-node (rattoon:window-frame surface compositor))))
          "and the bar says the title the client last committed"))))

(deftest a-group-drawn-for-the-first-time-puts-its-frame-at-the-margin
  (with-rattoon (compositor :width 400 :height 300 :workspace-count 2)
    (apply-rule-config compositor
                       "(set-gaps :width 8 :margin 12)
(set-decoration :border-width 4 :bar :never
  :border-inactive \"#0000ff\" :background-inactive \"#202020\")")
    ;; Group 2 has never been on screen, so this is the first drawing of its frame's
    ;; chrome: placing the block beneath a client that does not exist is what puts it at
    ;; the origin, and the rectangle has to be written after that, not before (D217).
    (rattoon:switch-workspace "2" :compositor compositor)
    (cf:inject-pointer-motion compositor 350 250)
    (cf:render-frame compositor)
    (ok (= #xFF0000FF (cf:frame-pixel compositor 12 100))
        "the empty frame's border is a margin in from the region's edge")
    (ok (= #xFF202020 (cf:frame-pixel compositor 30 100))
        "with the frame's background inside it")
    (ok (not (= #xFF0000FF (cf:frame-pixel compositor 2 100)))
        "and nothing of the frame at the output's own origin")))

(deftest an-empty-frame-still-shows-its-bar
  (with-rattoon (compositor :width 400 :height 300)
    (apply-rule-config compositor
                       "(set-decoration :border-width 2 :bar :always :bar-height 20
  :border-inactive \"#445566\" :background-inactive \"#112233\")")
    (rattoon:apply-layout compositor)
    (cf:inject-pointer-motion compositor 350 250)
    (cf:render-frame compositor)
    (ok (= #xFF445566 (cf:frame-pixel compositor 0 0))
        "a frame with no client still draws its border")
    (ok (= #xFF112233 (cf:frame-pixel compositor 10 10))
        "and its bar, so an empty slot is visible before it is filled")))

(deftest the-bar-shows-the-window-name
  (with-rattoon (compositor :width 400 :height 300)
    (apply-rule-config compositor
                       "(set-decoration :border-width 0 :bar :always :bar-height 20
  :title-colour-active \"#ffffff\" :background-active \"#000000\")")
    (multiple-value-bind (surface node toplevel)
        (fake-window compositor :app-id "demo" :title "a demo window")
      (declare (ignore node))
      (rattoon:apply-layout compositor)
      (let* ((window (first (rattoon:workspace-windows
                             (rattoon:current-workspace compositor))))
             (frame (rattoon:window-frame window compositor))
             (title (find-title-node frame)))
        (ok (typep title 'scene:text-node) "the frame owns a title node")
        (ok (equal "a demo window" (scene:text-node-text title))
            "the bar says the client's title")
        (cf:inject-pointer-motion compositor 350 250)
        (cf:render-frame compositor)
        (ok (loop for y from 0 below 20
                  thereis (loop for x from 0 below 200
                                thereis (= #xFFFFFFFF
                                           (cf:frame-pixel compositor x y))))
            "and the title's pixels reach the frame")
        (setf (srv:xdg-toplevel-title toplevel) "renamed")
        (cf:on-surface-commit compositor surface)
        (ok (equal "renamed" (scene:text-node-text title))
            "a commit after a title change renames the bar")
        (setf (srv:xdg-toplevel-title toplevel) nil)
        (cf:on-surface-commit compositor surface)
        (ok (equal "demo" (scene:text-node-text title))
            "a client with no title is named by its application id")))))

(deftest a-frame-s-border-is-drawn-over-the-client-s-square-corners
  ;; The content rectangle is square at its corners and the border is a rounded ring;
  ;; drawn beneath the client, the ring's corner would be covered by the client's own
  ;; pixels.  The border is therefore drawn after the client, and the chrome that is
  ;; behind it -- background, bar, tabs -- stays beneath.
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor
                       "(set-decoration :border-width 2 :radius 6 :bar-height 20)")
    (multiple-value-bind (surface) (fake-window compositor :app-id "demo")
      (rattoon:apply-layout compositor)
      (let* ((frame (rattoon:window-frame surface compositor))
             (nodes (rattoon::frame-decoration-nodes frame))
             (border (rattoon::frame-decoration-nodes-border nodes))
             (background (rattoon::frame-decoration-nodes-background nodes))
             (client (cf:surface-scene-node surface))
             (children (scene:node-children
                        (scene:scene-root (cf:compositor-scene compositor)))))
        (ok (> (position border children :test #'eq)
               (position client children :test #'eq))
            "the border draws after the client it surrounds")
        (ok (< (position background children :test #'eq)
               (position client children :test #'eq))
            "and the background stays behind it")))))

(deftest a-frame-with-no-rule-uses-the-section
  (with-rattoon (compositor :width 800 :height 600)
    (apply-rule-config compositor "(set-decoration :border-width 5 :bar :never)")
    (multiple-value-bind (surface) (fake-window compositor :app-id "other")
      (rattoon:apply-layout compositor)
      (ok (= 5 (rattoon:decoration-border-width
                (rattoon:frame-decoration
                 (rattoon:window-frame surface compositor))))
          "a window no rule names keeps the section's decoration"))))

;;; ---------------------------------------------------------------------------
;;; Floating chrome effects and motion
;;; ---------------------------------------------------------------------------

(deftest a-floating-frame-draws-a-configured-shadow
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 1)
    (apply-rule-config compositor
                       "(set-decoration :border-width 0 :bar :never
  :background-active \"#00000000\" :background-inactive \"#00000000\"
  :shadow-blur 12 :shadow-colour \"#ffffffff\" :shadow-x 0 :shadow-y 0)
(add-window-rule :app-id \"dialog\" :float t
  :decoration '(:background-active \"#ff0000\" :background-inactive \"#ff0000\"))")
    (launch-a-floating-window compositor)
    (rattoon:apply-layout compositor)
    (cf:inject-pointer-motion compositor 750 550)
    (cf:render-frame compositor)
    ;; The frame is (300 225 200 150); its shadow's white falloff reaches 12 pixels
    ;; outside the shape.
    (let ((near (cf:frame-pixel compositor 297 300))
          (far (cf:frame-pixel compositor 280 300))
          (inside (cf:frame-pixel compositor 400 300)))
      (ok (= #xFF000000 far) "beyond the blur the background is untouched")
      (ok (not (= #xFF000000 near)) "just outside the frame the shadow is drawn")
      (ok (not (= #xFFFFFFFF near)) "and it fades rather than being a hard white edge")
      (ok (= #xFFFF0000 inside) "the frame's own background covers the shadow inside it"))))

(deftest a-floating-frame-blurs-the-backdrop-under-a-configured-blur
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 1)
    (apply-rule-config compositor
                       "(add-window-rule :app-id \"dialog\" :float t)
(set-decoration :border-width 0 :bar :never
  :background-active \"#00000000\" :background-inactive \"#00000000\"
  :blur 8)")
    (let ((scene (cf:compositor-scene compositor)))
      ;; A sharp vertical edge behind the floating frame: white on the left, black on the
      ;; right, with the frame centred over the boundary.
      (scene:scene-place-node-below scene (scene:make-rect-node 400 600 #xFFFFFFFF))
      (scene:scene-place-node-below scene (scene:make-rect-node 400 600 #xFF000000)
                                    :x 400 :y 0))
    (launch-a-floating-window compositor)
    (rattoon:apply-layout compositor)
    (cf:inject-pointer-motion compositor 750 550)
    (cf:render-frame compositor)
    (let ((inside (cf:frame-pixel compositor 400 300))
          (outside (cf:frame-pixel compositor 400 100)))
      (ok (= #xFF000000 outside) "outside the frame the backdrop edge is still sharp")
      (ok (not (= #xFFFFFFFF inside)) "inside the frame the white side is blurred")
      (ok (not (= #xFF000000 inside)) "and so is the black side")
      (ok (< 40 (ldb (byte 8 16) inside) 220) "leaving a mid-grey transition"))))

(deftest a-workspace-switch-crossfades-when-animations-are-configured
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 2)
    (let ((now 0d0))
      (let ((rattoon::*animation-clock* (lambda () now)))
        (multiple-value-bind (first node1) (fake-window compositor :title "one")
          (multiple-value-bind (second node2) (fake-window compositor :title "two")
            (declare (ignore first))
            (let* ((region (rattoon:current-region compositor))
                   (one (rattoon:current-workspace compositor))
                   (two (rattoon:region-group region "2")))
              (rattoon:assign-client :client second
                                     :region region :group two :focus nil
                                     :compositor compositor)
              (rattoon:switch-workspace one :compositor compositor)
              (apply-rule-config compositor
                                 "(set-animations :workspace-duration 0.2 :easing :linear)")
              (ok (scene:node-visible-p node1) "the first group is shown")
              (ok (not (scene:node-visible-p node2)) "the second group is hidden")
              (rattoon:switch-workspace two :compositor compositor)
              (ok (scene:node-visible-p node1)
                  "the outgoing window stays visible while the crossfade runs")
              (ok (scene:node-visible-p node2) "and the incoming one is visible")
              (ok (= 1d0 (scene:node-opacity node1)) "the outgoing starts fully opaque")
              (ok (= 0d0 (scene:node-opacity node2)) "the incoming starts transparent")
              (setf now 0.1d0)
              (rattoon::tick-animations compositor :now now)
              (ok (< (abs (- (scene:node-opacity node1) 0.5d0)) 1d-5)
                  "half way the outgoing is half faded")
              (ok (< (abs (- (scene:node-opacity node2) 0.5d0)) 1d-5)
                  "and the incoming is half shown")
              (setf now 0.3d0)
              (rattoon::tick-animations compositor :now now)
              (ok (not (scene:node-visible-p node1))
                  "when the transition ends the outgoing window is hidden")
              (ok (scene:node-visible-p node2)
                  "and the incoming one is shown")
              (ok (= 1d0 (scene:node-opacity node2))
                  "at full opacity")
              (ok (null (rattoon::compositor-transition-groups compositor))
                  "and no outgoing group is left in the transition list"))))))))

(deftest a-workspace-reveal-wipes-the-new-group-over-the-old
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 2)
    (let ((now 0d0))
      (let ((rattoon::*animation-clock* (lambda () now)))
        (multiple-value-bind (first node1) (fake-window compositor :title "one")
          (multiple-value-bind (second node2) (fake-window compositor :title "two")
            (declare (ignore first second))
            (let* ((region (rattoon:current-region compositor))
                   (one (rattoon:current-workspace compositor))
                   (two (rattoon:region-group region "2")))
              (rattoon:assign-client :client second :region region :group two
                                     :focus nil :compositor compositor)
              (rattoon:switch-workspace one :compositor compositor)
              (apply-rule-config compositor
                                 "(set-animations :workspace-duration 0.2 :curve :linear
                                                  :workspaces '(:style :reveal))")
              (rattoon:switch-workspace two :compositor compositor)
              (ok (scene:node-visible-p node1) "the old group stays visible")
              (ok (scene:node-visible-p node2) "the new group is in the scene")
              (ok (= 1d0 (scene:node-opacity node1))
                  "not fading: the reveal is spatial")
              (ok (equal '(0 0 0 600) (scene:node-clip-rect node2))
                  "the incoming group starts fully clipped")
              (setf now 0.1d0)
              (rattoon::tick-animations compositor :now now)
              (ok (equal '(0 0 400 600) (scene:node-clip-rect node2))
                  "half way the new group is uncovered left to right")
              (ok (= 1d0 (scene:node-opacity node2))
                  "and stays fully opaque")
              (setf now 0.3d0)
              (rattoon::tick-animations compositor :now now)
              (ok (not (scene:node-visible-p node1))
                  "the transition ends by hiding the old group")
              (ok (null (scene:node-clip-rect node2))
                  "and clears the reveal clip")
              (ok (scene:node-visible-p node2)))))))))

(deftest an-overview-opens-and-closes-with-animation
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 2)
    (let ((now 0d0))
      (let ((rattoon::*animation-clock* (lambda () now)))
        (fake-window compositor :title "a window")
        (apply-rule-config compositor
                           "(set-animations :overview-duration 0.2 :easing :linear)")
        (let* ((view (rattoon:overview-show compositor))
               (scene (cf:compositor-scene compositor))
               (overlay (scene:scene-overlay scene))
               (tile (first (first (rattoon::overview-view-tile-nodes view))))
               (tile-rect (getf (first (getf (rattoon::overview-view-layout view) :tiles))
                                :rect))
               (base-y (+ (second tile-rect) rattoon::+overview-animation-offset+)))
          (ok (= 0d0 (scene:node-opacity tile))
              "the overview starts transparent")
          (ok (= base-y (scene:node-y tile))
              "and its tiles start below their place")
          (setf now 0.1d0)
          (rattoon::tick-animations compositor :now now)
          (ok (< (abs (- (scene:node-opacity tile) 0.5d0)) 1d-5)
              "half way the fade is half done")
          (ok (< (abs (- (scene:node-y tile)
                         (+ (second tile-rect)
                            (/ rattoon::+overview-animation-offset+ 2))))
                 1d0)
              "and the tile slide is half done")
          (setf now 0.3d0)
          (rattoon::tick-animations compositor :now now)
          (ok (= 1d0 (scene:node-opacity tile)) "the open animation ends opaque")
          (ok (= (second tile-rect) (scene:node-y tile))
              "at the tile's real place")
          (ok (rattoon:overview-hide compositor) "hiding starts the close animation")
          (ok (null (rattoon:compositor-overview compositor))
              "the overview is detached from input at once")
          (ok (plusp (length (scene:node-children overlay)))
              "but its pixels remain for the closing fade")
          (setf now 0.4d0)
          (rattoon::tick-animations compositor :now now)
          (ok (< (abs (- (scene:node-opacity tile) 0.5d0)) 1d-5)
              "the close fades the overlay")
          (setf now 0.6d0)
          (rattoon::tick-animations compositor :now now)
          (ok (null (scene:node-children overlay))
              "and clears the overlay when the animation finishes"))))))

(deftest animation-settings-are-configured-and-reset
  (with-rattoon (compositor :width 400 :height 300)
    (apply-rule-config compositor
                       "(set-animations :workspace-duration 0.18 :overview-duration 0.16
                                        :easing :ease-out-cubic)")
    (ok (< (abs (- (rattoon:compositor-workspace-duration compositor) 0.18d0)) 1d-6))
    (ok (< (abs (- (rattoon:compositor-overview-duration compositor) 0.16d0)) 1d-6))
    (ok (eq :ease-out-cubic (rattoon:compositor-animation-easing compositor)))
    (ok (signals (rattoon:set-animations :easing :not-a-curve))
        "an unknown easing is refused rather than silently ignored")
    (rattoon::begin-configuration compositor)
    (ok (zerop (rattoon:compositor-workspace-duration compositor)))
    (ok (zerop (rattoon:compositor-overview-duration compositor)))
    (ok (eq :ease-out-cubic (rattoon:compositor-animation-easing compositor))
        "a reload puts animation settings back to instant")))

;;; ---------------------------------------------------------------------------
;;; The lock client
;;; ---------------------------------------------------------------------------

(defclass fake-lock-process ()
  ((alive :initarg :alive :initform t :accessor fake-lock-alive)
   (code :initarg :code :initform 0 :accessor fake-lock-code))
  (:documentation
   "A started lock client that never forked, so a test can say when it died.

The supervisor asks two questions of a child, and this answers them without an image
in the process table."))

(defmethod rattoon:lock-client-alive-p ((process fake-lock-process))
  (fake-lock-alive process))

(defmethod rattoon:lock-client-exit-code ((process fake-lock-process))
  (fake-lock-code process))

(deftest the-lock-client-gets-this-sessions-environment
  (with-rattoon (compositor)
    (let* ((display (cf:compositor-display compositor))
           (environment (rattoon:lock-client-environment compositor))
           (socket (srv:display-socket-path display)))
      (ok (member (format nil "WAYLAND_DISPLAY=~A" (srv:display-name display))
                  environment :test #'string=)
          "the client is pointed at this compositor's socket")
      (ok (find-if (lambda (word)
                     (and (uiop:string-prefix-p "XDG_RUNTIME_DIR=" word)
                          (search (string-right-trim
                                   "/" (namestring
                                        (uiop:pathname-directory-pathname socket)))
                                  word)))
                   environment)
          "and at the directory that socket lives in"))))

(deftest a-lock-request-starts-the-command-once
  (with-rattoon (compositor)
    (let ((launched '()))
      (setf (rattoon:compositor-lock-command compositor) '("swaylock" "-f")
            (rattoon:compositor-lock-launcher compositor)
            (lambda (compositor command)
              (declare (ignore compositor))
              (push command launched)
              (make-instance 'fake-lock-process)))
      (ok (cf:lock-session compositor) "the first request starts a client")
      (ok (equal '(("swaylock" "-f")) launched) "with the configured words")
      (ok (null (cf:lock-session compositor))
          "a second request while it is starting does nothing")
      (ok (= 1 (length launched)) "and no second client is started"))))

(deftest a-lock-request-with-no-command-does-nothing
  (with-rattoon (compositor)
    (let ((called nil))
      (setf (rattoon:compositor-lock-launcher compositor)
            (lambda (&rest arguments)
              (declare (ignore arguments))
              (setf called t)))
      (ok (null (cf:lock-session compositor))
          "a session with no lock command stays unlocked")
      (ok (not called) "and starts nothing"))))

(deftest a-lock-client-that-cannot-start-is-forgotten
  (with-rattoon (compositor)
    (setf (rattoon:compositor-lock-command compositor) '("no-such-lock-client")
          (rattoon:compositor-lock-launcher compositor)
          (lambda (&rest arguments)
            (declare (ignore arguments))
            (error "no such program")))
    (ok (null (cf:lock-session compositor)) "a program that will not start is refused")
    (ok (null (rattoon:compositor-lock-process compositor))
        "and nothing is left running")))

(deftest a-lock-client-that-died-is-noticed-once
  (with-rattoon (compositor)
    (let ((process (make-instance 'fake-lock-process :alive nil :code 3)))
      (setf (rattoon:compositor-lock-command compositor) '("swaylock")
            (rattoon:compositor-lock-launcher compositor)
            (lambda (&rest arguments)
              (declare (ignore arguments))
              process))
      (cf:lock-session compositor)
      (ok (eq process (rattoon:compositor-lock-process compositor)))
      (ok (rattoon:supervise-lock-client compositor) "the exit is noticed")
      (ok (null (rattoon:compositor-lock-process compositor)) "and the slot is freed")
      (ok (not (rattoon:supervise-lock-client compositor))
          "a second cycle has nothing left to notice")
      (ok (not (cf:compositor-locked-p compositor))
          "an attempt that never locked leaves the session unlocked"))))

(deftest a-lock-client-that-died-while-locked-keeps-the-session-locked
  (with-rattoon (compositor)
    (let ((process (make-instance 'fake-lock-process :alive nil :code 1)))
      (setf (rattoon:compositor-lock-command compositor) '("swaylock")
            (rattoon:compositor-lock-launcher compositor)
            (lambda (&rest arguments)
              (declare (ignore arguments))
              process))
      (cf:lock-session compositor)
      ;; The lock protocol is tested elsewhere; this is the supervisor's reading of it.
      (setf (cf:compositor-locked-p compositor) t)
      (ok (rattoon:supervise-lock-client compositor) "the exit is noticed")
      (ok (cf:compositor-locked-p compositor)
          "and the session stays locked, which is the protocol's safe default"))))

(deftest a-locked-session-starts-nothing
  (with-rattoon (compositor)
    (let ((launched nil))
      (setf (cf:compositor-locked-p compositor) t
            (rattoon:compositor-lock-command compositor) '("swaylock")
            (rattoon:compositor-lock-launcher compositor)
            (lambda (&rest arguments)
              (declare (ignore arguments))
              (setf launched t)))
      (ok (null (cf:lock-session compositor)) "a locked session is not locked again")
      (ok (not launched)))))

;;; ---------------------------------------------------------------------------
;;; The session manager's signals
;;;
;;; cf.backend.headless gets the signal off the bus and calls a hook; what this compositor
;;; does with it is here.  Sleep and Lock both go through LOCK-NOW, so they are the idle
;;; timeout's own path and are supervised the same way.

(deftest going-to-sleep-locks-the-session-and-waking-does-not
  (with-rattoon (compositor)
    (let ((launched '()))
      (setf (rattoon:compositor-lock-command compositor) '("swaylock")
            (rattoon:compositor-lock-launcher compositor)
            (lambda (compositor command)
              (declare (ignore compositor))
              (push command launched)
              (make-instance 'fake-lock-process)))
      (cf:prepare-for-sleep compositor t)
      (ok (equal '(("swaylock")) launched)
          "the sleep signal starts the lock client before the machine goes down")
      (cf:prepare-for-sleep compositor nil)
      (ok (equal '(("swaylock")) launched)
          "and waking starts nothing more"))))

(deftest a-sleep-is-only-held-when-a-lock-is-coming
  (with-rattoon (compositor)
    (ok (null (cf:prepare-for-sleep compositor t))
        "a session with no lock command cannot become ready, so nothing waits")
    (let ((process (make-instance 'fake-lock-process)))
      (setf (rattoon:compositor-lock-command compositor) '("swaylock")
            (rattoon:compositor-lock-launcher compositor)
            (lambda (&rest arguments)
              (declare (ignore arguments))
              process))
      (ok (cf:prepare-for-sleep compositor t)
          "a client that starts will present a frame, so the sleep waits for it")
      (ok (cf:prepare-for-sleep compositor t)
          "and a client that is already starting is waited for too")
      (setf (cf:compositor-locked-p compositor) t)
      (ok (null (cf:prepare-for-sleep compositor t))
          "a session that is already locked needs no frame"))))

(deftest a-locked-frame-releases-a-waiting-sleep
  (with-rattoon (compositor)
    (multiple-value-bind (held held-other) (ffi:make-socket-pair)
      (unwind-protect
           (let ((monitor (make-instance 'cf:logind-monitor
                                         :connection nil :compositor compositor)))
             (setf (cf:logind-monitor-inhibit-fd monitor) held
                   (cf:logind-monitor-sleep-held-until monitor)
                   (+ (ffi:monotonic-seconds) 10)
                   (rattoon:compositor-logind-monitor compositor) monitor)
             (ok (rattoon:release-sleep-hold compositor) "a waiting sleep is released")
             (ok (not (ffi:fd-open-p held)) "with its descriptor closed"))
        (ignore-errors (ffi:close-fd held-other))))))

(deftest a-lock-taken-for-its-own-sake-leaves-the-hold-alone
  (with-rattoon (compositor)
    (multiple-value-bind (held held-other) (ffi:make-socket-pair)
      (unwind-protect
           (let ((monitor (make-instance 'cf:logind-monitor
                                         :connection nil :compositor compositor)))
             (setf (cf:logind-monitor-inhibit-fd monitor) held
                   (rattoon:compositor-logind-monitor compositor) monitor)
             (ok (null (rattoon:release-sleep-hold compositor))
                 "a lock taken because the session was left alone releases nothing")
             (ok (ffi:fd-open-p held)
                 "and the descriptor stays for the next sleep"))
        (ignore-errors (ffi:close-fd held))
        (ignore-errors (ffi:close-fd held-other))))))

(deftest a-logind-lock-request-uses-the-idle-lock-path
  (with-rattoon (compositor)
    (let ((launched 0))
      (setf (rattoon:compositor-lock-command compositor) '("swaylock")
            (rattoon:compositor-lock-launcher compositor)
            (lambda (&rest arguments)
              (declare (ignore arguments))
              (incf launched)
              (make-instance 'fake-lock-process)))
      (cf:logind-session-lock-requested compositor)
      (ok (= 1 launched) "Session.Lock starts the same client the timeout would")
      (ok (cf:compositor-idle-lock-requested-p compositor)
          "and sets the idle attempt flag, so the timeout does not ask again"))))

(deftest a-logind-unlock-request-does-not-go-behind-the-client
  (with-rattoon (compositor)
    (let ((process (make-instance 'fake-lock-process)))
      (setf (rattoon:compositor-lock-command compositor) '("swaylock")
            (rattoon:compositor-lock-launcher compositor)
            (lambda (&rest arguments)
              (declare (ignore arguments))
              process))
      (cf:lock-session compositor)
      (ok (null (cf:logind-session-unlock-requested compositor))
          "the signal is noted and nothing is returned")
      (ok (eq process (rattoon:compositor-lock-process compositor))
          "the running client is left holding the session; the release is its own"))))

(deftest a-session-without-a-logind-monitor-still-runs
  (with-rattoon (compositor)
    (ok (null (rattoon:compositor-logind-monitor compositor))
        "START does not open the system bus; the program does")
    (ok (eq compositor (rattoon:poll-logind-monitor compositor))
        "a cycle with no monitor is a cycle with nothing to read")
    (ok (eq compositor (rattoon:stop-logind-monitor compositor))
        "and stopping a monitor that was never opened is harmless")))

;;; ---------------------------------------------------------------------------
;;; Layer rules and the usable area
;;;
;;; A layer surface's exclusive zone is what a bar reserves, and the region tree's root
;;; is the area the layout works in; these tests check the join between the two.  A
;;; fake layer surface is enough, because the zone is protocol state and nothing here
;;; configures a client.

(defvar *fake-layer-id* 9000)

(defun add-fake-layer-surface (compositor &key (namespace "waybar") (layer :top)
                                             (zone 30) (anchor 13)
                                             (width 0) (height 30))
  "A mapped layer surface on COMPOSITOR with committed state; returns it.

NAMESPACE, LAYER, ZONE, ANCHOR, WIDTH and HEIGHT are the protocol state a client
would have committed."
  (let* ((display (cf:compositor-display compositor))
         (client (make-instance 'srv:client :id 90 :display display :fd -1))
         (surface (make-instance 'cf:cf-surface
                                 :client client :id (incf *fake-layer-id*)
                                 :interface nil :version 1))
         (layer-surface (make-instance 'srv:zwlr-layer-surface-v1
                                       :client client :id (incf *fake-layer-id*)
                                       :interface (resolve-interface
                                                   "zwlr_layer_surface_v1")
                                       :version 4))
         (state (srv:make-layer-surface-state)))
    (setf (srv:layer-surface-state-layer state) layer
          (srv:layer-surface-state-width state) width
          (srv:layer-surface-state-height state) height
          (srv:layer-surface-state-anchor state) anchor
          (srv:layer-surface-state-exclusive-zone state) zone
          (srv:layer-surface-state-margin-top state) 0
          (srv:layer-surface-state-margin-right state) 0
          (srv:layer-surface-state-margin-bottom state) 0
          (srv:layer-surface-state-margin-left state) 0)
    (setf (srv:zwlr-layer-surface-v1-state layer-surface) state
          (srv:zwlr-layer-surface-v1-pending layer-surface) state
          (srv:zwlr-layer-surface-v1-namespace layer-surface) namespace
          (srv:zwlr-layer-surface-v1-surface layer-surface) surface
          (srv:surface-shell-surface surface) layer-surface
          (srv:surface-owner surface)
          (make-instance 'cf:cf-compositor
                         :client client :id (incf *fake-layer-id*)
                         :interface nil :version 1 :headless compositor)
          (srv:surface-committed-p surface) t
          (srv:surface-mapped-p surface) t
          (srv:zwlr-layer-surface-v1-mapped-p layer-surface) t)
    (setf (cf:compositor-surfaces compositor)
          (append (cf:compositor-surfaces compositor) (list surface)))
    (setf (cf:surface-scene-node surface)
          (scene:scene-add-node (cf:compositor-scene compositor)
                                (scene:make-buffer-node surface)))
    layer-surface))

(deftest a-layer-rule-decides-the-layer-a-surface-is-drawn-in
  (with-rattoon (compositor)
    (let ((layer-surface (add-fake-layer-surface compositor :namespace "waybar"
                                                           :layer :bottom)))
      (ok (eq :bottom (cf:effective-layer compositor layer-surface))
          "with no rule the client's own layer is used")
      (setf (rattoon:compositor-layer-rules compositor)
            '((:namespace "waybar" :layer :top)))
      (ok (eq :top (cf:effective-layer compositor layer-surface))
          "a rule puts the bar in the top layer")
      (ok (eq :background (cf:effective-layer compositor
                                               (add-fake-layer-surface
                                                compositor :namespace "swaybg"
                                                           :layer :background)))
          "and a namespace the rule does not name keeps its own"))))

(deftest a-bar-reserves-space-from-the-layout
  (with-rattoon (compositor :width 800 :height 600)
    (add-fake-layer-surface compositor :zone 30)
    (ok (rattoon:sync-usable-area compositor) "the area changed")
    (let* ((output (rattoon:focused-output compositor))
           (region (first (rattoon:output-regions output))))
      (ok (equal '(0 30 800 570)
                 (list (rattoon:region-x region) (rattoon:region-y region)
                       (rattoon:region-width region) (rattoon:region-height region)))
          "the region tree's root is the area the bar leaves")
      (ok (not (rattoon:sync-usable-area compositor))
          "and an unchanged area costs no second layout"))))

;;; ---------------------------------------------------------------------------
;;; Maximize and minimize
;;;
;;; Maximize is a frame's state: the group's area, everything else hidden behind it,
;;; and a recomputed layout on the way back.  Minimize takes a client out of the
;;; arrangement and keeps it, so the way back matters as much as the hiding.

(deftest maximizing-a-frame-fills-the-group-area
  (with-rattoon (compositor :width 1000 :height 600)
    (multiple-value-bind (first-surface) (fake-window compositor)
      (multiple-value-bind (second-surface node toplevel) (fake-window compositor)
        (declare (ignore node))
        (let* ((workspace (rattoon:current-workspace compositor))
               (region (rattoon:current-region compositor))
               (frame (rattoon:workspace-frame-of workspace second-surface)))
          (ok (rattoon:toggle-maximized-window compositor)
              "the focused frame is maximized")
          (ok (rattoon:frame-maximized-p frame))
          (ok (equal (list (rattoon:region-x region) (rattoon:region-y region))
                     (node-position second-surface))
              "the maximized window sits at the group's origin")
          (ok (equal (list second-surface)
                     (rattoon:workspace-visible-clients workspace))
              "and is the only window the layout shows")
          (ok (not (scene:node-visible-p (cf:surface-scene-node first-surface)))
              "while the other frame's window is hidden")
          (destructuring-bind (width height states) (first (configure-shapes toplevel))
            (ok (= (rattoon:region-width region) width)
                "the client is asked for the group's width")
            (ok (= (rattoon:region-height region) height)
                "and its height")
            (ok (member xdg:+xdg-toplevel-state-maximized+ states)
                "and told it is maximized"))
          (ok (rattoon:toggle-maximized-window compositor) "and restored")
          (ok (not (rattoon:frame-maximized-p frame)))
          (ok (scene:node-visible-p (cf:surface-scene-node first-surface))
              "the other frame is back on screen")
          (ok (equal (list first-surface second-surface)
                     (rattoon:workspace-visible-clients workspace))
              "both tabs are shown again")
          (ok (not (member xdg:+xdg-toplevel-state-maximized+
                           (third (first (configure-shapes toplevel)))))
              "and the client is told the state has gone"))))))

(deftest maximizing-a-frame-keeps-the-layouts-margin
  ;; A maximized frame is the group's area, and the group's area is the region inside the
  ;; margin the layout keeps between the outer frames and the edge.  Maximum that ignored
  ;; the margin glued the window to the screen while every other arrangement left a gap,
  ;; which is one arrangement contradicting the other (D227).
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 1)
    (apply-rule-config compositor "(set-gaps :width 8 :margin 12)")
    (multiple-value-bind (surface node toplevel)
        (fake-window compositor :width 100 :height 100)
      (declare (ignore node))
      (let ((region (rattoon:current-region compositor))
            (frame (rattoon:workspace-frame-of (rattoon:current-workspace compositor)
                                               surface)))
        (ok (rattoon:toggle-maximized-window compositor) "the focused frame maximizes")
        (ok (rattoon:frame-maximized-p frame))
        (ok (equal (list (+ 12 (rattoon:region-x region))
                         (+ 12 (rattoon:region-y region)))
                   (node-position surface))
            (format nil "the maximized window is a margin in from the edge, got ~S"
                    (node-position surface)))
        (destructuring-bind (width height states) (first (configure-shapes toplevel))
          (ok (= (- (rattoon:region-width region) 24) width)
              (format nil "and is asked for the width the margin leaves, got ~D" width))
          (ok (= (- (rattoon:region-height region) 24) height)
              (format nil "and its height, got ~D" height))
          (ok (member xdg:+xdg-toplevel-state-maximized+ states)
              "while still being told it is maximized"))
        (ok (rattoon:toggle-maximized-window compositor) "and restored")
        (ok (equal '(12 12) (node-position surface))
            "the frame is back where the layout puts it")))))

(deftest a-client-s-maximize-request-goes-through-the-layout
  (with-rattoon (compositor :width 1000 :height 600)
    (multiple-value-bind (surface node toplevel) (fake-window compositor)
      (declare (ignore node))
      (let ((frame (rattoon:workspace-frame-of (rattoon:current-workspace compositor)
                                               surface)))
        (xdg:xdg-toplevel.set-maximized toplevel)
        (ok (rattoon:frame-maximized-p frame) "set_maximized maximizes the frame")
        (destructuring-bind (width height states) (first (configure-shapes toplevel))
          (declare (ignore height))
          (ok (= 1000 width) "the configure carries the group's width")
          (ok (member xdg:+xdg-toplevel-state-maximized+ states)))
        (xdg:xdg-toplevel.unset-maximized toplevel)
        (ok (not (rattoon:frame-maximized-p frame))
            "unset_maximized restores it")
        (ok (not (member xdg:+xdg-toplevel-state-maximized+
                         (third (first (configure-shapes toplevel)))))
            "and the newest configure has dropped the state")))))

(deftest a-taskbar-s-maximize-request-is-the-same-layout
  (with-rattoon (compositor :width 1000 :height 600)
    (multiple-value-bind (surface node toplevel) (fake-window compositor)
      (declare (ignore node))
      (let ((frame (rattoon:workspace-frame-of (rattoon:current-workspace compositor)
                                               surface)))
        (srv:foreign-toplevel-maximize-requested toplevel t)
        (ok (rattoon:frame-maximized-p frame)
            "a handle's set_maximized maximizes the same frame")
        (srv:foreign-toplevel-maximize-requested toplevel nil)
        (ok (not (rattoon:frame-maximized-p frame)) "and unset restores it")))))

(deftest minimizing-takes-a-window-out-of-the-layout-and-back
  (with-rattoon (compositor :width 1000 :height 600)
    (multiple-value-bind (first-surface) (fake-window compositor)
      (multiple-value-bind (second-surface node toplevel) (fake-window compositor)
        (declare (ignore node))
        (let ((workspace (rattoon:current-workspace compositor)))
          (ok (eq second-surface (rattoon:minimize-focused-window compositor))
              "the focused window is minimized")
          (ok (not (member second-surface (rattoon:workspace-windows workspace)))
              "it leaves the arrangement")
          (ok (eq second-surface (first (rattoon:workspace-minimized workspace)))
              "and is remembered in the group's minimized list")
          (ok (not (scene:node-visible-p (cf:surface-scene-node second-surface)))
              "its pixels are hidden")
          (ok (srv:xdg-toplevel-minimized-p toplevel)
              "and a taskbar is told it is minimized")
          (ok (eq first-surface (rattoon:workspace-focused workspace))
              "the keyboard goes to the window that took its place")
          (ok (equal (list first-surface)
                     (rattoon:workspace-visible-clients workspace))
              "which is now the only tiled window")
          (ok (equal '(0 0) (node-position first-surface))
              "so it takes the whole group again")
          (ok (eq second-surface (rattoon:unminimize-window :compositor compositor))
              "the way back brings it into a frame")
          (ok (member second-surface (rattoon:workspace-windows workspace)))
          (ok (scene:node-visible-p (cf:surface-scene-node second-surface)))
          (ok (not (srv:xdg-toplevel-minimized-p toplevel))
              "and the taskbar state is cleared")
          (ok (eq second-surface (rattoon:workspace-focused workspace))
              "the restored window takes the keyboard"))))))

(deftest activating-a-minimized-window-brings-it-back
  (with-rattoon (compositor :width 1000 :height 600)
    (multiple-value-bind (first-surface) (fake-window compositor)
      (declare (ignore first-surface))
      (multiple-value-bind (second-surface node) (fake-window compositor)
        (declare (ignore node))
        (let ((workspace (rattoon:current-workspace compositor)))
          (rattoon:minimize-focused-window compositor)
          (ok (cf:show-and-focus-surface compositor second-surface)
              "an activation of a minimized window answers true")
          (ok (member second-surface (rattoon:workspace-windows workspace))
              "and puts it back into the layout")
          (ok (null (rattoon:workspace-minimized workspace))
              "with nothing left in the minimized list")
          (ok (eq second-surface (rattoon:workspace-focused workspace))
              "and the keyboard on it"))))))

(deftest a-taskbar-can-hide-and-bring-back-a-window
  (with-rattoon (compositor :width 1000 :height 600)
    (multiple-value-bind (surface node toplevel) (fake-window compositor)
      (declare (ignore node))
      (let ((workspace (rattoon:current-workspace compositor)))
        (srv:foreign-toplevel-minimize-requested toplevel t)
        (ok (not (member surface (rattoon:workspace-windows workspace))))
        (ok (member surface (rattoon:workspace-minimized workspace)))
        (srv:foreign-toplevel-minimize-requested toplevel nil)
        (ok (member surface (rattoon:workspace-windows workspace))
            "a bar that can hide a window can bring it back")
        (ok (null (rattoon:workspace-minimized workspace)))))))

(deftest super-m-maximizes-the-focused-frame
  (with-rattoon (compositor :width 1000 :height 600)
    (multiple-value-bind (surface node) (fake-window compositor)
      (declare (ignore node))
      (cf:inject-key compositor "Super_L" :pressed)
      (ok (cf:handle-key compositor "m" :pressed)
          "Super+m belongs to the compositor")
      (cf:handle-key compositor "m" :released)
      (cf:inject-key compositor "Super_L" :released)
      (ok (rattoon:frame-maximized-p
           (rattoon:workspace-frame-of (rattoon:current-workspace compositor)
                                       surface))
          "and it maximizes the focused frame"))))

(deftest a-click-moves-the-focus-model-with-the-keyboard
  ;; The bug this covers: a press focuses the window through the framework's
  ;; click-to-focus, which is not a command, and the group's focused client stayed on
  ;; the window the person had just left.  Super+m then maximized the other window.
  (with-rattoon (compositor :width 1000 :height 600)
    (multiple-value-bind (first-surface) (fake-window compositor)
      (multiple-value-bind (second-surface) (fake-window compositor)
        (let ((workspace (rattoon:current-workspace compositor))
              (seat (cf:compositor-seat compositor)))
          (ok (eq second-surface (rattoon:workspace-focused workspace))
              "the last-mapped window is the focused one")
          (cf:inject-pointer-motion compositor 50 50)
          (cf:inject-pointer-button compositor :left :pressed)
          (cf:inject-pointer-button compositor :left :released)
          (ok (eq first-surface (srv:seat-keyboard-focus seat))
              "a press gives the clicked window the keyboard")
          (ok (eq first-surface (rattoon:workspace-focused workspace))
              "and the group's focused client follows it")
          (ok (rattoon:toggle-maximized-window compositor)
              "maximizing the focused window answers with a frame")
          (ok (rattoon:frame-maximized-p
               (rattoon:workspace-frame-of workspace first-surface))
              "the clicked window's frame is the one that maximizes")
          (ok (not (rattoon:frame-maximized-p
                    (rattoon:workspace-frame-of workspace second-surface)))
              "and the window it replaced is left alone"))))))

(deftest following-the-mouse-moves-the-focus-model-with-the-keyboard
  (with-rattoon (compositor :width 1000 :height 600)
    (multiple-value-bind (first-surface) (fake-window compositor)
      (multiple-value-bind (second-surface) (fake-window compositor)
        (let ((workspace (rattoon:current-workspace compositor)))
          (ok (eq second-surface (rattoon:workspace-focused workspace))
              "the last-mapped window is the focused one")
          (rattoon:set-focus-follows-mouse compositor t)
          (cf:inject-pointer-motion compositor 50 50)
          (ok (eq first-surface
                  (srv:seat-keyboard-focus (cf:compositor-seat compositor)))
              "resting the pointer over a window gives it the keyboard")
          (ok (eq first-surface (rattoon:workspace-focused workspace))
              "and the group's focused client follows it"))))))

(deftest activating-a-window-shows-its-group-and-focuses-it
  (with-rattoon (compositor :width 1000 :height 600)
    (multiple-value-bind (window node) (fake-window compositor)
      (declare (ignore node))
      (let* ((first (rattoon:current-workspace compositor))
             (second (rattoon:workspace-named "2")))
        (rattoon:assign-client :client window
                               :region (rattoon:current-region compositor)
                               :group second :compositor compositor)
        (rattoon:switch-workspace "1" :compositor compositor)
        (ok (eq first (rattoon:current-workspace compositor))
            "group one is the one on screen")
        (ok (cf:show-and-focus-surface compositor window)
            "an activation of a window in group two is answered")
        (ok (eq second (rattoon:current-workspace compositor))
            "and the group it belongs to is shown")
        (ok (eq window (rattoon:workspace-focused second))
            "with the window as its focused client")
        (ok (eq window (srv:seat-keyboard-focus (cf:compositor-seat compositor)))
            "and the keyboard on it")))))

(deftest a-click-on-another-screen-makes-it-the-focused-one
  (with-rattoon (compositor :width 400 :height 300)
    (let ((second (rattoon:add-output :compositor compositor :name "SECOND-1"
                                     :x 0 :y 0 :width 320 :height 240
                                     :workspace-count 2)))
      (rattoon:relayout-outputs compositor)
      (let* ((first (first (rattoon:compositor-outputs compositor)))
             (region (rattoon:output-primary-region second)))
        (multiple-value-bind (window node) (fake-window compositor)
          (declare (ignore node))
          (rattoon:assign-client :client window :region region
                                 :group (rattoon:region-group region "1")
                                 :compositor compositor)
          (setf (rattoon:focused-output compositor) first)
          (cf:inject-pointer-motion compositor 450 50)
          (ok (eq window (nth-value 0 (cf:surface-under-cursor compositor)))
              "the pointer is over the window on the second screen")
          (cf:inject-pointer-button compositor :left :pressed)
          (cf:inject-pointer-button compositor :left :released)
          (ok (eq window (srv:seat-keyboard-focus (cf:compositor-seat compositor)))
              "the press gives that window the keyboard")
          (ok (eq second (rattoon:focused-output compositor))
              "and the screen it is on becomes the focused one")
          (ok (rattoon:toggle-maximized-window compositor)
              "maximizing the focused window answers with a frame")
          (ok (rattoon:frame-maximized-p
               (rattoon:workspace-frame-of (rattoon:region-selection region)
                                           window))
              "which is that window's frame"))))))

;;; ---------------------------------------------------------------------------
;;; Closing, killing and the scratchpad
;;;
;;; A close is a request a client may refuse, so the test checks the request; a kill
;;; ends the connection, which is the only thing a client cannot ignore.  The
;;; scratchpad keeps a window out of every arrangement and puts it back over one.

(deftest closing-a-window-asks-its-client
  (with-rattoon (compositor)
    (multiple-value-bind (surface node toplevel) (fake-window compositor)
      (declare (ignore node))
      (ok (eq surface (rattoon:close-window :compositor compositor))
          "the focused window is the one asked to close")
      (ok (recording-toplevel-closed toplevel)
          "and its client receives xdg_toplevel.close")
      (ok (eq surface (rattoon:close-window :compositor compositor))
          "asking a second time is harmless")
      (setf (rattoon:workspace-focused (rattoon:current-workspace compositor)) nil)
      (ok (null (rattoon:close-window :compositor compositor))
          "with nothing focused there is nothing to close"))))

(deftest killing-a-window-ends-its-client
  (with-rattoon (compositor)
    (multiple-value-bind (surface node) (fake-window compositor)
      (declare (ignore node))
      (let ((client (srv:resource-client surface)))
        (ok (eq surface (rattoon:kill-window :compositor compositor))
            "the focused window's client is the one killed")
        (ok (srv:client-closed-p client)
            "and its connection is over, which no client can ignore")))))

(deftest the-scratchpad-hides-a-window-and-shows-it-over-the-group
  (with-rattoon (compositor :width 1000 :height 600)
    (multiple-value-bind (surface node) (fake-window compositor :width 300 :height 200)
      (declare (ignore node))
      (let* ((workspace (rattoon:current-workspace compositor))
             (region (rattoon:current-region compositor)))
        (ok (eq surface (rattoon:move-window-to-scratchpad compositor))
            "the focused window moves to the scratchpad")
        (ok (member surface (rattoon:compositor-scratchpad compositor)))
        (ok (not (member surface (rattoon:workspace-windows workspace)))
            "and leaves the arrangement")
        (ok (not (scene:node-visible-p (cf:surface-scene-node surface))))
        (ok (eq surface (rattoon:scratchpad-toggle compositor))
            "the toggle shows it")
        (ok (member surface (rattoon:workspace-windows workspace)))
        (let ((frame (rattoon:workspace-frame-of workspace surface)))
          (ok (member frame (rattoon:workspace-floating-frames workspace))
              "as a floating frame, outside the tiling")
          (ok (equal (list (floor (- (rattoon:region-width region) 300) 2)
                           (floor (- (rattoon:region-height region) 200) 2)
                           300 200)
                     (rattoon:frame-rect frame))
              "centred in the region at the size the client chose"))
        (ok (scene:node-visible-p (cf:surface-scene-node surface)))
        (ok (null (rattoon:scratchpad-toggle compositor))
            "the toggle hides it again")
        (ok (not (member surface (rattoon:workspace-windows workspace))))
        (ok (not (scene:node-visible-p (cf:surface-scene-node surface))))
        (ok (member surface (rattoon:compositor-scratchpad compositor))
            "and it waits on the scratchpad for the next show")))))

(deftest the-scratchpad-shows-over-whichever-group-is-selected
  (with-rattoon (compositor :workspace-count 3)
    (multiple-value-bind (surface node) (fake-window compositor)
      (declare (ignore node))
      (let ((first (rattoon:current-workspace compositor)))
        (rattoon:move-window-to-scratchpad compositor)
        (let ((second (rattoon:switch-workspace "2" :compositor compositor)))
          (ok (eq surface (rattoon:scratchpad-toggle compositor))
              "the scratchpad shows on the group that is selected")
          (ok (member surface (rattoon:workspace-windows second)))
          (ok (not (member surface (rattoon:workspace-windows first)))
              "and not on the group it was moved from")
          (ok (null (rattoon:scratchpad-toggle compositor))
              "the toggle hides it")
          (rattoon:switch-workspace "1" :compositor compositor)
          (ok (eq surface (rattoon:scratchpad-toggle compositor))
              "and it comes back on whichever group is showing now")
          (ok (member surface (rattoon:workspace-windows first))))))))

;;; ---------------------------------------------------------------------------
;;; Rules that reapply
;;;
;;; A rule is about where a new window goes; :REAPPLY is the file asking for the windows
;;; that are already there to be put where the rule says, which is what reloading a
;;; stricter rule requires.

(defun load-config-text (compositor text)
  "Load TEXT as a configuration into COMPOSITOR and return COMPOSITOR."
  (let* ((directory (make-test-directory))
         (path (merge-pathnames "init.lisp" directory)))
    (with-open-file (out path :direction :output :if-exists :supersede
                              :if-does-not-exist :create)
      (write-string text out))
    (unwind-protect
         (rattoon.init:load-config compositor path)
      (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))))

(deftest a-rule-with-reapply-moves-a-window-that-is-already-there
  (with-rattoon (compositor :workspace-count 3)
    (multiple-value-bind (surface node) (fake-window compositor :app-id "editor")
      (declare (ignore node))
      (load-config-text compositor
                         "(add-window-rule :app-id \"editor\" :workspace \"2\" :reapply t)")
      (ok (member surface (rattoon:workspace-windows
                           (rattoon:workspace-named "2" compositor)))
          "the rule moved the window that was already on screen")
      (ok (not (member surface (rattoon:workspace-windows
                                (rattoon:workspace-named "1" compositor))))
          "and it is no longer in the group it started in"))))

(deftest a-rule-without-reapply-leaves-the-window-alone
  (with-rattoon (compositor :workspace-count 3)
    (multiple-value-bind (surface node) (fake-window compositor :app-id "editor")
      (declare (ignore node))
      (load-config-text compositor "(add-window-rule :app-id \"editor\" :workspace \"2\")")
      (ok (member surface (rattoon:workspace-windows
                           (rattoon:workspace-named "1" compositor)))
          "the window stays where it was")
      (ok (not (member surface (rattoon:workspace-windows
                                (rattoon:workspace-named "2" compositor))))
          "because the rule is about the next window, not this one"))))

(deftest a-rule-gives-a-floating-window-the-size-it-names
  (with-rattoon (compositor :width 800 :height 600)
    (load-config-text compositor "(add-window-rule :app-id \"player\" :float t :size \"320x200\")")
    (multiple-value-bind (surface node) (fake-window compositor :app-id "player"
                                                       :width 640 :height 480)
      (declare (ignore node surface))
      (let ((frame (first (rattoon:workspace-floating-frames
                           (rattoon:current-workspace compositor)))))
        (ok (equal '(320 200) (cddr (rattoon:frame-rect frame)))
            "the floating frame is the size the rule names, not the client's request")))))

(deftest a-reapply-rule-resizes-a-window-already-floating
  (with-rattoon (compositor :width 800 :height 600)
    (load-config-text compositor "(add-window-rule :app-id \"player\" :float t)")
    (fake-window compositor :app-id "player" :width 640 :height 480)
    (load-config-text
     compositor
     "(add-window-rule :app-id \"player\" :float t :size '(400 300) :reapply t)")
    (let ((frame (first (rattoon:workspace-floating-frames
                         (rattoon:current-workspace compositor)))))
      (ok (equal '(400 300) (cddr (rattoon:frame-rect frame)))
          "a reapply rule resizes the window that is already floating"))))

;;; ---------------------------------------------------------------------------
;;; Layer rules that name an output, refuse a zone, or hide the bar
;;;
;;; A rule is the compositor's answer for a namespace: it can name one output, it can
;;; decide that the client's exclusive zone is not honoured, and it can get the bar out
;;; of a fullscreen window's way.

(deftest a-layer-rule-may-name-one-output
  (with-rattoon (compositor :width 800 :height 600)
    (let* ((second (rattoon:add-output :compositor compositor :name "SECOND-1"
                                       :x 800 :y 0 :width 640 :height 480))
           (second-state (rattoon:output-headless second))
           (bar (add-fake-layer-surface compositor :namespace "bar" :layer :top))
           (surface (srv:zwlr-layer-surface-v1-surface bar)))
      (setf (rattoon:compositor-layer-rules compositor)
            (list (list :namespace "bar" :layer :background :output "SECOND-1"
                        :exclusive :client :hide nil)))
      (setf (cf:surface-output surface) second-state)
      (ok (eq :background (cf:effective-layer compositor bar))
          "the rule applies on the output it names")
      (setf (cf:surface-output surface) (cf:compositor-primary-output compositor))
      (ok (eq :top (cf:effective-layer compositor bar))
          "and the same bar keeps its own layer on another"))))

(deftest a-layer-rule-can-refuse-an-exclusive-zone
  (with-rattoon (compositor :width 800 :height 600)
    (let ((bar (add-fake-layer-surface compositor :zone 30)))
      (setf (rattoon:compositor-layer-rules compositor)
            (list (list :namespace "waybar" :layer :top :exclusive :ignore :hide nil)))
      (multiple-value-bind (x y width height)
          (cf:layer-usable-area compositor
                                :output (cf:compositor-primary-output compositor))
        (declare (ignore x y))
        (ok (= 800 width) "an ignored zone reserves no width")
        (ok (= 600 height) "and no height"))
      (ok (= 30 (srv:layer-surface-exclusive-zone bar))
          "although the client still asked for one"))))

(deftest a-smart-hidden-bar-makes-room-for-a-fullscreen-window
  (with-rattoon (compositor :width 800 :height 600)
    (let* ((bar (add-fake-layer-surface compositor :zone 30))
           (bar-surface (srv:zwlr-layer-surface-v1-surface bar)))
      (setf (rattoon:compositor-layer-rules compositor)
            (list (list :namespace "waybar" :layer :top :exclusive :client :hide t)))
      (cf:arrange-layer-surfaces compositor)
      (multiple-value-bind (x y width height)
          (cf:layer-usable-area compositor
                                :output (cf:compositor-primary-output compositor))
        (declare (ignore x y width))
        (ok (= 570 height)
            "the bar reserves its zone while nothing is fullscreen"))
      (ok (scene:node-visible-p (cf:surface-scene-node bar-surface))
          "and it is drawn")
      (multiple-value-bind (window node toplevel) (fake-window compositor)
        (declare (ignore window node))
        (srv:set-toplevel-fullscreen toplevel 800 600)
        (cf:arrange-layer-surfaces compositor)
        (ok (not (scene:node-visible-p (cf:surface-scene-node bar-surface)))
            "a fullscreen window hides the smart-hide bar")
        (multiple-value-bind (x y width height)
            (cf:layer-usable-area compositor
                                  :output (cf:compositor-primary-output compositor))
          (declare (ignore x y width))
          (ok (= 600 height)
              "and its zone stops counting, so the window has the whole output"))
        (srv:unset-toplevel-fullscreen toplevel)
        (cf:arrange-layer-surfaces compositor)
        (ok (scene:node-visible-p (cf:surface-scene-node bar-surface))
            "the bar comes back when fullscreen ends")))))

;;; ---------------------------------------------------------------------------
;;; Publishing the display
;;;
;; What matters is not the fork but the pair of assignments the two commands carry: a
;; compositor that publishes to only one of systemd and D-Bus activation leaves half its
;; services addressing the previous session.  The commands are faked on PATH and their
;; words appended to a log, so the assertions are on the exact argv git would not show.

(defun write-fake-command (directory program log)
  "Write a PROGRAM in DIRECTORY that appends its arguments to LOG, and return its path.

The fake is a two-line shell script: `/bin/sh` is the one interpreter this machine is
certain to have, and the log's path is written into the script rather than passed, because
the point of the fake is that nobody has to remember to pass anything."
  (let ((path (merge-pathnames program directory)))
    (with-open-file (out path :direction :output :if-exists :supersede)
      (format out "#!/bin/sh~%printf '%s\\n' \"$*\" >> '~A'~%" log))
    (wayland.ffi:chmod-path (string-right-trim "/" (namestring path)) #o700)
    path))

(defun call-log (directory)
  "The words every fake in DIRECTORY was given, one line per call, or NIL."
  (let ((path (merge-pathnames "calls.log" directory)))
    (when (probe-file path)
      (uiop:read-file-string path))))

(deftest publishing-tells-both-the-user-manager-and-d-bus
  (let* ((directory (make-test-directory))
         (path (string-right-trim "/" directory))
         (log (namestring (merge-pathnames "calls.log" directory)))
         (saved (uiop:getenv "PATH")))
    (unwind-protect
         (progn
           (write-fake-command directory "systemctl" log)
           (write-fake-command directory "dbus-update-activation-environment" log)
           (setf (uiop:getenv "PATH") path)
           (ok (equal "rattoon-3" (rattoon::publish-display-name "rattoon-3"))
               "the name is answered back")
           (let ((calls (call-log directory)))
             (ok (search "--user set-environment WAYLAND_DISPLAY=rattoon-3" calls)
                 "the user manager is given the session's display")
             (ok (search "--systemd WAYLAND_DISPLAY=rattoon-3" calls)
                 "and so is the D-Bus activation environment")))
      (setf (uiop:getenv "PATH") saved)
      (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))))

(deftest publishing-includes-the-x-display-when-given
  (let* ((directory (make-test-directory))
         (path (string-right-trim "/" directory))
         (log (namestring (merge-pathnames "calls.log" directory)))
         (saved (uiop:getenv "PATH")))
    (unwind-protect
         (progn
           (write-fake-command directory "systemctl" log)
           (write-fake-command directory "dbus-update-activation-environment" log)
           (setf (uiop:getenv "PATH") path)
           (ok (equal "rattoon-5" (rattoon::publish-display-name "rattoon-5" ":7"))
               "the name is answered back")
           (let ((calls (call-log directory)))
             (ok (search "--user set-environment WAYLAND_DISPLAY=rattoon-5 DISPLAY=:7" calls)
                 "the user manager learns both this session's Wayland and X display")
             (ok (search "--systemd WAYLAND_DISPLAY=rattoon-5 DISPLAY=:7" calls)
                 "and so does the D-Bus activation environment")))
      (setf (uiop:getenv "PATH") saved)
      (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))))

(deftest publishing-skips-commands-that-are-not-there
  (let* ((directory (make-test-directory))
         (path (string-right-trim "/" directory))
         (saved (uiop:getenv "PATH")))
    (unwind-protect
         (progn
           (setf (uiop:getenv "PATH") path)
           (ok (equal "rattoon-4" (rattoon::publish-display-name "rattoon-4"))
               "a machine with neither command still answers the name")
           (ok (null (call-log directory))
               "and nothing was run"))
      (setf (uiop:getenv "PATH") saved)
      (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))))

;;; ---------------------------------------------------------------------------
;;; The control surface documents itself
;;;
;;; Package RATTOON's exports are the API (D14): one path for a binding, a script and the
;;; REPL.  A name a person can call but cannot read about is not an API, so every exported
;;; function answers (DOCUMENTATION ... 'FUNCTION) -- the slot accessors through the
;;; docstrings their classes' files attach, the commands through the registry entry
;;; (COMMANDS) prints.

(defun package-slot-accessors ()
  "Every slot reader and writer of a class named in package RATTOON."
  (let ((accessors '()))
    (do-symbols (symbol :rattoon)
      (let ((class (find-class symbol nil)))
        (when (and class (not (typep class 'sb-mop:built-in-class)))
          (ignore-errors (sb-mop:finalize-inheritance class))
          (dolist (slot (or (ignore-errors (sb-mop:class-direct-slots class)) '()))
            ;; A structure slot definition answers no readers on SBCL, which is why a
            ;; DEFSTRUCT accessor's docstring is attached to the name in its file.
            (dolist (reader (ignore-errors
                              (sb-mop:slot-definition-readers slot)))
              (pushnew reader accessors))
            (dolist (writer (ignore-errors
                              (sb-mop:slot-definition-writers slot)))
              (pushnew writer accessors))))))
    accessors))

(deftest every-exported-function-documents-itself
  (let ((accessors (package-slot-accessors))
        (undocumented '()))
    (do-external-symbols (symbol :rattoon)
      (when (and (fboundp symbol)
                 (not (member symbol accessors))
                 (not (documentation symbol 'function)))
        (push symbol undocumented)))
    (ok (null undocumented)
        (format nil "exported with no docstring: ~{~A~^, ~}"
                (mapcar #'symbol-name undocumented)))))

;;; ---------------------------------------------------------------------------
;;; The stall guard
;;; ---------------------------------------------------------------------------
;;
;; The guard is the only thing that runs when the reactor does not, and it is the only
;; way out of a session whose cycle wedged: the keyboard is grabbed by the process, so a
;; hang is a VT nothing can leave (rattoon/src/session.lisp, "The stall guard").  Its
;; two answers are checked without a process and without a wedged thread: the test
;; supplies ON-STALL instead of the exit, and drives the heartbeat itself.

(deftest a-cycle-moves-the-heartbeat
  (let ((session (make-instance 'rattoon:session :mode :headless :compositor nil)))
    (ok (null (rattoon:session-beat session)) "nothing has cycled yet")
    (let ((first (rattoon:note-cycle session)))
      (ok (numberp first) "a finished cycle is a timestamp")
      (ok (>= (rattoon:note-cycle session) first)
          "the beat does not go backwards"))))

(deftest a-stalled-loop-is-ended-once-and-a-live-one-is-not
  (let* ((session (make-instance 'rattoon:session :mode :headless :compositor nil))
         (fired '()))
    (unwind-protect
         (progn
           (rattoon:start-stall-guard
            session :seconds 0.5
            :on-stall (lambda (session seconds)
                        (declare (ignore session))
                        (push seconds fired)))
           ;; A loop that keeps finishing cycles is not a hang, however slow the cycles
           ;; are: the guard is measuring the gap between two of them.
           (loop repeat 6
                 do (sleep 0.1)
                    (rattoon:note-cycle session))
           (ok (null fired) "a loop that finishes cycles is left alone")
           ;; Nothing moves the beat now, so the answer comes within the limit plus one
           ;; turn of the guard's quarter-second check.
           (let ((deadline (+ (get-internal-real-time)
                              (* 5 internal-time-units-per-second))))
             (loop while (and (null fired) (< (get-internal-real-time) deadline))
                   do (sleep 0.02)))
           (ok (= 1 (length fired)) "a stalled loop is reported exactly once")
           (ok (and (first fired) (>= (first fired) 0.5))
               "the report carries how long the loop was silent"))
      (rattoon:stop-stall-guard session))))

;;; ---------------------------------------------------------------------------
;;; A client that does not take the size it was given
;;; ---------------------------------------------------------------------------
;;
;; The configure that arrives with a map is the one a client is least likely to take:
;; Firefox, given a size that is nearly the output's width, keeps the window it started
;; with and shows no sign of it until something else asks (D241).  The compositor asks
;; again on the commit that disagrees, and exactly once per size, so a client clamped by
;; its own maximum is not fought over every frame.

(deftest a-disagreeing-commit-is-asked-once-and-a-taken-size-is-not
  (with-rattoon (compositor :width 800 :height 600)
    (multiple-value-bind (surface node toplevel shell)
        (fake-window compositor :width 200 :height 150 :app-id "a-client")
      (declare (ignore node))
      ;; The map's own layout asks for the slot, and the idle sends it.
      (run-idles compositor)
      (let ((asked-width (srv:xdg-toplevel-configure-width toplevel))
            (asked-height (srv:xdg-toplevel-configure-height toplevel)))
        (ok (and (plusp asked-width) (plusp asked-height))
            "the window was asked for its slot's size")
        (let ((asked (length (recording-toplevel-configures toplevel))))
          ;; The client answers with a window one pixel narrower, which is the shape of
          ;; the bug: a client that took the height and not the width of what it was
          ;; given.
          (setf (srv:xdg-surface-window-geometry shell)
                (list 0 0 (1- asked-width) asked-height))
          (cf:on-surface-commit compositor surface)
          (run-idles compositor)
          (ok (= (1+ asked) (length (recording-toplevel-configures toplevel)))
              "a commit smaller than the slot asks for the slot again")
          ;; The client answers the same way again.  One repeat is the whole policy: a
          ;; client whose maximum is smaller than its slot would otherwise be asked on
          ;; every frame.
          (cf:on-surface-commit compositor surface)
          (run-idles compositor)
          (ok (= (1+ asked) (length (recording-toplevel-configures toplevel)))
              "the repeat is not repeated")
          ;; And a client that took what it was given is left alone.
          (setf (srv:xdg-surface-window-geometry shell)
                (list 0 0 asked-width asked-height))
          (let ((settled (length (recording-toplevel-configures toplevel))))
            (cf:on-surface-commit compositor surface)
            (run-idles compositor)
            (ok (= settled (length (recording-toplevel-configures toplevel)))
                "a client that took its size is not asked again")))))))

;;; ---------------------------------------------------------------------------
;;; Motion: curves, event tables, window transitions and drag physics (D252)
;;; ---------------------------------------------------------------------------

(deftest animation-curves-cover-bezier-springs-and-named-curves
  (let ((linear (rattoon::resolve-animation-curve :linear))
        (bezier (rattoon::resolve-animation-curve '(0.25 0.1 0.25 1.0)))
        (spring (rattoon::resolve-animation-curve '(:spring 1.0 900.0)))
        (elastic (rattoon::resolve-animation-curve :elastic)))
    (ok (= 0.4d0 (funcall (rattoon::animation-curve-function linear) 0.4d0))
        "a linear curve is the identity")
    (ok (= 0d0 (funcall (rattoon::animation-curve-function bezier) 0d0))
        "a Bezier starts at zero")
    (ok (= 1d0 (funcall (rattoon::animation-curve-function bezier) 1d0))
        "and ends at one")
    (ok (< (funcall (rattoon::animation-curve-function bezier) 0.25d0)
           (funcall (rattoon::animation-curve-function bezier) 0.75d0))
        "and rises between them")
    (ok (rattoon::animation-curve-spring-p spring)
        "a spring is marked as its own timeline")
    (ok (< (abs (- (rattoon::spring-value-at 1.0d0 900.0d0 0.5d0) 1d0)) 0.01d0)
        "a critically damped spring reaches its target without overshoot")
    (ok (> (rattoon::spring-value-at 0.25d0 700.0d0 0.15d0) 1.0d0)
        "an underdamped spring overshoots")
    (ok (rattoon::animation-curve-spring-p elastic)
        "the built-in elastic curve is a spring")
    (ok (rattoon::animation-curve-p
         (progn (rattoon:define-curve :test-curve '(0 0 1 1))
                (rattoon::resolve-animation-curve :test-curve)))
        "a named curve resolves by its registered name")
    (rattoon::clear-custom-curves)
    (ok (signals (rattoon::resolve-animation-curve :test-curve))
        "clearing the registry forgets the name")
    (ok (signals (rattoon::resolve-animation-curve :no-such-curve))
        "an unknown curve is refused")))

(deftest animation-event-tables-are-configured-independently
  (with-rattoon (compositor :width 400 :height 300)
    (apply-rule-config compositor
                       "(set-animations :enabled t :duration 0.2 :curve :linear
                          :windows-in '(:enabled t :duration 0.3 :curve :ease-out
                                        :style :popin :scale 0.4)
                          :workspaces '(:enabled nil :style :slide)
                          :windows-drag '(:physics t :stiffness 0 :damping 999))")
    (ok (rattoon::animation-settings-enabled
         (rattoon::animation-settings-of compositor)))
    (ok (< (abs (- 0.2d0 (rattoon::animation-settings-duration
                          (rattoon::animation-settings-of compositor))))
           1d-5))
    (ok (eq :linear (rattoon::animation-settings-curve
                     (rattoon::animation-settings-of compositor))))
    (multiple-value-bind (active duration curve)
        (rattoon::event-animation-timing compositor :windows-in)
      (ok active)
      (ok (< (abs (- 0.3d0 duration)) 1d-5)
          "the event overrides the top-level duration")
      (ok (eq :ease-out (rattoon::animation-event-curve
                         (rattoon::animation-event-settings compositor :windows-in))))
      (ok curve "the event's curve resolves")
      (ok (eq :popin (rattoon::event-style compositor :windows-in)))
      (ok (< (abs (- 0.4d0 (rattoon::event-scale compositor :windows-in))) 1d-5)))
    (ok (not (nth-value 0 (rattoon::event-animation-timing compositor :workspaces)))
        "an event can switch its own transition off")
    (ok (eq :slide (rattoon::event-style compositor :workspaces)))
    (let ((drag (rattoon::animation-event-settings compositor :windows-drag)))
      (ok (rattoon::animation-event-physics drag) "drag physics is switched on")
      (ok (= 1d0 (rattoon::animation-event-stiffness drag))
          "a below-range stiffness is clamped to its floor")
      (ok (= 100d0 (rattoon::animation-event-damping drag))
          "an above-range damping is clamped to its ceiling"))
    (rattoon::begin-configuration compositor)
    (let ((settings (rattoon::animation-settings-of compositor)))
      (ok (rattoon::animation-settings-enabled settings) "a reload leaves the master on")
      (ok (zerop (rattoon::animation-settings-duration settings))
          "and resets the default duration to instant")
      (ok (eq :ease-out-cubic (rattoon::animation-settings-curve settings))
          "and the default curve"))))

(deftest a-new-window-popin-opens-from-a-scaled-transparent-state
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 1)
    (let ((now 0d0))
      (let ((rattoon::*animation-clock* (lambda () now)))
        (apply-rule-config compositor
                           "(set-animations :windows-in '(:style :popin :scale 0.5
                                             :duration 0.2 :curve :linear))")
        (multiple-value-bind (surface node) (fake-window compositor :title "one")
          (declare (ignore surface))
          (let ((start-x (scene:node-x node))
                (start-y (scene:node-y node)))
            (ok (= 0d0 (scene:node-opacity node))
                "the window starts transparent")
            (ok (< (scene:node-scale-x node) 0.6d0)
                "and scaled down from its slot")
            (ok (not (= start-x 0))
                "the popin is centred rather than anchored at its top-left")
            (ok (= (scene:node-scale-x node) (scene:node-scale-y node))
                "both axes scale together")
            (setf now 0.1d0)
            (rattoon::tick-animations compositor :now now)
            (ok (< (abs (- (scene:node-opacity node) 0.5d0)) 1d-5)
                "half way the fade is half done")
            (ok (< 0.5d0 (scene:node-scale-x node) 1d0)
                "and the window is growing back")
            (setf now 0.3d0)
            (rattoon::tick-animations compositor :now now)
            (ok (= 1d0 (scene:node-opacity node)) "the transition ends opaque")
            (ok (= 1d0 (scene:node-scale-x node))
                "at its full size")
            (ok (= 0 (scene:node-x node))
                "and at the slot the layout gave it")
            (ok (= 0 (scene:node-y node)))
            (ok (not (= start-x (scene:node-x node)))
                "returned from its popin offset")
            (ok (not (= start-y (scene:node-y node))))))))))

(deftest moving-a-window-animates-between-its-old-and-new-slots
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 1)
    (let ((now 0d0))
      (let ((rattoon::*animation-clock* (lambda () now)))
        (multiple-value-bind (first node1) (fake-window compositor :title "one")
          (declare (ignore first node1))
          (multiple-value-bind (second node2) (fake-window compositor :title "two")
            (declare (ignore second))
            (apply-rule-config compositor
                               "(set-animations :windows-move '(:duration 0.2 :curve :linear)
                                               :windows-resize '(:enabled nil))")
            (let* ((group (rattoon:current-workspace compositor))
                   (old-x (scene:node-x node2)))
              (setf (rattoon:workspace-layout-setting group :master-ratio) 0.35d0)
              (rattoon:apply-layout compositor)
              (ok (= old-x (scene:node-x node2))
                  "the transition starts from the old slot")
              (setf now 0.1d0)
              (rattoon::tick-animations compositor :now now)
              (let ((mid-x (scene:node-x node2)))
                (ok (= 1d0 (scene:node-scale-x node2))
                    "with resizing disabled the frame keeps its new width")
                (setf now 0.3d0)
                (rattoon::tick-animations compositor :now now)
                (ok (not (= mid-x (scene:node-x node2)))
                    "the halfway position differs from the final one")
                (ok (or (< old-x mid-x (scene:node-x node2))
                        (> old-x mid-x (scene:node-x node2)))
                    "the halfway position lies between the old and new slots")))))))))

(deftest resizing-a-window-stretches-its-frame-between-sizes
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 1)
    (let ((now 0d0))
      (let ((rattoon::*animation-clock* (lambda () now)))
        (multiple-value-bind (first node1) (fake-window compositor :title "one")
          (declare (ignore first))
          (fake-window compositor :title "two")
          (apply-rule-config compositor
                             "(set-animations :windows-move '(:enabled nil)
                                             :windows-resize '(:duration 0.2 :curve :linear))")
          (let ((group (rattoon:current-workspace compositor)))
            (setf (rattoon:workspace-layout-setting group :master-ratio) 0.35d0)
            (rattoon:apply-layout compositor)
            (ok (= 1d0 (scene:node-scale-x node1))
                "the client's own pixels are not stretched by a resize animation")
            (ok (scene:node-clip-rect node1)
                "the client is clipped to the animating content rectangle")
            (setf now 0.1d0)
            (rattoon::tick-animations compositor :now now)
            (ok (= 1d0 (scene:node-scale-x node1))
                "still unstretched half way")
            (let ((clip (scene:node-clip-rect node1)))
              (ok (and clip (< 0 (third clip)))
                  "the clip is still a live content rectangle"))
            (setf now 0.3d0)
            (rattoon::tick-animations compositor :now now)
            (ok (null (scene:node-clip-rect node1))
                "and the clip is released when the animation settles")
            (ok (= 1d0 (scene:node-scale-x node1)))))))))

(deftest cancelling-an-animation-matches-list-keys-by-value
  ;; List keys such as `(:BORDER FRAME)` are built fresh at every call, so a cancel
  ;; has to compare the key's contents rather than the cons itself.  Missing that leaves
  ;; the old animation running beside its replacement, and its later finish restores a
  ;; stale state over the new one (D254).
  (with-rattoon (compositor)
    (let ((finished nil))
      (let ((key (list :probe 7)))
        (ok (rattoon::start-animation compositor
                                      :key key
                                      :duration 1d0
                                      :curve :linear
                                      :update (lambda (progress) (declare (ignore progress)))
                                      :finish (lambda () (setf finished t)))
            "the animation starts")
        (ok (rattoon::cancel-animation compositor (copy-list key))
          "a fresh equal key cancels it")
        (ok finished "and its finish restores the scene")
        (ok (null (rattoon::compositor-animations compositor))
            "with the animation removed from the clock")))))

(deftest a-client-commit-during-a-resize-animation-refreshes-its-geometry-clip
  ;; A layout animation owns the client's visual position and clip, so ON-SURFACE-COMMIT
  ;; skips the position resync.  The client's window-geometry clip is a different
  ;; thing: it changes with the buffer the client commits in answer to the resize
  ;; configure.  Left stale, the new wider buffer is clipped to the old width forever --
  ;; a stack terminal that got wider showed its old width with frame background beside
  ;; it (D254).
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 1)
    (let ((now 0d0))
      (let ((rattoon::*animation-clock* (lambda () now)))
        (multiple-value-bind (surface node toplevel shell)
            (fake-window compositor :width 400 :height 300 :title "one")
          (declare (ignore node toplevel))
          (fake-window compositor :width 400 :height 300 :title "two")
          (setf (srv:xdg-surface-window-geometry shell) (list 0 0 400 300))
          (apply-rule-config compositor
                             "(set-animations :windows-move '(:enabled nil)
                                             :windows-resize '(:duration 0.2 :curve :linear))")
          (let ((group (rattoon:current-workspace compositor)))
            (rattoon:apply-layout compositor)
            (setf (rattoon:workspace-layout-setting group :master-ratio) 0.35d0)
            (rattoon:apply-layout compositor)
            (let* ((frame (rattoon:window-frame surface compositor))
                   (rect (rest (find frame
                                     (rattoon:workspace-frame-rects group 0 0 800 600)
                                     :key #'first :test #'eq))))
              (destructuring-bind (frame-x frame-y frame-width frame-height) rect
                (multiple-value-bind (content-x content-y new-width new-height)
                    (rattoon:frame-content-rect
                     (rattoon::frame-drawing-decoration frame)
                     frame-x frame-y frame-width frame-height)
                  (declare (ignore content-x content-y))
                  (ok (not (= new-width 400))
                      "the layout gave the frame a new content width")
                  ;; The client answers the configure with a buffer of its new slot.
                  (setf (srv:surface-current-buffer surface)
                        (make-mapped-buffer new-width new-height)
                        (srv:xdg-surface-window-geometry shell)
                        (list 0 0 new-width new-height))
                  (cf:on-surface-commit compositor surface)
                  (ok (equal (list 0 0 new-width new-height)
                             (scene:buffer-node-clip (cf:surface-scene-node surface)))
                      "the geometry clip follows the client's new window geometry")
                  (setf now 0.3d0)
                  (rattoon::tick-animations compositor :now now)
                  (ok (null (scene:node-clip-rect (cf:surface-scene-node surface)))
                      "and the animation releases its own clip when it settles"))))))))))

(deftest a-new-layout-animation-cancels-the-one-it-replaces
  ;; Two layout changes inside one transition's settle time must not leave both
  ;; timelines running: the old one ends earlier, and the second would restore a clip
  ;; it captured while the first was still painting (D254).
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 1)
    (let ((now 0d0))
      (let ((rattoon::*animation-clock* (lambda () now)))
        (multiple-value-bind (first node1) (fake-window compositor :title "one")
          (declare (ignore first))
          (fake-window compositor :title "two")
          (apply-rule-config compositor
                             "(set-animations :windows-move '(:enabled nil)
                                             :windows-resize '(:duration 0.2 :curve :linear))")
          (let* ((group (rattoon:current-workspace compositor))
                 (frame (rattoon:window-frame first compositor)))
            (setf (rattoon:workspace-layout-setting group :master-ratio) 0.35d0)
            (rattoon:apply-layout compositor)
            (setf now 0.1d0)
            (rattoon::tick-animations compositor :now now)
            (setf (rattoon:workspace-layout-setting group :master-ratio) 0.45d0)
            (rattoon:apply-layout compositor)
            (ok (= 1 (count-if (lambda (animation)
                                 (equal (rattoon::animation-key animation)
                                        (list :layout-frame frame)))
                               (rattoon::compositor-animations compositor)))
                "the second layout change replaces the frame's animation")
            (setf now 0.25d0)
            (rattoon::tick-animations compositor :now now)
            (setf now 0.4d0)
            (rattoon::tick-animations compositor :now now)
            (ok (null (scene:node-clip-rect node1))
                "the client's clip is released once the last animation settles")))))))

(deftest unfocused-windows-are-shaded-and-focus-fades-the-shade
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 1)
    (let ((now 0d0))
      (let ((rattoon::*animation-clock* (lambda () now)))
        (multiple-value-bind (first surface1) (fake-window compositor :title "one")
          (declare (ignore surface1))
          (fake-window compositor :title "two")
          (apply-rule-config compositor
                             "(set-animations :dim-unfocused '(:dim 0.3 :duration 0.2
                                                              :curve :linear)
                                              :border '(:enabled nil))")
          (rattoon:apply-layout compositor)
          (let* ((frame1 (rattoon:window-frame first compositor))
                 (nodes1 (rattoon:frame-decoration-nodes frame1))
                 (shade1 (rattoon::frame-decoration-nodes-shade nodes1)))
            (ok shade1 "the frame has a shade node")
            (ok (scene:node-visible-p shade1) "an unfocused window's shade is shown")
            (ok (<= 75 (ldb (byte 8 24) (scene:rect-node-color shade1)) 78)
                "the shade has the configured dim")
            (ok (= 0d0 (scene:node-opacity shade1))
                "the fade starts at zero")
            (setf now 0.1d0)
            (rattoon::tick-animations compositor :now now)
            (ok (< (abs (- (scene:node-opacity shade1) 0.5d0)) 1d-5)
                "half way the shade is half faded in")
            (setf now 0.3d0)
            (rattoon::tick-animations compositor :now now)
            (ok (= 1d0 (scene:node-opacity shade1))
                "and settles at full dim")
            (rattoon:focus-window :direction :next :compositor compositor)
            (setf now 0.4d0)
            (rattoon::tick-animations compositor :now now)
            (ok (< (scene:node-opacity shade1) 1d0)
                "focusing the window fades its shade out")))))))

(deftest a-window-rule-opacity-fades-in
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 1)
    (let ((now 0d0))
      (let ((rattoon::*animation-clock* (lambda () now)))
        (apply-rule-config compositor
                           "(add-window-rule :app-id \"dialog\" :opacity 0.5)
                            (set-animations :windows-opacity '(:duration 0.2 :curve :linear))")
        (multiple-value-bind (surface node) (fake-window compositor :app-id "dialog")
          (declare (ignore surface))
          (ok (= 1d0 (scene:node-opacity node))
              "the fade starts from the current appearance")
          (setf now 0.1d0)
          (rattoon::tick-animations compositor :now now)
          (ok (< (abs (- (scene:node-opacity node) 0.75d0)) 1d-5)
              "half way the window is half faded")
          (setf now 0.3d0)
          (rattoon::tick-animations compositor :now now)
          (ok (< (abs (- (scene:node-opacity node) 0.5d0)) 1d-5)
              "and settles at the rule's opacity"))))))

(deftest minimizing-a-floating-window-shrinks-and-fades-it
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 1)
    (let ((now 0d0))
      (let ((rattoon::*animation-clock* (lambda () now)))
        (apply-rule-config compositor
                           "(add-window-rule :app-id \"dialog\" :float t)
                            (set-animations :windows-minimize '(:scale 0.5 :duration 0.2
                                                               :curve :linear))")
        (multiple-value-bind (surface frame) (launch-a-floating-window compositor)
          (declare (ignore frame))
          (let ((node (cf:surface-scene-node surface)))
            (rattoon:minimize-window surface compositor)
            (ok (scene:node-visible-p node)
                "the minimizing window stays visible while it fades")
            (ok (= 1d0 (scene:node-opacity node))
                "starting fully opaque")
            (setf now 0.1d0)
            (rattoon::tick-animations compositor :now now)
            (ok (< (abs (- (scene:node-opacity node) 0.5d0)) 1d-5)
                "half way it is half faded")
            (ok (< (scene:node-scale-x node) 1d0)
                "and shrinking")
            (setf now 0.3d0)
            (rattoon::tick-animations compositor :now now)
            (ok (not (scene:node-visible-p node))
                "when the transition ends the window is hidden")
            (ok (eq surface (rattoon:unminimize-window :window surface
                                                       :compositor compositor))
                "it can be restored")
            (ok (scene:node-visible-p node) "the restore shows it again")
            (setf now 0.4d0)
            (rattoon::tick-animations compositor :now now)
            (ok (< (scene:node-opacity node) 1d0)
                "playing the timeline back from a faded state")
            (setf now 0.6d0)
            (rattoon::tick-animations compositor :now now)
            (ok (= 1d0 (scene:node-opacity node))
                "and settling at full opacity")
            (ok (= 1d0 (scene:node-scale-x node)))))))))

(deftest a-closing-window-fades-out-before-its-nodes-are-removed
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 1)
    (let ((now 0d0))
      (let ((rattoon::*animation-clock* (lambda () now)))
        (multiple-value-bind (surface node) (fake-window compositor :title "one")
          (apply-rule-config compositor
                             "(set-animations :windows-out '(:style :fade :duration 0.2
                                             :curve :linear))")
          (cf:on-surface-pruned compositor surface)
          (ok (null (cf:surface-scene-node surface))
              "the animation takes the client node over from the surface")
          (ok (scene:node-parent node) "and keeps it in the scene")
          (ok (= 1d0 (scene:node-opacity node)) "starting fully visible")
          (setf now 0.1d0)
          (rattoon::tick-animations compositor :now now)
          (ok (< (abs (- (scene:node-opacity node) 0.5d0)) 1d-5)
              "half way it is half faded")
          (setf now 0.3d0)
          (rattoon::tick-animations compositor :now now)
          (ok (null (scene:node-parent node))
              "when the transition ends the node is removed"))))))

(deftest the-scratchpad-shows-a-dimmed-backdrop-which-fades
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 1)
    (let ((now 0d0))
      (let ((rattoon::*animation-clock* (lambda () now)))
        (apply-rule-config compositor
                           "(set-animations :scratchpad '(:dim 0.5 :blur t :duration 0.2
                                                         :curve :linear))")
        (multiple-value-bind (surface) (fake-window compositor :title "palette")
          (rattoon:move-window-to-scratchpad compositor)
          (rattoon:scratchpad-toggle compositor)
          (let ((backdrop (rattoon::compositor-scratchpad-dim compositor)))
            (ok backdrop "showing the scratchpad creates a backdrop")
            (ok (= (round (* 255 0.5d0))
                   (ldb (byte 8 24) (scene:rect-node-color backdrop)))
                "with the configured dim")
            (ok (plusp (scene:rect-node-blur backdrop))
                "and blur when asked")
            (ok (= 0d0 (scene:node-opacity backdrop))
                "the backdrop fades in from transparent")
            (setf now 0.1d0)
            (rattoon::tick-animations compositor :now now)
            (ok (< (abs (- (scene:node-opacity backdrop) 0.5d0)) 1d-5)
                "half way it is half faded in")
            (setf now 0.3d0)
            (rattoon::tick-animations compositor :now now)
            (ok (= 1d0 (scene:node-opacity backdrop)))
            (rattoon:scratchpad-toggle compositor)
            (ok (rattoon::compositor-scratchpad-dim compositor)
                "hiding fades the backdrop out rather than dropping it at once")
            (setf now 0.6d0)
            (rattoon::tick-animations compositor :now now)
            (ok (null (rattoon::compositor-scratchpad-dim compositor))
                "and removes it when the fade ends")))))))

(deftest a-clients-rounded-clip-follows-the-frames-decoration
  (with-rattoon (compositor :width 400 :height 300 :workspace-count 1)
    (apply-rule-config compositor
                       "(set-decoration :border-width 2 :radius 8 :bar :always
                                        :bar-height 20)")
    (multiple-value-bind (surface) (fake-window compositor :title "rounded")
      (rattoon:apply-layout compositor)
      (let ((node (cf:surface-scene-node surface)))
        (ok (equal '(0 0 6 6) (scene:buffer-node-clip-radii node))
            "a top bar leaves only the bottom client corners rounded")
        (apply-rule-config compositor
                           "(set-decoration :border-width 2 :radius 8 :bar :always
                                            :bar-height 20 :bar-position :bottom)")
        (ok (equal '(6 6 0 0) (scene:buffer-node-clip-radii node))
            "a bottom bar rounds the top corners instead")
        (apply-rule-config compositor
                           "(set-decoration :border-width 2 :radius 8 :bar :never)")
        (ok (equal '(6 6 6 6) (scene:buffer-node-clip-radii node))
            "with no bar all four client corners follow the inner border radius")
        (apply-rule-config compositor
                           "(set-decoration :border-width 2 :radius 0 :bar :always
                                            :bar-height 20)")
        (ok (null (scene:buffer-node-clip-radii node))
            "a square frame leaves the client's clip square")))))

(deftest dragging-with-physics-deforms-the-window-and-settles
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 1)
    (let ((now 0d0))
      (let ((rattoon::*animation-clock* (lambda () now)))
        (apply-rule-config compositor
                           "(add-window-rule :app-id \"dialog\" :float t)
                            (set-animations :windows-drag '(:physics t :stiffness 36.0
                                                              :damping 6.5 :coupling 100.0
                                                              :pointer-response 2.0
                                                              :max-displacement-px 200.0
                                                              :settle-after-pause-s 0.25))")
        (multiple-value-bind (surface frame) (launch-a-floating-window compositor)
          (let ((node (cf:surface-scene-node surface))
                (root (scene:scene-root (cf:compositor-scene compositor)))
                (background (rattoon::frame-decoration-nodes-background
                             (rattoon::frame-decoration-nodes frame)))
                (border (rattoon::frame-decoration-nodes-border
                         (rattoon::frame-decoration-nodes frame))))
            (cf:inject-key compositor "Super_L" :pressed)
            (cf:inject-pointer-motion compositor 400 300)
            (ok (eq t (cf:inject-pointer-button compositor :left :pressed))
                "the press starts the physics drag")
            (cf:inject-pointer-motion compositor 450 325)
            (ok (not (scene:node-visible-p node))
                "the live client node is replaced by the deformed tiles")
            (let ((pictures (remove-if-not (lambda (child)
                                              (typep child 'scene:snapshot-node))
                                            (scene:node-children root))))
              (ok (= 1 (length pictures))
                  "one snapshot node is drawn for the warped sheet")
              (let ((children (scene:node-children root)))
                (ok (> (position (first pictures) children)
                       (position background children))
                    "the snapshot stays above the frame's background after the drag motion"))
              (ok (scene:node-mesh (first pictures))
                  "the picture carries a mesh")
              (ok (and (scene:node-mesh background) (scene:node-mesh border))
                  "the frame's background and border carry meshes too")
              (setf now (/ 1d0 60d0))
              (rattoon::tick-animations compositor :now now)
              (flet ((deformed-p (node)
                       (let ((mesh (scene:node-mesh node)))
                         (and mesh
                              (some (lambda (index)
                                      (let ((point (elt (scene:mesh-points mesh) index)))
                                        (or (not (= 0 (first point)))
                                            (not (= 0 (second point))))))
                                    '(0 1 2 3))))))
                (ok (deformed-p (first pictures))
                    "the lattice deformation moves the picture's mesh points off their rest grid")
                (ok (deformed-p background)
                    "and the frame background deforms with the client")
                (ok (deformed-p border)
                    "and so does its border")))
            (cf:inject-pointer-button compositor :left :released)
            (cf:inject-key compositor "Super_L" :released)
            (ok (null (cf:compositor-grab compositor)) "the release ends the drag")
            (loop for frame-index from 1 to 240
                  do (setf now (* frame-index (/ 1d0 60d0)))
                     (rattoon::tick-animations compositor :now now)
                     (unless (rattoon::compositor-animations compositor)
                       (return)))
            (ok (null (rattoon::compositor-animations compositor))
                "the sheet settles after release")
            (ok (scene:node-visible-p node)
                "and the live client node is shown again")
            (ok (null (remove-if-not (lambda (child)
                                       (typep child 'scene:snapshot-node))
                                     (scene:node-children root)))
                "with the snapshot tiles removed")
            (ok (null (scene:node-mesh background))
                "and the frame chrome's temporary meshes removed")
            (ok (null (scene:node-mesh border))
                "including the border's")))))))

;;; ---------------------------------------------------------------------------
;;; Named shader effects in transitions
;;; ---------------------------------------------------------------------------

(deftest named-effects-are-validated-configured-and-cleared-on-reload
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 1)
    (apply-rule-config compositor
                       "(define-effect :test-glow
                          :pixel (lambda (u v progress width height)
                                   (declare (ignore progress width height))
                                   (values u v)))
                        (set-animations :windows-in '(:effect :test-glow :duration 0.2
                                                       :curve :linear))")
    (ok (cf.render:find-effect :test-glow)
        "a configuration can define an effect by name")
    (ok (eq :test-glow (rattoon::event-effect compositor :windows-in))
        "and a transition table can name it")
    (ok (signals (rattoon:set-animations :windows-out '(:effect :no-such-effect)))
        "an unknown effect is refused rather than silently ignored")
    (ok (find :test-glow
              (getf (rattoon:animation-settings-summary compositor) :events)
              :key (lambda (plist) (getf plist :effect)))
        "the summary reports the configured effect")
    (rattoon::begin-configuration compositor)
    (ok (null (cf.render:find-effect :test-glow))
        "a reload clears the effect the file registered")
    (ok (cf.render:find-effect :wave)
        "leaving the shipped presets available")
    (ok (null (rattoon::event-effect compositor :windows-in))
        "and resets the event table")))

(deftest a-window-open-effect-fades-to-identity
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 1)
    (let ((now 0d0))
      (let ((rattoon::*animation-clock* (lambda () now)))
        (apply-rule-config compositor
                           "(set-animations :windows-in '(:style :fade :effect :wave
                                                          :duration 0.2 :curve :linear))")
        (multiple-value-bind (surface node) (fake-window compositor :title "one")
          (declare (ignore surface))
          (ok (eq :wave (scene:node-effect node))
              "the opening window starts with the configured effect")
          (ok (= 1d0 (scene:node-effect-progress node))
              "at full strength")
          (setf now 0.1d0)
          (rattoon::tick-animations compositor :now now)
          (ok (< (abs (- (scene:node-effect-progress node) 0.5d0)) 1d-5)
              "half way the effect is half strength")
          (setf now 0.3d0)
          (rattoon::tick-animations compositor :now now)
          (ok (null (scene:node-effect node))
              "when the transition ends the effect is removed")
          (ok (= 1d0 (scene:node-effect-progress node))
              "and the progress restored to the default"))))))

(deftest a-workspace-effect-fades-across-the-switch
  (with-rattoon (compositor :width 800 :height 600 :workspace-count 2)
    (let ((now 0d0))
      (let ((rattoon::*animation-clock* (lambda () now)))
        (multiple-value-bind (first node1) (fake-window compositor :title "one")
          (multiple-value-bind (second node2) (fake-window compositor :title "two")
            (declare (ignore first))
            (let* ((region (rattoon:current-region compositor))
                   (one (rattoon:current-workspace compositor))
                   (two (rattoon:region-group region "2")))
              (rattoon:assign-client :client second
                                     :region region :group two :focus nil
                                     :compositor compositor)
              (rattoon:switch-workspace one :compositor compositor)
              (apply-rule-config compositor
                                 "(set-animations :workspace-duration 0.2 :curve :linear
                                                  :workspaces '(:style :fade :effect :ripple))")
              (rattoon:switch-workspace two :compositor compositor)
              (ok (eq :ripple (scene:node-effect node1))
                  "both groups start with the configured effect")
              (ok (eq :ripple (scene:node-effect node2)))
              (ok (= 1d0 (scene:node-effect-progress node1)))
              (setf now 0.1d0)
              (rattoon::tick-animations compositor :now now)
              (ok (< (abs (- (scene:node-effect-progress node1) 0.5d0)) 1d-5)
                  "half way the effect has faded half way")
              (setf now 0.3d0)
              (rattoon::tick-animations compositor :now now)
              (ok (null (scene:node-effect node1))
                  "when the switch ends the effect is cleared")
              (ok (null (scene:node-effect node2))))))))))

