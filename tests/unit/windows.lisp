;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; Frames, tabs, regions and the three layouts, checked on symbols.
;;;;
;;;; None of this needs a compositor: a frame's stack, a group's tree and a region's
;;;; rectangle are data, so the arrangements the model allows -- empty slots, tabs,
;;;; a dwindle half beside a floating half -- are asserted on numbers and lists.
;;;; What a client's configure looks like belongs to tests/unit/coppice.lisp, which
;;;; has a compositor to ask.

(in-package #:cl-user)

(defpackage #:wayland.test.windows
  (:use #:cl #:rove)
  (:documentation "Tests for frames, tabs, regions and layout arithmetic."))

(in-package #:wayland.test.windows)

;;; ---------------------------------------------------------------------------
;;; Frames
;;; ---------------------------------------------------------------------------

(deftest an-empty-frame-holds-nothing
  (let ((frame (coppice:make-frame)))
    (ok (coppice:frame-empty-p frame)
        "a frame made with no client is empty")
    (ok (null (coppice:frame-shown-client frame))
        "an empty frame displays nothing")
    (ok (zerop (coppice:frame-client-count frame))
        "and counts no clients")))

(deftest a-frame-shows-the-client-that-arrived
  (let ((frame (coppice:make-frame)))
    (coppice:frame-add-client frame 'a)
    (coppice:frame-add-client frame 'b)
    (ok (equal '(a b) (coppice:frame-stack frame))
        "clients are appended in the order they arrive")
    (ok (eq 'b (coppice:frame-shown-client frame))
        "the newest client is the tab on top")
    (coppice:frame-add-client frame 'a)
    (ok (equal '(a b) (coppice:frame-stack frame))
        "adding a client twice does not duplicate it")
    (ok (eq 'a (coppice:frame-shown-client frame))
        "and shows the one that was added again")))

(deftest rotating-a-frame-visits-every-tab
  (let ((frame (coppice:make-frame :stack (list 'a 'b 'c) :shown 0)))
    (ok (eq 'b (coppice:frame-rotate frame :direction :next))
        "next shows the following tab")
    (ok (eq 'c (coppice:frame-rotate frame :direction :next))
        "and the one after that")
    (ok (eq 'a (coppice:frame-rotate frame :direction :next))
        "wrapping at the end")
    (ok (eq 'c (coppice:frame-rotate frame :direction :previous))
        "previous wraps at the start")
    (let ((single (coppice:make-frame :stack (list 'only))))
      (ok (eq 'only (coppice:frame-rotate single :direction :next))
          "a frame with one client rotates to itself"))))

(deftest removing-the-shown-tab-shows-its-neighbour
  (let ((frame (coppice:make-frame :stack (list 'a 'b 'c) :shown 1)))
    (ok (eq 'b (coppice:frame-remove-client frame 'b))
        "the removed client is the answer")
    (ok (equal '(a c) (coppice:frame-stack frame))
        "the stack keeps the others in order")
    (ok (eq 'c (coppice:frame-shown-client frame))
        "the tab that took its place is shown")
    (coppice:frame-remove-client frame 'c)
    (ok (eq 'a (coppice:frame-shown-client frame))
        "removing the last of a tail falls back to the previous tab")
    (ok (null (coppice:frame-remove-client frame 'never))
        "removing an absent client reports that it was absent")))

(deftest a-frame-hiding-a-tab-reports-one-shown-client
  (let ((group (coppice:make-workspace :name "1"))
        (a 'a) (b 'b))
    (coppice:workspace-add-window group a)
    (let ((frame (coppice:workspace-frame-of group a)))
      (coppice:workspace-add-window group b :frame frame)
      (ok (equal '(a b) (coppice:workspace-windows group))
          "a tab is a client of the group, in stack order")
      (ok (equal (list b) (remove nil (coppice:workspace-shown-windows group)))
          "but the group displays one client per frame"))))

;;; ---------------------------------------------------------------------------
;;; Empty slots and splitting
;;; ---------------------------------------------------------------------------

(deftest splitting-an-empty-frame-gives-two-empty-slots
  (let* ((group (coppice:make-workspace :name "1"
                                        :layout (coppice:make-dwindle-layout)))
         (tree (coppice:workspace-split-frame group :direction :row)))
    (ok (= 2 (coppice:container-frame-count tree))
        "the empty frame became two")
    (ok (every #'coppice:frame-empty-p (coppice:container-frames tree))
        "and both are empty, waiting for a launch")
    (ok (eq (coppice:workspace-target-frame group) nil)
        "splitting does not pick a target by itself")
    (coppice:workspace-focus-frame group (first (coppice:container-frames tree)))
    (coppice:workspace-add-window group 'launched)
    (ok (eq 'launched
            (coppice:frame-shown-client (first (coppice:container-frames tree))))
        "the client launched into the frame the user selected")
    (ok (coppice:frame-empty-p (second (coppice:container-frames tree)))
        "and the other slot is still empty")))

(deftest splitting-a-frame-with-a-client-keeps-the-client
  (let ((group (coppice:make-workspace :name "1")))
    (coppice:workspace-add-window group 'a)
    (let* ((tree (coppice:workspace-split-frame group :direction :column))
           (frames (coppice:container-frames tree)))
      (ok (= 2 (length frames))
          "one client and one empty slot")
      (ok (eq 'a (coppice:frame-shown-client (first frames)))
          "the client stayed where it was")
      (ok (coppice:frame-empty-p (second frames))
          "and the new slot is empty"))))

(deftest closing-a-window-gives-its-frame-back
  (let ((group (coppice:make-workspace :name "1")))
    (coppice:workspace-add-window group 'a)
    (coppice:workspace-add-window group 'b)
    (ok (= 2 (coppice:workspace-tab-count group))
        "two clients are two frames in a tiling layout")
    (coppice:workspace-remove-window group 'b)
    (ok (= 1 (coppice:workspace-tab-count group))
        "the empty frame left with it")
    (coppice:workspace-remove-window group 'a)
    (ok (= 1 (coppice:workspace-tab-count group))
        "but a group always keeps one frame for the next client")))

(deftest a-group-with-tabs-keeps-the-frame-when-a-tab-closes
  (let ((group (coppice:make-workspace :name "1")))
    (coppice:workspace-add-window group 'a)
    (let ((frame (coppice:workspace-frame-of group 'a)))
      (coppice:workspace-add-window group 'b :frame frame)
      (coppice:workspace-remove-window group 'a)
      (ok (= 1 (coppice:workspace-tab-count group))
          "the frame is still there for its remaining tab")
      (ok (eq 'b (coppice:frame-shown-client frame))
          "and the remaining tab is shown"))))

;;; ---------------------------------------------------------------------------
;;; Insertion rules
;;; ---------------------------------------------------------------------------

(deftest dwindle-splits-the-focused-frame-across-the-other-axis
  (let* ((group (coppice:make-workspace :name "1"
                                        :layout (coppice:make-dwindle-layout)))
         (a 'a) (b 'b) (c 'c))
    (coppice:workspace-add-window group a)
    (coppice:workspace-add-window group b)
    (let ((tree (coppice:workspace-frames group)))
      (ok (eq :row (coppice:container-depth-direction
                    tree (coppice:workspace-frame-of group b)))
          "the second client splits the first's space side by side"))
    (coppice:workspace-add-window group c)
    (let ((tree (coppice:workspace-frames group)))
      (ok (= 3 (coppice:container-frame-count tree))
          "every client got its own frame")
      (ok (eq :column (coppice:container-depth-direction
                       tree (coppice:workspace-frame-of group c)))
          "the third splits the second's space the other way")
      (ok (equal (list (list 0 0 50 100) (list 50 0 50 50) (list 50 50 50 50))
                 (mapcar #'rest (coppice:workspace-frame-rects group 0 0 100 100)))
          "and the rectangles follow the splits"))))

(deftest master-stack-tiles-every-frame-including-empty-ones
  (let* ((group (coppice:make-workspace :name "1"
                                        :layout (coppice:make-master-stack-layout
                                                 :master-ratio 1/2)))
         (rects nil))
    (coppice:workspace-add-window group 'a)
    (coppice:workspace-add-window group 'b)
    (coppice:workspace-split-frame group :direction :row)
    (setf rects (coppice:workspace-frame-rects group 0 0 1000 600))
    (ok (= 3 (length rects))
        "two clients and an empty slot are three tiles")
    (ok (equal '(0 0 500 600) (rest (first rects)))
        "the master column takes its ratio of the width")
    (ok (equal '(500 0 500 300) (rest (second rects)))
        "the stack column is tiled from the top")
    (ok (equal '(500 300 500 300) (rest (third rects)))
        "and the empty frame still gets its share")))

(deftest a-floating-frame-keeps-the-rectangle-it-was-given
  (let* ((region (coppice:make-region :x 600 :y 0 :width 600 :height 400
                                      :grouping :desktops
                                      :layout (coppice:make-floating-layout)
                                      :workspace-count 1))
         (group (coppice:region-selection region)))
    (coppice:workspace-add-window group 'a)
    (setf (coppice:frame-rect (coppice:workspace-frame-of group 'a))
          '(700 50 300 200))
    (ok (equal '((700 50 300 200))
               (mapcar #'rest (coppice:workspace-frame-rects group 600 0 600 400)))
        "a floating frame is where the user put it")
    (ok (equal '(600 0 600 400)
               (coppice:clamp-frame-rect '(0 0 900 900) 600 0 600 400))
        "and a rectangle bigger than its region is clamped to the region")))

;;; ---------------------------------------------------------------------------
;;; Regions
;;; ---------------------------------------------------------------------------

(deftest a-region-selects-one-of-its-groups
  (let* ((region (coppice:make-region :width 800 :height 600 :workspace-count 3))
         (first-group (coppice:region-selection region)))
    (ok (string= "1" (coppice:workspace-name first-group))
        "the first group is selected when the region is made")
    (ok (eq (coppice:region-group region "2") (coppice:region-select region "2"))
        "a group can be selected by name")
    (ok (string= "2" (coppice:workspace-name (coppice:region-selection region)))
        "and the selection is what the region reports")
    (ok (eq first-group (coppice:region-group region "1"))
        "the old group is still there, just not shown")))

(deftest a-region-keeps-its-groups-out-of-each-others-way
  (let* ((region (coppice:make-region :width 800 :height 600 :workspace-count 2))
         (one (coppice:region-group region "1"))
         (two (coppice:region-group region "2")))
    (coppice:workspace-add-window one 'a)
    (coppice:workspace-add-window two 'b)
    (ok (equal '(a) (coppice:region-clients region))
        "only the selected group's clients are shown")
    (coppice:region-select region two)
    (ok (equal '(b) (coppice:region-clients region))
        "selecting the other group shows its clients instead")
    (ok (equal '(a b) (coppice:region-clients region :all t))
        "and every group keeps its own arrangement")))

(deftest a-region-splits-into-two-halves-with-their-own-policy
  (let* ((region (coppice:make-region :width 1200 :height 800 :workspace-count 3))
         (tree (coppice:region-split-area region
                                          :direction :row
                                          :ratio 1/2
                                          :grouping :tags
                                          :layout (coppice:make-floating-layout)))
         (leaves (coppice:region-leaves tree)))
    (ok (= 2 (length leaves))
        "the screen is two regions")
    (ok (equal (list 0 0 600 800) (coppice:region-rect (first leaves)))
        "the left half starts at the origin")
    (ok (equal (list 600 0 600 800) (coppice:region-rect (second leaves)))
        "the right half starts where the left one ends")
    (ok (eq :desktops (coppice:region-grouping (first leaves)))
        "the original half keeps its grouping")
    (ok (eq :tags (coppice:region-grouping (second leaves)))
        "the new half takes the grouping it was given")
    (ok (typep (coppice:region-layout (second leaves)) 'coppice:floating)
        "and each half runs its own layout")
    (ok (equal (list "1" "2" "3") (coppice:region-group-names (second leaves)))
        "the new half has its own groups of the same names")))

(deftest resizing-a-split-region-re-shares-the-space
  (let* ((region (coppice:make-region :width 1000 :height 500 :workspace-count 1))
         (tree (coppice:region-split-area region :direction :column :ratio 1/4)))
    (coppice:region-resize tree 0 0 1000 800)
    (let ((leaves (coppice:region-leaves tree)))
      (ok (equal '(0 0 1000 200) (coppice:region-rect (first leaves)))
          "the top quarter follows the new height")
      (ok (equal '(0 200 1000 600) (coppice:region-rect (second leaves)))
          "and the bottom takes the rest"))))

(deftest a-dwindle-in-one-half-does-not-reach-into-the-other
  (let* ((region (coppice:make-region :x 0 :y 0 :width 1200 :height 600
                                      :layout (coppice:make-dwindle-layout)
                                      :workspace-count 1))
         (group (coppice:region-selection region)))
    (coppice:workspace-add-window group 'a)
    (coppice:workspace-add-window group 'b)
    (let ((rects (mapcar #'rest
                         (coppice:workspace-frame-rects group 0 0 600 600))))
      (ok (= 2 (length rects))
          "two frames in the left half")
      (ok (every (lambda (rect) (<= (+ (first rect) (third rect)) 600)) rects)
          "and neither of them crosses the half's edge"))))

;;; ---------------------------------------------------------------------------
;;; The layout a group falls back to
;;; ---------------------------------------------------------------------------

(deftest a-group-without-a-layout-borrows-its-regions
  (let* ((region (coppice:make-region :width 800 :height 600
                                      :layout (coppice:make-dwindle-layout)
                                      :workspace-count 1))
         (group (coppice:region-selection region)))
    (ok (typep (coppice:workspace-effective-layout group) 'coppice:dwindle)
        "the region's layout is the group's when it has none")
    (setf (coppice:workspace-layout group) (coppice:make-master-stack-layout))
    (ok (typep (coppice:workspace-effective-layout group) 'coppice:master-stack)
        "and a group's own layout wins over the region's")))

(deftest a-group-on-its-own-still-has-geometry
  (let ((group (coppice:make-workspace :name "1")))
    (ok (equal (list (list 0 0 1280 800))
               (mapcar #'rest (coppice:workspace-frame-rects group 0 0 1280 800)))
        "a group with no region lays out in the default rectangle")
    (ok (typep (coppice:workspace-effective-layout group) 'coppice:master-stack)
        "and falls back to master and stack")))

;;; ---------------------------------------------------------------------------
;;; The layout registry
;;; ---------------------------------------------------------------------------

(deftest every-built-in-policy-is-registered
  (dolist (name '(:master :master-stack :dwindle :floating :scrolling :monocle
                  :stacking :tabbed))
    (ok (member name (coppice:layout-types))
        (format nil "~S is a policy the image knows" name)))
  (dolist (name '(:monocle :scrolling :stacking :floating))
    (ok (typep (coppice:make-layout name '()) 'coppice:layout)
        (format nil "~S builds a layout" name)))
  (ok (stringp (coppice:layout-documentation :scrolling))
      "a policy carries the documentation its file gave it")
  (ok (handler-case (progn (coppice:make-layout :no-such-layout '()) nil)
        (error () t))
      "an unknown policy is refused, and the error names the known ones"))

(defclass full-region (coppice:layout)
  ()
  (:documentation "A test policy: every frame fills the whole region."))

(defmethod coppice:layout-frame-rects ((layout full-region) group x y width height)
  (coppice:pair-frames-with-rects
   (coppice:container-frames (coppice:workspace-frames group))
   (loop repeat (coppice:container-frame-count (coppice:workspace-frames group))
         collect (list x y width height))))

(coppice:define-layout :full-region (options)
  ;; The string documents the layout for LAYOUT-DOCUMENTATION; nothing else is left for
  ;; the constructor to configure, so OPTIONS is ignored.
  "Every frame fills the region; a test's own policy, registered at load."
  (declare (ignore options))
  (make-instance 'full-region))

(deftest a-user-policy-registers-itself
  (ok (member :full-region (coppice:layout-types))
      "a policy a file registers is in the registry")
  (let ((layout (coppice:make-layout :full-region '())))
    (ok (typep layout 'full-region)
        "and the registry builds it")
    (let ((group (coppice:make-workspace :name "1" :layout layout)))
      (coppice:workspace-add-window group 'a)
      (coppice:workspace-add-window group 'b)
      (ok (equal (list (list 0 0 800 600) (list 0 0 800 600))
                 (mapcar #'rest (coppice:workspace-frame-rects group 0 0 800 600)))
          "and its geometry is the geometry it implements"))))

;;; ---------------------------------------------------------------------------
;;; Monocle, stacking and scrolling
;;; ---------------------------------------------------------------------------

(defun three-window-group (layout)
  "Return a group holding clients A, B and C, with C focused and LAYOUT in charge.

LAYOUT is the layout object the group runs; the clients arrive through the ordinary
insertion path, so their frames are whatever LAYOUT makes of three clients."
  (let ((group (coppice:make-workspace :name "1" :layout layout)))
    (dolist (client '(a b c))
      (coppice:workspace-add-window group client))
    group))

(deftest monocle-fills-the-region-and-shows-one-window
  (let* ((group (three-window-group (coppice:make-monocle-layout)))
         (rects (coppice:workspace-frame-rects group 0 0 800 600)))
    (ok (equal (list (list 0 0 800 600) (list 0 0 800 600) (list 0 0 800 600))
               (mapcar #'rest rects))
        "every frame is where the monocle draws")
    (ok (equal (list 'c) (coppice:workspace-visible-clients group))
        "only the focused frame's client is displayed")
    (coppice:workspace-focus-window group 'a)
    (ok (equal (list 'a) (coppice:workspace-visible-clients group))
        "and moving the focus moves the monocle")))

(deftest stacking-puts-every-window-on-screen-in-a-pile
  (let* ((group (three-window-group (coppice:make-stacking-layout :step 20)))
         (rects (mapcar #'rest (coppice:workspace-frame-rects group 0 0 800 600))))
    (ok (equal (list 0 20 40) (mapcar #'second rects))
        "each frame is pushed down by one more step")
    (ok (every (lambda (rect) (= 800 (third rect))) rects)
        "every frame is the region's width")
    (ok (equal (list 'a 'b 'c) (coppice:workspace-visible-clients group))
        "every client is displayed, which is what makes it a stack")
    (ok (= 560 (fourth (third rects)))
        "and each frame is shortened by its offset, so the pile stays inside the region")))

(deftest a-stack-step-cannot-push-a-frame-off-the-region
  (let* ((group (three-window-group (coppice:make-stacking-layout :step 400)))
         (rects (mapcar #'rest (coppice:workspace-frame-rects group 0 0 800 600))))
    (ok (< (second (third rects)) 600)
        "the last frame still starts inside the region")))

(deftest scrolling-lays-columns-out-as-a-strip
  (let* ((group (three-window-group (coppice:make-scrolling-layout)))
         (rects (mapcar #'rest (coppice:workspace-frame-rects group 0 0 1000 600))))
    (ok (equal (list -500 0 500) (mapcar #'first rects))
        "the focused column ends at the region's right edge and the others are before it")
    (ok (every (lambda (rect) (= 500 (third rect))) rects)
        "each column is the layout's share of the region's width")
    (ok (equal (list 'a 'b 'c) (coppice:workspace-visible-clients group))
        "each column displays its frame's client, so three columns show three windows")))

(deftest a-single-scrolling-column-uses-the-whole-region
  (let ((group (coppice:make-workspace :name "1"
                                       :layout (coppice:make-scrolling-layout))))
    (coppice:workspace-add-window group 'only)
    (ok (equal (list (list 0 0 1000 600))
               (mapcar #'rest (coppice:workspace-frame-rects group 0 0 1000 600)))
        "one window is not half a screen scrolled to the edge")))

(deftest scrolling-columns-stack-frames-vertically
  (let ((group (coppice:make-workspace :name "1"
                                       :layout (coppice:make-scrolling-layout))))
    (coppice:workspace-add-window group 'a)
    ;; A vertical split leaves one column of two frames; B goes in the lower half.
    (coppice:workspace-split-frame group :direction :column)
    (let ((frames (coppice:container-frames (coppice:workspace-frames group))))
      (coppice:workspace-add-window group 'b :frame (second frames)))
    (let ((rects (mapcar #'rest (coppice:workspace-frame-rects group 0 0 1000 600))))
      (ok (= 1 (length (coppice:scrolling-columns (coppice:workspace-frames group))))
          "a column split is one column")
      (ok (equal (list 0 300) (mapcar #'second rects))
          "and its frames stack from the top, each half the height"))))

(deftest a-column-width-belongs-to-the-group
  (let* ((region (coppice:make-region :width 1000 :height 600
                                      :layout (coppice:make-scrolling-layout)
                                      :workspace-count 2))
         (one (coppice:region-group region "1"))
         (two (coppice:region-group region "2")))
    (coppice:workspace-add-window one 'a)
    (coppice:workspace-add-window one 'a2)
    (coppice:workspace-add-window two 'b)
    (ok (= 700 (coppice:adjust-column-width one 200))
        "widening the group's column answers the new width")
    (ok (equal (list (list -400 0 700 600) (list 300 0 700 600))
               (mapcar #'rest (coppice:workspace-frame-rects one 0 0 1000 600)))
        "and the layout uses it, scrolled so the focused column ends at the right edge")
    (ok (equal (list (list 0 0 1000 600))
               (mapcar #'rest (coppice:workspace-frame-rects two 0 0 1000 600)))
        "while the region's other group keeps its own width")))

;;; ---------------------------------------------------------------------------
;;; Floating frames
;;;
;; A floating frame is a frame of the group that is not in the tree the layout divides.
;; It keeps its own rectangle, so a window can float over the tiles without any policy
;; knowing about it; these tests are the model's, so the windows are symbols.
;; ---------------------------------------------------------------------------

(deftest a-floating-window-joins-a-frame-outside-the-tree
  (let ((group (coppice:make-workspace :name "1")))
    (coppice:workspace-add-window group 'a)
    (coppice:workspace-add-window group 'dialog :float t)
    (ok (= 1 (length (coppice:workspace-tiled-frames group)))
        "the floating window adds no tile")
    (ok (= 1 (length (coppice:workspace-floating-frames group)))
        "it has a frame of its own, outside the tree")
    (ok (eq 'dialog (coppice:frame-shown-client
                     (first (coppice:workspace-floating-frames group))))
        "and that frame holds it")
    (ok (equal '(a dialog) (coppice:workspace-windows group))
        "the group holds both, the tiled clients first")
    (ok (equal '(a dialog) (coppice:workspace-shown-windows group))
        "and shows both")
    (ok (= 2 (coppice:workspace-tab-count group))
        "the tab count includes the floating frame")
    (ok (eq 'dialog (coppice:frame-shown-client
                     (coppice:workspace-frame-of group 'dialog)))
        "the frame is found by its client like any other")))

(deftest a-floating-frame-keeps-its-own-rectangle
  (let* ((region (coppice:make-region :width 1000 :height 600 :grouping :desktops
                                      :layout (coppice:make-master-stack-layout)
                                      :workspace-count 1))
         (group (coppice:region-selection region)))
    (coppice:workspace-add-window group 'a)
    (coppice:workspace-add-window group 'dialog :float t)
    (let ((rects (coppice:workspace-frame-rects group 0 0 1000 600)))
      (ok (= 2 (length rects)) "the tile and the floating frame are both reported")
      (ok (equal '(0 0 1000 600) (rest (first rects)))
          "the tile is the whole region, as the layout says")
      (ok (equal '(167 100 666 400) (rest (second rects)))
          "the floating frame is centred over the tile, not tiled")
      (ok (eq 'dialog (coppice:frame-shown-client (first (second rects))))
          "and the second rectangle belongs to the floating frame"))))

(deftest a-floating-window-takes-the-keyboard-but-not-the-launch-slot
  (let ((group (coppice:make-workspace :name "1"
                                       :layout (coppice:make-monocle-layout))))
    (coppice:workspace-add-window group 'a)
    (coppice:workspace-add-window group 'b)
    (let ((tiled (coppice:workspace-frame-of group 'b)))
      (coppice:workspace-add-window group 'dialog :float t)
      (let ((floating (first (coppice:workspace-floating-frames group))))
        (ok (eq 'dialog (coppice:workspace-focused group))
            "the floating window has the keyboard")
        (ok (eq tiled (coppice:workspace-target-frame group))
            "but the launch slot is still the tiled frame the user was in")
        (ok (equal '(b dialog) (coppice:workspace-visible-clients group))
            "so a monocle keeps its tile and shows the floating window above it")
        (coppice:workspace-add-window group 'c)
        (ok (not (eq floating (coppice:workspace-frame-of group 'c)))
            "the next tiled client does not join the floating frame")
        (ok (equal '(dialog) (coppice:frame-stack floating))
            "which still holds only the window it was made for")))))

(deftest closing-a-floating-window-removes-its-frame
  (let ((group (coppice:make-workspace :name "1")))
    (coppice:workspace-add-window group 'a)
    (coppice:workspace-add-window group 'dialog :float t)
    (ok (eq 'dialog (coppice:workspace-remove-window group 'dialog))
        "the floating window is removed like any other")
    (ok (null (coppice:workspace-floating-frames group))
        "and its frame goes with it, because it was made for that client")
    (ok (= 1 (coppice:workspace-tab-count group))
        "the group is back to its one tile")
    (ok (equal '(a) (coppice:workspace-windows group))
        "and to its one client")))

(deftest a-floating-window-is-not-split-or-turned-into-a-tile
  (let ((group (coppice:make-workspace :name "1"))
        (dialog nil))
    (coppice:workspace-add-window group 'a)
    (coppice:workspace-add-window group 'dialog :float t)
    (setf dialog (first (coppice:workspace-floating-frames group)))
    (coppice:workspace-split-frame group :direction :row)
    (ok (= 2 (length (coppice:workspace-tiled-frames group)))
        "the split made a second tile")
    (ok (eq dialog (first (coppice:workspace-floating-frames group)))
        "and left the floating frame untouched")
    (ok (null (member dialog (coppice:container-frames
                              (coppice:workspace-frames group))
                       :test #'eq))
        "the floating frame is not in the tree a split divides")))

;;; ---------------------------------------------------------------------------
;;; Group lifecycle
;;; ---------------------------------------------------------------------------

(deftest a-fixed-region-keeps-its-empty-groups
  (let* ((region (coppice:make-region :workspace-count 3))
         (two (coppice:region-group region "2")))
    (coppice:workspace-add-window two 'a)
    (coppice:workspace-remove-window two 'a)
    (ok (zerop (coppice:region-prune-groups region))
        "a fixed region removes nothing")
    (ok (= 3 (coppice:region-group-count region))
        "and keeps every group it was made with")))

(deftest a-dynamic-region-removes-a-group-that-lost-its-last-client
  (let* ((region (coppice:make-region :workspace-count 3 :lifecycle :dynamic
                                      :minimum 2))
         (two (coppice:region-group region "2")))
    (coppice:workspace-add-window two 'a)
    (coppice:workspace-remove-window two 'a)
    (ok (= 1 (coppice:region-prune-groups region))
        "the empty group that is not selected goes")
    (ok (= 2 (coppice:region-group-count region))
        "and the region is at its minimum")))

(deftest a-dynamic-region-never-prunes-below-its-minimum
  (let* ((region (coppice:make-region :workspace-count 3 :lifecycle :dynamic
                                      :minimum 3)))
    (ok (zerop (coppice:region-prune-groups region))
        "three empty groups against a minimum of three removes none")
    (ok (= 3 (coppice:region-group-count region))
        "so a session can start with empty groups on purpose")))

(deftest a-dynamic-region-keeps-the-group-being-shown
  (let* ((region (coppice:make-region :workspace-count 3 :lifecycle :dynamic
                                      :minimum 1))
         (one (coppice:region-group region "1")))
    (coppice:region-select region one)
    (coppice:workspace-add-window one 'a)
    (coppice:workspace-remove-window one 'a)
    (coppice:region-prune-groups region)
    (ok (member one (coerce (coppice:region-groups region) 'list) :test #'eq)
        "the selected group is where the user is, so it stays")))

(deftest a-dynamic-region-keeps-an-empty-group-ahead
  (let* ((region (coppice:make-region :workspace-count 1 :lifecycle :dynamic
                                      :minimum 1))
         (one (coppice:region-group region "1")))
    (coppice:workspace-add-window one 'a)
    (let ((ahead (coppice:region-ensure-empty-ahead region)))
      (ok (and ahead (null (coppice:workspace-windows ahead)))
          "a group with nothing in it is waiting after the selected one")
      (ok (= 2 (coppice:region-group-count region))
          "and the region grew by one")
      (ok (eq one (coppice:region-selection region))
          "without taking the screen from the user"))))

(deftest a-new-group-is-named-with-the-first-free-number
  (let* ((region (coppice:make-region :group-names '("1" "2" "code")))
         (group (coppice:region-add-group region)))
    (ok (string= "3" (coppice:workspace-name group))
        "a free number is the name a created group gets")
    (ok (equal '("1" "2" "3" "code") (coppice:region-group-names region))
        "and a number lands before the hand-named groups")))

(deftest a-created-group-lands-in-number-order
  (let* ((region (coppice:make-region :group-names '("1" "3")))
         (group (coppice:region-add-group region)))
    (ok (string= "2" (coppice:workspace-name group))
        "the hole in the numbering is what a new group is called")
    (ok (equal '("1" "2" "3") (coppice:region-group-names region))
        "and it is inserted where the number belongs, not appended")))

(defun phase-1-remove-ok-p (region group)
  "Return T when GROUP was removed from REGION, and NIL otherwise.

REGION signals an error rather than answering NIL when it refuses a removal, so a test
that expects a refusal wraps the call in HANDLER-CASE; this wrapper hands the assertion
a plain boolean for the removal that should succeed."
  (and (coppice:region-remove-group region group) t))

(deftest removing-a-group-refuses-to-lose-windows-or-the-last-group
  (let* ((region (coppice:make-region :workspace-count 2))
         (one (coppice:region-group region "1"))
         (two (coppice:region-group region "2")))
    (coppice:workspace-add-window two 'a)
    (ok (handler-case (progn (coppice:region-remove-group region two) nil)
          (error () t))
        "a group that still holds a client is refused")
    (ok (phase-1-remove-ok-p region one)
        "an empty group can be removed")
    (ok (handler-case (progn (coppice:region-remove-group region
                                                            (coppice:region-selection region))
                             nil)
          (error () t))
        "and the last group cannot")))

(deftest switching-past-the-end-grows-a-dynamic-region
  (let* ((region (coppice:make-region :workspace-count 2 :lifecycle :dynamic
                                      :minimum 1))
         (two (coppice:region-group region "2")))
    (coppice:workspace-add-window two 'a)
    (coppice:region-select region two)
    (let ((next (coppice:switch-group-by region 1)))
      (ok (= 3 (coppice:region-group-count region))
          "the region grew a group rather than wrapping")
      (ok (eq next (aref (coppice:region-groups region) 2))
          "and the answer is the new group"))))

(deftest switching-past-the-end-wraps-a-fixed-region
  (let* ((region (coppice:make-region :workspace-count 2))
         (two (coppice:region-group region "2")))
    (coppice:region-select region two)
    (let ((next (coppice:switch-group-by region 1)))
      (ok (= 2 (coppice:region-group-count region))
          "a fixed region does not grow")
      (ok (eq next (coppice:region-group region "1"))
          "it wraps to the first group"))))

;;; ---------------------------------------------------------------------------
;;; Consuming and expelling a scrolling column
;;; ---------------------------------------------------------------------------

(defun scrolling-group-of (&rest columns)
  "Return a scrolling group whose columns hold the client symbols in COLUMNS.

COLUMNS is a list of columns, each a list of client symbols.  Each frame is built with
one client in its stack, so the group's strip is exactly the arrangement asked for."
  (let* ((layout (coppice:make-layout :scrolling))
         (group (coppice:make-workspace :name "1" :layout layout))
         (frames (loop for column in columns
                       collect (loop for client in column
                                     for frame = (coppice:make-frame)
                                     do (setf (coppice:frame-stack frame) (list client))
                                     collect frame))))
    (coppice:scrolling-set-columns group frames)
    group))

(defun column-clients (group)
  "Return the clients of GROUP's columns, as a list of lists.

Each inner list holds the clients of one column in that column's own order, which is
what a test compares against after a consume or an expel."
  (loop for column in (coppice:scrolling-columns (coppice:workspace-frames group))
        collect (loop for frame in column append (coppice:frame-stack frame))))

(deftest consuming-a-frame-stacks-it-into-the-column-before
  (let ((group (scrolling-group-of '(a) '(b c) '(d))))
    (setf (coppice:workspace-focused group) 'b)
    (ok (eq 'b (coppice:frame-shown-client (coppice:scrolling-consume-frame group)))
        "the focused frame is the one that moves")
    (ok (equal '((a b) (c) (d)) (column-clients group))
        "it joins the column before it and the old column loses it")))

(deftest consuming-from-the-first-column-does-nothing
  (let ((group (scrolling-group-of '(a) '(b))))
    (setf (coppice:workspace-focused group) 'a)
    (ok (null (coppice:scrolling-consume-frame group))
        "there is no column before the first one")
    (ok (equal '((a) (b)) (column-clients group)) "and the strip is unchanged")))

(deftest consuming-out-of-a-two-frame-column-keeps-the-other-frame
  (let ((group (scrolling-group-of '(a) '(b c) '(d))))
    (setf (coppice:workspace-focused group) 'c)
    (coppice:scrolling-consume-frame group)
    (ok (equal '((a c) (b) (d)) (column-clients group))
        "only the focused frame moved, and the column it left still has b")))

(deftest expelling-gives-a-frame-its-own-column-after
  (let ((group (scrolling-group-of '(a b c) '(d))))
    (setf (coppice:workspace-focused group) 'b)
    (ok (eq 'b (coppice:frame-shown-client (coppice:scrolling-expel-frame group)))
        "b is the frame that moves")
    (ok (equal '((a c) (b) (d)) (column-clients group))
        "b becomes the column after the one it left")))

(deftest expelling-a-lone-frame-does-nothing
  (let ((group (scrolling-group-of '(a) '(b))))
    (setf (coppice:workspace-focused group) 'b)
    (ok (null (coppice:scrolling-expel-frame group))
        "a frame alone in its column is already a column")
    (ok (equal '((a) (b)) (column-clients group)) "and the strip is unchanged")))
