;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; subcompositor: the commit rule, the placement, and the pixels.
;;;;
;;;; The protocol's point is the commit rule, so most tests are about *when* a
;;;; sub-surface's state becomes visible: a synchronized one waits for its parent's
;;;; commit, a desynchronized one does not, and a desynchronized child of a
;;;; synchronized parent waits anyway.  The pixel assertions use two solid colours, so
;;;; the colour that wins a pixel says which surface's state is current there.
;;;;
;;;; A headless compositor is the fixture because the scene is where a sub-surface is
;;;; drawn: the server half can say where a node should be, but only a frame can show
;;;; it.

(in-package #:cl-user)

(defpackage #:wayland.test.subsurface
  (:use #:cl #:rove)
  (:local-nicknames (#:srv #:wayland.server)
                    (#:cf #:cf)
                    (#:scene #:cf.scene)
                    (#:wire #:wayland.wire)
                    (#:ffi #:wayland.ffi))
  (:import-from #:wayland.test.server
                #:run-server
                #:raw-connect
                #:send-message
                #:send-bind
                #:send-get-registry
                #:read-events
                #:error-reply
                #:server-object
                #:make-client-pool)
  (:documentation
   "Tests for wl_subcompositor and wl_subsurface: state, placement, errors, pixels."))

(in-package #:wayland.test.subsurface)

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;; ---------------------------------------------------------------------------
;;
;; Every test below builds its client scene through these, so the object ids, the
;; request encodings and the buffer colours live in one place.

(defvar *directory-counter* 0)

;; A fresh directory per compositor, so two runs in the same second cannot share a
;; socket name.  It is 0700, so only this user can enter it and reach the socket.
(defun make-test-directory ()
  (let ((path (format nil "/tmp/cl-wayland-subsurface-test-~D-~D/"
                      (get-universal-time) (incf *directory-counter*))))
    (ensure-directories-exist path)
    (ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

(defmacro with-subsurface-compositor ((compositor &key (width 100) (height 80))
                                      &body body)
  "Bind COMPOSITOR to a headless compositor on a private socket and run BODY.

WIDTH and HEIGHT are the output's size in layout coordinates.  The pointer is made
invisible, so no pixel assertion can see a cursor.  The server's log level is :warn for
the duration.  The display is closed and the directory removed on exit, whether BODY
returns or unwinds."
  (let ((directory (gensym "DIRECTORY")))
    `(let ((,directory (make-test-directory))
           (srv:*log-level* :warn))
       (unwind-protect
            (let ((,compositor (cf:make-headless-compositor
                                :width ,width :height ,height
                                :display-name "subsurface-test-0"
                                :runtime-dir ,directory)))
              (setf (cf:compositor-cursor-visible-p ,compositor) nil)
              (unwind-protect (locally ,@body)
                (srv:close-display (cf:compositor-display ,compositor))))
         (ignore-errors (uiop:delete-directory-tree (pathname ,directory)
                                                    :validate t))))))

(defun global-named (display interface)
  (find interface (srv:display-globals display)
        :key #'srv:global-interface :test #'string=))

(defun bind-subcompositor (display socket &key (compositor-id 30) (shm-id 33)
                                               (subcompositor-id 7) (surface-id 31)
                                               (child-id 41))
  "Bind wl_compositor, wl_shm and wl_subcompositor, and create two wl_surfaces.

DISPLAY supplies the server cycles and SOCKET is the client.  The globals become
objects COMPOSITOR-ID, SHM-ID and SUBCOMPOSITOR-ID; the surfaces are SURFACE-ID, the
parent, and CHILD-ID.  Nothing is committed and no sub-surface exists yet, so a test
starts from two surfaces with no role.  Returns the events read afterwards, which are
the wl_shm format announcements."
  (send-get-registry socket 2)
  (run-server display)
  (read-events socket)                          ; the global announcements
  (send-bind socket 2 (srv:global-name (global-named display "wl_compositor"))
             "wl_compositor" 1 compositor-id)
  (send-bind socket 2 (srv:global-name (global-named display "wl_shm"))
             "wl_shm" 1 shm-id)
  (send-bind socket 2 (srv:global-name (global-named display "wl_subcompositor"))
             "wl_subcompositor" 1 subcompositor-id)
  (send-message socket compositor-id 0
                (lambda (buffer) (wire:put-new-id buffer surface-id)))
  (send-message socket compositor-id 0
                (lambda (buffer) (wire:put-new-id buffer child-id)))
  (run-server display)
  (read-events socket))

(defun get-subsurface (display socket &key (subcompositor-id 7) (surface-id 41)
                                        (parent-id 31) (subsurface-id 50))
  "Ask for a wl_subsurface: wl_subcompositor.get_subsurface, opcode 1.

SURFACE-ID takes the role under PARENT-ID as object SUBSURFACE-ID, and the request goes
to SUBCOMPOSITOR-ID on SOCKET, with DISPLAY supplying the server cycles.  A refusal
arrives as an error event, which the caller reads."
  (send-message socket subcompositor-id 1
                (lambda (buffer)
                  (wire:put-new-id buffer subsurface-id)
                  (wire:put-object buffer surface-id)
                  (wire:put-object buffer parent-id)))
  (run-server display))

(defun create-buffer (display socket colour &key (shm-id 33) (pool-id 20)
                                            (buffer-id 21) (width 8) (height 4))
  "Create a wl_buffer holding one solid COLOUR, on a pool of its own.

WIDTH and HEIGHT size the buffer, four bytes per pixel, and the pool and the buffer
carry POOL-ID and BUFFER-ID, so the ids of one test's buffers never collide.  The
pool's descriptor is closed once the server has it.  Returns BUFFER-ID."
  (multiple-value-bind (fd size) (make-client-pool width height colour)
    (unwind-protect
         (progn
           (send-message socket shm-id 0
                         (lambda (buffer)
                           (wire:put-new-id buffer pool-id)
                           (wire:put-fd buffer fd)
                           (wire:put-int buffer size)))
           (run-server display)
           (send-message socket pool-id 0
                         (lambda (buffer)
                           (wire:put-new-id buffer buffer-id)
                           (wire:put-int buffer 0)
                           (wire:put-int buffer width)
                           (wire:put-int buffer height)
                           (wire:put-int buffer (* 4 width))
                           (wire:put-uint buffer srv:+wl-shm-format-argb8888+)))
           (run-server display))
      (ffi:close-fd fd)))
  buffer-id)

(defun attach-and-commit (display socket surface-id buffer-id &key (x 0) (y 0))
  "Attach BUFFER-ID to SURFACE-ID at (X, Y), commit, and run a server cycle.

X and Y are the attach offset: the surface-local position of the buffer's upper left
corner."
  (send-message socket surface-id 1
                (lambda (buffer)
                  (wire:put-object buffer buffer-id)
                  (wire:put-int buffer x)
                  (wire:put-int buffer y)))
  (send-message socket surface-id 6 nil)
  (run-server display))

(defun commit-surface (display socket surface-id)
  (send-message socket surface-id 6 nil)
  (run-server display))

(defun set-position (display socket subsurface-id x y)
  "Ask for SUBSURFACE-ID to sit at (X, Y): wl_subsurface.set_position, opcode 1.

The position is surface-local to the parent and becomes current at the parent's next
commit, not at the sub-surface's own."
  (send-message socket subsurface-id 1
                (lambda (buffer)
                  (wire:put-int buffer x)
                  (wire:put-int buffer y)))
  (run-server display))

(defun place-above (display socket subsurface-id sibling-id)
  (send-message socket subsurface-id 2
                (lambda (buffer) (wire:put-object buffer sibling-id)))
  (run-server display))

(defun place-below (display socket subsurface-id sibling-id)
  (send-message socket subsurface-id 3
                (lambda (buffer) (wire:put-object buffer sibling-id)))
  (run-server display))

(defun set-sync (display socket subsurface-id)
  (send-message socket subsurface-id 4 nil)
  (run-server display))

(defun set-desync (display socket subsurface-id)
  (send-message socket subsurface-id 5 nil)
  (run-server display))

(defun destroy-subsurface (display socket subsurface-id)
  (send-message socket subsurface-id 0 nil)
  (run-server display))

(defun render-pixel (compositor x y)
  "Draw one frame of COMPOSITOR and return the pixel at (X, Y).

Each call renders, so a pixel read is also the frame in which the state under test is
drawn.  The value is 0xAARRGGBB."
  (cf:render-frame compositor)
  (cf:frame-pixel compositor x y))

(defun node-of (display surface-id)
  (cf:surface-scene-node (server-object display surface-id)))

(defun node-place (display surface-id)
  "Return the scene node's position for SURFACE-ID, as a list of X then Y.

A list, so an assertion can compare it with EQUAL against the position the client
asked for."
  (multiple-value-list (scene:node-position (node-of display surface-id))))

;;; ---------------------------------------------------------------------------
;;; The association and its errors
;;; ---------------------------------------------------------------------------
;;
;; get_subsurface is the only way a surface takes the role, and it refuses in two ways:
;; bad_surface for a surface that already has the role, and bad_parent for a parent that
;; is the surface itself or sits below it.  place_above and place_below report
;; bad_surface as well, because their reference has to be a sibling.  All but the first
;; test provoke one refusal and read the error event, so no test in this section needs a
;; frame.

(deftest get-subsurface-gives-a-surface-the-role-under-its-parent
  (with-subsurface-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-subcompositor display socket)
             (get-subsurface display socket)
             (let* ((parent (server-object display 31))
                    (child (server-object display 41))
                    (subsurface (server-object display 50)))
               (ok (eq subsurface (srv:surface-subsurface child))
                   "the child names the wl_subsurface that gave it the role")
               (ok (eq parent (srv:subsurface-parent subsurface)))
               (ok (srv:subsurface-synchronized-p subsurface)
                   "a new sub-surface starts synchronized")
               (ok (equal '(0 0) (multiple-value-list
                                  (srv:subsurface-position subsurface))))
               (ok (null (srv:surface-subsurfaces parent))
                   "the association is not current before the parent commits")
               (commit-surface display socket 31)
               (ok (equal (list subsurface) (srv:surface-subsurfaces parent))
                   "and the parent's commit makes it current")))
        (ffi:close-fd socket)))))

(deftest a-surface-that-already-has-a-role-is-bad-surface
  (with-subsurface-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-subcompositor display socket)
             (get-subsurface display socket)
             (get-subsurface display socket :subsurface-id 51)
             (let ((error (error-reply (read-events socket))))
               (ok (equal '(7 0) (subseq error 0 2))
                   "bad_surface is code 0 on the subcompositor object")))
        (ffi:close-fd socket)))))

(deftest a-parent-that-is-the-surface-is-bad-parent
  (with-subsurface-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-subcompositor display socket)
             (get-subsurface display socket :surface-id 31 :parent-id 31)
             (let ((error (error-reply (read-events socket))))
               (ok (equal '(7 1) (subseq error 0 2))
                   "bad_parent is code 1 on the subcompositor object")))
        (ffi:close-fd socket)))))

(deftest a-parent-below-the-surface-is-bad-parent
  (with-subsurface-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-subcompositor display socket)
             (get-subsurface display socket)
             ;; The child is now below the parent in the tree, so the inverse
             ;; association would make a cycle.
             (get-subsurface display socket :subsurface-id 51
                                      :surface-id 31 :parent-id 41)
             (let ((error (error-reply (read-events socket))))
               (ok (equal '(7 1) (subseq error 0 2))
                   "a parent that is a descendant is refused")))
        (ffi:close-fd socket)))))

(deftest place-above-refuses-a-surface-that-is-not-a-sibling
  (with-subsurface-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-subcompositor display socket)
             ;; A third surface with no sub-surface role is nobody's sibling.
             (send-message socket 30 0
                           (lambda (buffer) (wire:put-new-id buffer 42)))
             (run-server display)
             (get-subsurface display socket)
             (place-above display socket 50 42)
             (let ((error (error-reply (read-events socket))))
               (ok (equal '(50 0) (subseq error 0 2))
                   "bad_surface is code 0 on the sub-surface object")))
        (ffi:close-fd socket)))))

(deftest place-below-refuses-the-sub-surface-itself
  (with-subsurface-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-subcompositor display socket)
             (get-subsurface display socket)
             (place-below display socket 50 41)
             (let ((error (error-reply (read-events socket))))
               (ok (equal '(50 0) (subseq error 0 2))
                   "a sub-surface is not its own reference")))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; The commit rule
;;; ---------------------------------------------------------------------------
;;
;; A sub-surface's commit is cached until its parent commits, so the pixel a frame
;; draws is what tells the cached state from the current one.  Most tests here use an
;; opaque blue parent and an opaque red child, so the colour at a point names the
;; surface whose state is current there.

(defun map-parent-then-child (display socket)
  "Map the parent, give the child a buffer and commit it: the child's state is cached.

DISPLAY supplies the server cycles and SOCKET is the client.  The ids are the ones
BIND-SUBCOMPOSITOR made: parent surface 31, child surface 41, and buffers 21 and 22.
The parent is opaque blue, 20 by 10; the child is opaque red, 8 by 4, at the origin,
over part of the parent.  The parent commits once with its buffer, which also makes
the association current, so the child's state is the only thing left waiting for a
parent commit."
  (bind-subcompositor display socket)
  (get-subsurface display socket)
  (create-buffer display socket #xFF0000FF :buffer-id 21 :width 20 :height 10)
  (attach-and-commit display socket 31 21)
  (create-buffer display socket #xFFFF0000 :buffer-id 22 :width 8 :height 4
                 :pool-id 23)
  (attach-and-commit display socket 41 22))

(deftest a-synchronized-subsurface-waits-for-its-parent
  (with-subsurface-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (map-parent-then-child display socket)
             (ok (= #xFF0000FF (render-pixel compositor 1 1))
                 "the child's own commit drew nothing")
             (commit-surface display socket 31)
             (ok (= #xFFFF0000 (render-pixel compositor 1 1))
                 "the parent's commit made the child's buffer current"))
        (ffi:close-fd socket)))))

(deftest a-desynchronized-subsurface-applies-its-own-commit
  (with-subsurface-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-subcompositor display socket)
             (get-subsurface display socket)
             (set-desync display socket 50)
             (create-buffer display socket #xFF0000FF :buffer-id 21 :width 20 :height 10)
             (attach-and-commit display socket 31 21)
             (create-buffer display socket #xFFFF0000 :buffer-id 22 :width 8 :height 4
                            :pool-id 23)
             (attach-and-commit display socket 41 22)
             (ok (= #xFFFF0000 (render-pixel compositor 1 1))
                 "a desynchronized child needs no parent commit"))
        (ffi:close-fd socket)))))

(deftest a-desynchronized-child-of-a-parent-that-waits-waits-too
  (with-subsurface-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-subcompositor display socket)
             (get-subsurface display socket)
             (create-buffer display socket #xFF0000FF :buffer-id 21 :width 20 :height 10)
             (attach-and-commit display socket 31 21)
             ;; A middle sub-surface and a grandchild: the middle one is synchronized,
             ;; so the grandchild, desynchronized itself, waits as if it were
             ;; synchronized.
             (send-message socket 30 0 (lambda (buffer) (wire:put-new-id buffer 43)))
             (run-server display)
             (get-subsurface display socket :surface-id 43 :parent-id 41
                                      :subsurface-id 51)
             (set-position display socket 50 4 0)
             (commit-surface display socket 31)
             ;; The middle surface needs pixels of its own: a sub-surface is mapped
             ;; only when it and its parent both have a buffer.
             (create-buffer display socket #xFFFFFFFF :buffer-id 25 :width 8 :height 4
                            :pool-id 26)
             (attach-and-commit display socket 41 25)
             (commit-surface display socket 31)
             (ok (= #xFFFFFFFF (render-pixel compositor 6 1))
                 "the middle surface is on screen")
             (set-position display socket 51 2 0)
             (set-desync display socket 51)
             (create-buffer display socket #xFF00FF00 :buffer-id 27 :width 4 :height 4
                            :pool-id 28)
             (attach-and-commit display socket 43 27)
             (commit-surface display socket 41)
             (ok (= #xFFFFFFFF (render-pixel compositor 6 1))
                 "the middle surface's commit is cached, so the grandchild waits")
             (commit-surface display socket 31)
             (ok (= #xFF00FF00 (render-pixel compositor 6 1))
                 "the toplevel's commit applies the whole subtree"))
        (ffi:close-fd socket)))))

(deftest set-desync-applies-a-commit-that-was-waiting
  (with-subsurface-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (map-parent-then-child display socket)
             (ok (= #xFF0000FF (render-pixel compositor 1 1)))
             (set-desync display socket 50)
             (ok (= #xFFFF0000 (render-pixel compositor 1 1))
                 "switching modes does not lose the frame the client drew"))
        (ffi:close-fd socket)))))

(deftest a-cached-commit-fires-no-frame-callback-until-the-parent-commits
  (with-subsurface-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-subcompositor display socket)
             (get-subsurface display socket)
             (create-buffer display socket #xFF0000FF :buffer-id 21 :width 20 :height 10)
             (attach-and-commit display socket 31 21)
             (create-buffer display socket #xFFFF0000 :buffer-id 22 :width 8 :height 4
                            :pool-id 23)
             ;; wl_surface.frame, then attach, then commit: the callback is committed
             ;; with the buffer, so it may not fire before the frame that presents it.
             (send-message socket 41 3 (lambda (buffer) (wire:put-new-id buffer 60)))
             (attach-and-commit display socket 41 22)
             (cf:render-frame compositor)
             (let ((events (read-events socket :timeout 0.05)))
               (ok (null (find 60 events :key #'first))
                   "a cached callback has not fired yet"))
             (commit-surface display socket 31)
             (cf:render-frame compositor)
             (let ((events (read-events socket)))
               (ok (find 60 events :key #'first)
                   "the parent's commit lets it fire with the frame")))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; Placement
;;; ---------------------------------------------------------------------------
;;
;; Position and stacking order are requested on the sub-surface and applied at the
;; parent's commit, like the rest of a sub-surface's state.  Each test reads a pixel
;; before and after that commit; the position test reads the scene node as well, so the
;; protocol's position and the drawn position are both checked.

(deftest set-position-takes-effect-at-the-parents-commit
  (with-subsurface-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (map-parent-then-child display socket)
             (commit-surface display socket 31)
             (ok (= #xFFFF0000 (render-pixel compositor 1 1)))
             (set-position display socket 50 5 3)
             (ok (= #xFFFF0000 (render-pixel compositor 1 1))
                 "a pending position changes nothing until the parent commits")
             (commit-surface display socket 31)
             (ok (= #xFF0000FF (render-pixel compositor 1 1))
                 "the child has moved away from the origin")
             (ok (= #xFFFF0000 (render-pixel compositor 6 4))
                 "and draws at the position it was given")
             (ok (equal '(5 3) (node-place display 41))
                 "the scene node followed the protocol's position"))
        (ffi:close-fd socket)))))

(deftest place-below-puts-the-subsurface-under-its-parent
  (with-subsurface-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (map-parent-then-child display socket)
             (commit-surface display socket 31)
             (ok (= #xFFFF0000 (render-pixel compositor 1 1))
                 "a new sub-surface is above its parent")
             (place-below display socket 50 31)
             (commit-surface display socket 31)
             (ok (= #xFF0000FF (render-pixel compositor 1 1))
                 "place_below the parent puts the parent over it")
             (ok (eq (first (srv:surface-subsurfaces-below
                             (server-object display 31)))
                     (server-object display 50))
                 "and the server's order says so"))
        (ffi:close-fd socket)))))

(deftest place-above-a-sibling-orders-the-siblings
  (with-subsurface-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-subcompositor display socket)
             ;; Two children, both 8x4 at the origin: the later one is on top.
             (send-message socket 30 0 (lambda (buffer) (wire:put-new-id buffer 43)))
             (run-server display)
             (get-subsurface display socket :surface-id 41 :parent-id 31
                                      :subsurface-id 50)
             (get-subsurface display socket :surface-id 43 :parent-id 31
                                      :subsurface-id 51)
             (create-buffer display socket #xFF0000FF :buffer-id 21 :width 20 :height 10)
             (attach-and-commit display socket 31 21)
             (create-buffer display socket #xFFFF0000 :buffer-id 22 :width 8 :height 4
                            :pool-id 23)
             (attach-and-commit display socket 41 22)
             (create-buffer display socket #xFF00FF00 :buffer-id 25 :width 8 :height 4
                            :pool-id 26)
             (attach-and-commit display socket 43 25)
             (commit-surface display socket 31)
             (ok (= #xFF00FF00 (render-pixel compositor 1 1))
                 "the second sub-surface is above the first")
             (place-above display socket 50 43)
             (commit-surface display socket 31)
             (ok (= #xFFFF0000 (render-pixel compositor 1 1))
                 "place_above the other sibling raises the first"))
        (ffi:close-fd socket)))))

(deftest a-subsurface-is-hidden-while-its-parent-is
  (with-subsurface-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (map-parent-then-child display socket)
             (commit-surface display socket 31)
             (ok (= #xFFFF0000 (render-pixel compositor 1 1)))
             ;; Unmap the parent: an attach of NIL, committed.
             (send-message socket 31 1
                           (lambda (buffer)
                             (wire:put-object buffer nil)
                             (wire:put-int buffer 0)
                             (wire:put-int buffer 0)))
             (commit-surface display socket 31)
             (ok (= #xFF000000 (render-pixel compositor 1 1))
                 "an unmapped parent takes its sub-surface with it")
             (create-buffer display socket #xFF0000FF :buffer-id 27 :width 20 :height 10
                            :pool-id 28)
             (attach-and-commit display socket 31 27)
             (ok (= #xFFFF0000 (render-pixel compositor 1 1))
                 "and a mapped parent brings it back"))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; Destruction
;;; ---------------------------------------------------------------------------
;;
;; Destroying a sub-surface, or the surface that is its parent, takes effect at once:
;; there is no commit to wait for, because the object is gone.  Each test asserts the
;; pixel and the server's own tables immediately after the destroy.

(deftest destroying-the-subsurface-unmaps-it-immediately
  (with-subsurface-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (map-parent-then-child display socket)
             (commit-surface display socket 31)
             (ok (= #xFFFF0000 (render-pixel compositor 1 1)))
             (destroy-subsurface display socket 50)
             (ok (= #xFF0000FF (render-pixel compositor 1 1))
                 "a destroyed wl_subsurface draws nothing, with no commit")
             (ok (null (srv:surface-subsurface (server-object display 41)))
                 "and the surface has no sub-surface role")
             (ok (null (node-of display 41))
                 "the scene node is gone"))
        (ffi:close-fd socket)))))

(deftest destroying-the-parent-detaches-its-subsurfaces
  (with-subsurface-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (map-parent-then-child display socket)
             (commit-surface display socket 31)
             (ok (= #xFFFF0000 (render-pixel compositor 1 1)))
             (send-message socket 31 0 nil)      ; wl_surface.destroy
             (run-server display)
             (ok (null (srv:subsurface-parent (server-object display 50)))
                 "the child lost its parent")
             (ok (null (node-of display 41))
                 "and its node, because a parentless sub-surface is unmapped")
             (ok (= #xFF000000 (render-pixel compositor 1 1))
                 "the output behind it is what is left"))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; A window's picture, which is the whole surface tree
;;; ---------------------------------------------------------------------------
;;
;; A thumbnail and an overview tile show a *window*, and a window is a surface tree: a
;; client that paints its content into a sub-surface leaves its toplevel buffer as chrome
;; with a transparent hole where the content goes.  CF:SNAPSHOT-WINDOW draws the run the
;; frame draws, which is what these read back.

(defun picture-pixel (octets width x y)
  "The 0xAARRGGBB pixel at (X, Y) of a premultiplied ARGB raster WIDTH pixels wide."
  (let ((offset (* 4 (+ x (* width y)))))
    (logior (aref octets offset)
            (ash (aref octets (+ offset 1)) 8)
            (ash (aref octets (+ offset 2)) 16)
            (ash (aref octets (+ offset 3)) 24))))

(deftest a-window-s-picture-holds-its-sub-surface
  ;; The child covers the parent's top-left 8x4 at its own offset, so a picture of the
  ;; toplevel alone would be blue there.  Red says the sub-surface was drawn, and blue
  ;; elsewhere says the toplevel's own buffer was drawn too.
  (with-subsurface-compositor (compositor :width 100 :height 80)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (map-parent-then-child display socket)
             (commit-surface display socket 31)
             (ok (= #xFFFF0000 (render-pixel compositor 1 1))
                 "the frame draws the child over the parent")
             ;; The window is then moved off the output's corner, because a picture is
             ;; measured from the window and a frame from the output: an item placed at
             ;; the node's place on the output instead of at the picture's top-left is
             ;; only visible once the two are not the same point.
             (let ((parent (server-object display 31)))
               (scene:set-node-position (cf:surface-scene-node parent) 30 20)
               (cf:render-frame compositor)

               (multiple-value-bind (octets width height)
                   (cf:snapshot-window parent 20 10)
                 (ok octets "the window has a picture")
                 (ok (equal (list width height) (list 20 10))
                     "at the box's device size")
                 (ok (= #xFFFF0000 (picture-pixel octets width 1 1))
                     "the sub-surface is in it, at the offset the client asked for")
                 (ok (= #xFF0000FF (picture-pixel octets width 10 5))
                     "and the toplevel's own buffer everywhere else")
                 (ok (= #xFF0000FF (picture-pixel octets width 19 9))
                     "and its far corner, so nothing is shifted by the window's place"))))
        (ffi:close-fd socket)))))
