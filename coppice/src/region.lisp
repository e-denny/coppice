;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; Regions: the rectangles an output is divided into, and the groups they show.
;;;;
;;;; A region is a part of a screen with its own policy.  A LEAF region holds an
;;;; ordered set of groups, one of which is selected, and one layout; a REGION-SPLIT
;;;; divides a rectangle between two regions.  So an ultra-wide screen can run a
;;;; DWINDLE layout in its left half and a FLOATING layout in its right, side by side,
;;;; each with its own groups -- a layout is not a property of a whole screen.
;;;;
;;;; GROUPING is the region's answer to what a group is for:
;;;;
;;;;   :DESKTOPS  a conventional virtual desktop set.  A client is in one group, so
;;;;              selecting another group hides it, and assigning it to a second group
;;;;              moves it there.
;;;;   :TAGS      a tag set in the StumpWM/dwl/mango sense.  A client may be in several
;;;;              groups at once and is arranged differently in each; selecting a group
;;;;              shows the clients whose membership includes it.
;;;;
;;;; Both are the same data -- a client's membership is a place in a group's frame
;;;; tree -- and differ only in what ASSIGN-CLIENT is allowed to leave behind.  A
;;;; region always has exactly one selected group, which is what keeps a client
;;;; displayed at most once even under :TAGS.

(in-package #:cl-user)

(in-package #:coppice)

(defclass region-node ()
  ((name :initarg :name :initform nil :accessor region-name)
   (x :initarg :x :initform 0 :accessor region-x)
   (y :initarg :y :initform 0 :accessor region-y)
   (width :initarg :width :initform 1280 :accessor region-width)
   (height :initarg :height :initform 800 :accessor region-height)
   (output :initform nil :accessor region-output))
  (:documentation
   "A rectangle of an output: the leaves hold groups and the splits divide space.

X, Y, WIDTH and HEIGHT are in the output's layout coordinates.  OUTPUT is the output
the region belongs to, which is what makes "displayed once across all monitors" a
question with an answer: a client's groups all live in one region, and a region lives
on one output.  NAME is what a configuration calls the region, so a (split ...) and a
(group ...) can refer to it; a region made by a command rather than a file has no name
and is referred to as the object."))

(defclass region (region-node)
  ((grouping :initarg :grouping :initform :desktops :accessor region-grouping)
   (lifecycle :initarg :lifecycle :initform :fixed :accessor region-lifecycle)
   (minimum :initarg :minimum :initform 1 :accessor region-minimum)
   (groups :initarg :groups :initform #() :accessor region-groups)
   (selection :initform nil :accessor region-selection)
   (layout :initarg :layout :initform nil :accessor region-layout))
  (:documentation
   "A part of a screen that shows one of its groups at a time.

GROUPING is :DESKTOPS or :TAGS (see the file commentary).  LIFECYCLE says where the
group set comes from: :FIXED pre-defines it and keeps every group even when empty (the
count is the count), while :DYNAMIC creates a group when a launch needs one and removes
a group that has lost its last client.  MINIMUM is how few groups a dynamic region will
prune down to, so a session can start with empty groups on purpose and still get the
create-on-demand behaviour.  GROUPS is a vector of WORKSPACE objects, oldest first as
the user named them; SELECTION is the one being shown.  LAYOUT is the rule that divides
the region among the selected group's frames, or NIL when each group brings its own."))

(defclass region-split (region-node)
  ((direction :initarg :direction :initform :row :accessor region-split-direction)
   (ratio :initarg :ratio :initform 1/2 :accessor region-split-ratio)
   (first :initarg :first :accessor region-first)
   (second :initarg :second :accessor region-second))
  (:documentation
   "Two regions sharing a rectangle, divided by DIRECTION and RATIO.

DIRECTION is :ROW for side by side and :COLUMN for one above the other; RATIO is the
first's share.  Each side is itself a region or a split, so a screen divides as far as
the user wants.  The split's own rectangle is the one its parent gave it."))

;;; ---------------------------------------------------------------------------
;;; Building a region
;;; ---------------------------------------------------------------------------

(defmethod region-rect ((node region-node))
  "The rectangle NODE occupies, as (X Y WIDTH HEIGHT)."
  (list (region-x node) (region-y node) (region-width node) (region-height node)))

(defmethod region-rect (node)
  (error "~S is not a region: a group needs a region to ask for its rectangle" node))

(defmethod region-layout ((node region-node))
  "A split has no layout of its own; its leaves do."
  nil)

(defun region-group-names (region)
  "The names of REGION's groups, in order, as strings."
  (map 'list #'workspace-name (region-groups region)))

(defun make-groups (names &key layout)
  "A vector of new groups named NAMES, each with LAYOUT when given."
  (coerce (loop for name in names
                collect (make-instance 'workspace
                                       :name (if (stringp name) name (string name))
                                       :layout layout))
          'vector))

(defun make-region (&key name (x 0) (y 0) (width 1280) (height 800)
                         (grouping :desktops) (lifecycle :fixed) (minimum 1) layout
                         group-names (workspace-count 9))
  "A leaf region at X, Y, WIDTH by HEIGHT, with its own grouping and groups.

GROUPING is :DESKTOPS (the default) or :TAGS.  LIFECYCLE is :FIXED (the default) or
:DYNAMIC, and MINIMUM is how few groups a dynamic region will prune down to.  The two
ways to start a session with empty groups are the same knob seen from either end: a
:fixed region with a workspace count pre-defines that many, and a :dynamic region with
the same count as its minimum starts with them and still creates and removes groups as
clients come and go.  GROUP-NAMES, when given, names the groups and decides how many
there are; otherwise WORKSPACE-COUNT groups are made, named \"1\" through the count.
LAYOUT is the region's own rule and NIL lets each group bring its own.  NAME is what
the configuration calls the region, or NIL for a region made without a file.  The first
group is selected.  Returns the region."
  (unless (member grouping '(:desktops :tags))
    (error "GROUPING must be :DESKTOPS or :TAGS, not ~S" grouping))
  (unless (member lifecycle '(:fixed :dynamic))
    (error "LIFECYCLE must be :FIXED or :DYNAMIC, not ~S" lifecycle))
  (unless (and (integerp workspace-count) (plusp workspace-count))
    (error "WORKSPACE-COUNT must be a positive integer, not ~S" workspace-count))
  (unless (and (integerp minimum) (<= 1 minimum workspace-count))
    (error "MINIMUM must be between 1 and WORKSPACE-COUNT (~D), not ~S"
           workspace-count minimum))
  (let* ((names (or group-names
                    (loop for index below workspace-count
                          collect (format nil "~D" (1+ index)))))
         (region (make-instance 'region
                                :name name
                                :x x :y y :width width :height height
                                :grouping grouping :lifecycle lifecycle
                                :minimum minimum :layout layout
                                :groups (make-groups names :layout layout))))
    (setf (region-selection region) (aref (region-groups region) 0))
    (dolist (group (coerce (region-groups region) 'list))
      (setf (workspace-region group) region))
    region))

(defun region-set-groups (region groups)
  "Give REGION these groups and return the vector it now holds.

Each group is told which region it belongs to, which is how a group answers where its
rectangle is when a floating layout cascades a new frame.  The selection is kept when
it is still one of the groups and is the first group otherwise; an empty set leaves no
selection, which a region may have while it waits to be given some.  GROUPS may be a
vector or a list of WORKSPACE objects."
  (let ((previous (region-selection region))
        (groups (coerce groups 'vector)))
    (setf (region-groups region) groups)
    (loop for group across groups
          do (setf (workspace-region group) region))
    (setf (region-selection region)
          (if (and previous (position previous groups :test #'eq))
              previous
              (and (plusp (length groups)) (aref groups 0))))
    groups))

(defun make-region-split (first second &key (direction :row) (ratio 1/2))
  "A split of FIRST and SECOND, divided by DIRECTION at RATIO.

The split's rectangle is the two children's, and the children are then given their
shares of it, so a split built from placed leaves keeps its geometry and a split built
from bare ones starts as a division of their union.  RATIO is clamped the way a frame
split's is, because it is the same arithmetic.  Returns the split."
  (let* ((row (eq direction :row))
         (width (if row (+ (region-width first) (region-width second))
                    (max (region-width first) (region-width second))))
         (height (if row (max (region-height first) (region-height second))
                     (+ (region-height first) (region-height second))))
         (split (make-instance 'region-split
                               :direction direction
                               :ratio (max 0.05 (min 0.95 ratio))
                               :first first :second second)))
    (region-resize split (min (region-x first) (region-x second))
                   (min (region-y first) (region-y second))
                   width height)))

(defun region-resize (node x y width height)
  "Move and resize NODE, and give a split's children their shares again.

A leaf simply takes the new rectangle.  A split divides its new rectangle by its own
direction and ratio with no gap, because the gap between frames is the layout's
business and a split of regions is a division of the screen, not of a group's
arrangement.  Returns NODE."
  (setf (region-x node) x
        (region-y node) y
        (region-width node) (max 1 width)
        (region-height node) (max 1 height))
  (when (typep node 'region-split)
    (multiple-value-bind (first-x first-y first-width first-height
                          second-x second-y second-width second-height)
        (split-rects x y (max 1 width) (max 1 height)
                     (region-split-direction node) (region-split-ratio node) 0)
      (region-resize (region-first node) first-x first-y first-width first-height)
      (region-resize (region-second node) second-x second-y second-width second-height)))
  node)

(defun region-split-area (node &key region (direction :row) (ratio 1/2)
                                  groups grouping layout)
  "Split a leaf of NODE in two and return the new tree.

REGION names the leaf to divide and defaults to the first one.  The groups of that
leaf stay on the first side; the second side starts with a copy of the group names,
empty, so bindings and queries that name a group find one on both sides of the split.
GROUPS overrides that with the second side's own group objects, GROUPING its grouping
model, and LAYOUT its layout.  Signals an error when REGION is not a leaf of NODE."
  (let ((target (or region (first (region-leaves node)))))
    (unless (member target (region-leaves node) :test #'eq)
      (error "~S is not a leaf of ~S" target node))
    (labels ((divide (node)
               (cond ((eq node target)
                      (let ((second (make-region
                                     :x (region-x node) :y (region-y node)
                                     :width (region-width node)
                                     :height (region-height node)
                                     :grouping (or grouping (region-grouping node))
                                     :lifecycle (region-lifecycle node)
                                     :minimum (region-minimum node)
                                     :layout (or layout (region-layout node))
                                     :group-names (region-group-names node))))
                        (when groups
                          (region-set-groups second groups))
                        (let ((split (make-instance 'region-split
                                                    :direction direction
                                                    :ratio (max 0.05 (min 0.95 ratio))
                                                    :first node :second second)))
                          (region-resize split (region-x node) (region-y node)
                                         (region-width node) (region-height node)))))
                     ((typep node 'region-split)
                      (let ((split (make-instance 'region-split
                                                  :direction (region-split-direction node)
                                                  :ratio (region-split-ratio node)
                                                  :first (divide (region-first node))
                                                  :second (divide (region-second node)))))
                        (region-resize split (region-x node) (region-y node)
                                       (region-width node) (region-height node))))
                     (t node))))
      (divide node))))
(defun region-leaves (node)
  "The leaf regions of NODE, in layout order."
  (if (typep node 'region-split)
      (append (region-leaves (region-first node))
              (region-leaves (region-second node)))
    (list node)))

;;; ---------------------------------------------------------------------------
;;; Groups and their clients
;;; ---------------------------------------------------------------------------

(defun region-group (region name)
  "The group of REGION called NAME, or NIL.

NAME is matched as a string, so both \"2\" and a symbol with that name work."
  (find (string name) (region-groups region)
        :key #'workspace-name :test #'string=))

(defun region-group-index (region group)
  "The position of GROUP in REGION's group order, or NIL."
  (position group (region-groups region) :test #'eq))

(defun region-select (region group)
  "Show GROUP on REGION and return it.

GROUP is a group of REGION or a name for one.  Only the selection changes here: the
caller shows and hides windows, because that is the scene's business.  A group that
does not belong to REGION is an error rather than a silent NIL, because a binding that
names a group on the wrong side of a split has made a mistake worth hearing about."
  (let ((group (etypecase group
                 (workspace group)
                 (string (or (region-group region group)
                             (error "no group named ~S in region ~S" group region)))
                 (symbol (or (region-group region (string group))
                             (error "no group named ~S in region ~S" group region))))))
    (unless (region-group-index region group)
      (error "the group ~S is not in region ~S" (workspace-name group) region))
    (setf (region-selection region) group)
    group))

(defun region-selected-p (region group)
  "True when GROUP is what REGION is showing."
  (eq group (region-selection region)))

(defun region-clients (region &key all)
  "The clients REGION is showing, or with ALL every client of every one of its groups.

The shown clients are those of the selected group: one per frame, the frame's tab.  A
client that is a member of two groups appears once, in the group that is selected,
which is exactly the single-display rule seen from the region's side."
  (if all
      (loop for group across (region-groups region)
            append (workspace-windows group))
      (let ((selection (region-selection region)))
        (and selection (workspace-visible-clients selection)))))

(defun region-all-groups (node)
  "Every group of every leaf of NODE, in order."
  (loop for leaf in (region-leaves node)
        append (coerce (region-groups leaf) 'list)))

;;; ---------------------------------------------------------------------------
;;; Growing and shrinking the group set (D147)
;;; ---------------------------------------------------------------------------

(defun region-group-count (region)
  "How many groups REGION has now."
  (length (region-groups region)))

(defun region-next-group-name (region)
  "The smallest number REGION does not have a group called, as a string.

Numeric names are what an output's groups are called by default, so a group created on
demand is also a number a binding can reach.  The smallest free number is used, so a set
that was 1 through 9 stays 1 through 9 as groups come and go -- the number is a slot, not
a name a group keeps once it is gone.  A group named something else does not disturb the
count: a region with \"1\", \"2\" and \"code\" answers \"3\"."
  (let ((used (map 'list #'workspace-name (region-groups region))))
    (loop for index from 1
          for name = (format nil "~D" index)
          unless (member name used :test #'string=)
            return name)))

(defun group-name-number (name)
  "NAME read as a positive integer, or NIL when it is not one."
  (handler-case (let ((number (parse-integer name :junk-allowed nil)))
                  (and (plusp number) number))
    (error () nil)))

(defun region-group-slot (region name)
  "Where a group called NAME belongs in REGION's order.

Groups keep the order a user expects from their names: a number goes before the first
group that is not numbered below it, so a region created as 1, 3 and then given 2 reads
1, 2, 3 and a number added to 1, 2, code reads 1, 2, 3, code; a name that is not a number
goes at the end, where the tags and the hand-named groups live.  This is what keeps SWITCH-GROUP-BY's next and previous meaning the
neighbours a person sees."
  (let ((number (group-name-number name))
        (groups (region-groups region)))
    (if (null number)
        (length groups)
        (or (loop for index from 0 below (length groups)
                  for other = (group-name-number (workspace-name (aref groups index)))
                  when (or (null other) (> other number))
                    return index)
            (length groups)))))

(defun region-add-group (region &key name layout select)
  "Add a group to REGION and return it.

NAME defaults to the smallest unused number (REGION-NEXT-GROUP-NAME), LAYOUT to the
region's own, and SELECT says whether the new group becomes the shown one -- false by
default, because a group created ahead of a launch must not steal the screen from the
group the user is in.  The group is placed by REGION-GROUP-SLOT, so numbered groups stay
in numeric order however often groups come and go.  Returns the group."
  (let* ((name (if (null name)
                   (region-next-group-name region)
                   (if (stringp name) name (string name))))
         (group (make-instance 'workspace
                               :name name
                               :layout (or layout (region-layout region))))
         (slot (region-group-slot region name)))
    (setf (region-groups region)
          (concatenate 'vector
                       (subseq (region-groups region) 0 slot)
                       (vector group)
                       (subseq (region-groups region) slot)))
    (setf (workspace-region group) region)
    (when select
      (region-select region group))
    group))

(defun region-remove-group (region group)
  "Remove GROUP from REGION and return it, or NIL when it was not there.

A region always keeps one group, and a group that still holds clients is refused: a
removal that silently dropped windows would be a worse answer than an error, and the
caller that means it can move them first and remove the group after.  When the removed
group was the selected one, the group before it takes the selection, or the first one
when it was the first."
  (let ((index (region-group-index region group)))
    (when index
      (when (= 1 (region-group-count region))
        (error "a region keeps at least one group; ~S is the last one"
               (workspace-name group)))
      (when (workspace-windows group)
        (error "the group ~S still holds ~D client~:P; move them before removing it"
               (workspace-name group) (length (workspace-windows group))))
      (setf (region-groups region)
            (concatenate 'vector
                         (subseq (region-groups region) 0 index)
                         (subseq (region-groups region) (1+ index))))
      (setf (workspace-region group) nil)
      (when (eq group (region-selection region))
        (setf (region-selection region)
              (aref (region-groups region) (max 0 (1- index)))))
      group)))

(defun region-prune-groups (region)
  "Remove the empty groups a :DYNAMIC region no longer needs, and return the count.

Only :FIXED territory is untouched.  A group is removed when it is empty, is not the
selected one -- a user sitting in an empty group is not surprised by it disappearing --
and the region would still have at least MINIMUM groups without it.  A region therefore
never shrinks below its minimum, never loses the group being shown, and never loses its
last group.  Returns how many groups were removed."
  (if (eq (region-lifecycle region) :dynamic)
      (let ((removed 0)
            (minimum (region-minimum region)))
        (dolist (group (coerce (region-groups region) 'list))
          (when (and (> (region-group-count region) minimum)
                     (not (eq group (region-selection region)))
                     (null (workspace-windows group)))
            (when (region-remove-group region group)
              (incf removed))))
        removed)
      0))

(defun region-ensure-empty-ahead (region)
  "In a :DYNAMIC region, make sure there is an empty group after the selected one.

This is the create-on-demand half: a launch into the region fills the group the user is
in, and the region puts an empty group after it, so the next launch or the next
\"switch right\" has somewhere to go without the user asking for a group first.  :FIXED
regions do nothing here -- their groups were decided when they were made.  Returns the
empty group, whether it was created or already there, or NIL when nothing was needed."
  (when (eq (region-lifecycle region) :dynamic)
    (let* ((groups (coerce (region-groups region) 'list))
           (selection (region-selection region))
           (index (or (position selection groups :test #'eq) 0))
           (after (nthcdr (1+ index) groups)))
      (or (find-if (lambda (group) (null (workspace-windows group))) after)
          (when (and selection (workspace-windows selection))
            (region-add-group region))))))

(defun region-live-groups (region)
  "The groups of REGION that hold at least one client, in order."
  (remove-if (lambda (group) (null (workspace-windows group)))
             (coerce (region-groups region) 'list)))

;;; ---------------------------------------------------------------------------
;;; Laying a region out
;;; ---------------------------------------------------------------------------

(defmethod (setf workspace-layout) :around (layout workspace)
  "Keep WORKSPACE's frames where they are when the layout is replaced.

A tiling layout computes each frame's rectangle and keeps none; the floating layout
gives every frame the rectangle it remembers (FRAME-RECT) and cascades a frame that has
none.  Without recording the rectangles in force first, converting a group from :master
to :floating forgot where every window was and cascaded them from the corner, so the
keypress meant to free the windows moved them all (D249).  Each frame that holds a client
gets the rectangle the old layout gave it, so the new layout starts from what is on the
screen; a tiling layout ignores FRAME-RECT and arranges the same frames by its own rule.
A group with no region has no place on a screen yet and nothing to record."
  (when (and layout (not (eq layout (workspace-layout workspace))))
    (let ((region (workspace-region workspace)))
      (when region
        (dolist (rect (workspace-frame-rects workspace
                                             (region-x region) (region-y region)
                                             (region-width region) (region-height region)))
          (let ((frame (first rect)))
            ;; A maximized frame is drawn at the group's area, not at its own rectangle,
            ;; so recording that would make it unmaximize into the whole region.
            (when (and (frame-stack frame) (not (frame-maximized-p frame)))
              (setf (frame-rect frame) (rest rect))))))))
  (call-next-method))

(defun region-apply-layout (region)
  "Lay REGION's selected group out inside REGION and return the frame rectangles.

The group's own layout, or the region's, divides the rectangle; each frame's shown
client is placed in its frame.  A leaf with no group selected does nothing, which is a
region waiting for its groups to be given to it."
  (let ((selection (region-selection region)))
    (when selection
      (apply-workspace-layout selection
                              (region-x region) (region-y region)
                              (region-width region) (region-height region)))))

(defun region-show (region group visible)
  "Show or hide GROUP's clients on REGION.

VISIBLE true shows each frame's tab and hides the other members of the frame; NIL hides
the whole group.  A group that is not selected is not shown, whatever VISIBLE says,
because a region displays one group and the selection is the answer to which.  Hiding
moves nothing: only the scene nodes change, so a hidden group keeps its geometry until
it is shown again.  Returns GROUP."
  (if (and visible (region-selected-p region group))
      (apply-workspace-layout group
                              (region-x region) (region-y region)
                              (region-width region) (region-height region))
      (dolist (client (workspace-windows group))
        (let ((node (and client (cf:surface-scene-node client))))
          (when node
            (setf (scene:node-visible-p node) nil)))))
  group)

;;; ---------------------------------------------------------------------------
;;; Configuring regions
;;; ---------------------------------------------------------------------------
;;
;; A configuration builds a screen by calling these.  DEFINE-REGION creates the region
;; objects a split will place; DEFINE-SPLIT joins them and installs the tree on the
;; output; SET-GROUP-LAYOUT gives one group its own rule.  Nothing is deferred to a
;; validation pass: each call changes the compositor, and the order in the file is the
;; order of the calls.

(defvar *defined-regions* (make-hash-table :test #'equal)
  "The regions the current load has created, keyed by (OUTPUT-NAME . REGION-NAME).

It is working state for one load: DEFINE-SPLIT resolves its operands here, and
BEGIN-CONFIGURATION empties it before the next file is evaluated.")

(defun config-target-outputs (compositor output-name)
  "The outputs COMPOSITOR calls OUTPUT-NAME, or every output when it is NIL.

A name no connected output has is not an error: the caller records the description for
hotplug and changes nothing now."
  (if output-name
      (remove-if-not (lambda (output)
                       (string-equal (output-name output) output-name))
                     (compositor-outputs compositor))
      (compositor-outputs compositor)))

(defun defined-region (output region-name)
  "The region OUTPUT calls REGION-NAME in the current load, or NIL."
  (and output
       (gethash (cons (string-downcase (output-name output)) region-name)
                *defined-regions*)))

(defun region-defined-for-output-p (output)
  "Whether the current load has defined any region on OUTPUT."
  (let ((name (string-downcase (output-name output))))
    (loop for key being the hash-keys of *defined-regions*
          thereis (string= (car key) name))))

(defun record-region-definition (compositor output-key description)
  "Remember DESCRIPTION as the region definition for OUTPUT-KEY on COMPOSITOR.

OUTPUT-KEY is an output name, or NIL for the definition that describes every output.
The template is what a screen plugged in later is built from; the region objects made
now are separate."
  (let* ((entries (compositor-region-definitions compositor))
         (entry (assoc output-key entries :test #'equal))
         (name (getf description :name)))
    (if entry
        (setf (cdr entry)
              (append (remove name (cdr entry)
                              :key (lambda (region) (getf region :name))
                              :test #'string-equal)
                      (list description)))
        (setf (compositor-region-definitions compositor)
              (append entries (list (cons output-key (list description))))))))

(defun config-region-descriptions (compositor output-key)
  "The region descriptions COMPOSITOR holds for OUTPUT-KEY, or NIL."
  (cdr (assoc output-key (compositor-region-definitions compositor) :test #'equal)))

(defun record-region-split (compositor output-key description)
  "Remember DESCRIPTION as OUTPUT-KEY's top-level split on COMPOSITOR."
  (let ((entries (remove output-key (compositor-region-splits compositor)
                         :key #'car :test #'equal)))
    (setf (compositor-region-splits compositor)
          (acons output-key description entries))))

(defun config-region-split (compositor output-key)
  "The top-level split COMPOSITOR holds for OUTPUT-KEY, or NIL."
  (cdr (assoc output-key (compositor-region-splits compositor) :test #'equal)))

(defun record-group-layout (compositor output-key region-name group-name spec)
  "Remember SPEC as GROUP-NAME's layout in REGION-NAME on OUTPUT-KEY."
  (let* ((key (cons output-key region-name))
         (entries (compositor-group-layout-specs compositor))
         (entry (assoc key entries :test #'equal)))
    (unless entry
      (setf entry (list key)
            entries (append entries (list entry))
            (compositor-group-layout-specs compositor) entries))
    (when spec
      (setf (cdr entry)
            (append (remove group-name (cdr entry)
                            :key #'car :test #'string-equal)
                    (list (cons group-name spec)))))))

(defun group-layout-template (compositor output-key region-name group-name)
  "The layout spec remembered for GROUP-NAME of REGION-NAME on OUTPUT-KEY, or NIL.

An output-specific entry wins over the entry for every output, which is what makes a
screen that appears later get the rule its own block named."
  (let* ((entries (compositor-group-layout-specs compositor))
         (entry (or (assoc (cons output-key region-name) entries :test #'equal)
                    (assoc (cons nil region-name) entries :test #'equal))))
    (and entry (cdr (assoc group-name (cdr entry) :test #'string-equal)))))

(defun region-from-description (description output compositor)
  "The region DESCRIPTION describes on OUTPUT, with its groups' layouts.

This is the builder hotplug and a one-region screen use; DEFINE-REGION is the same
shape with the region objects kept for DEFINE-SPLIT to place."
  (let* ((name (getf description :name))
         (group-names (copy-list (getf description :group-names)))
         (spec (getf description :spec))
         (output-key (string-downcase (output-name output)))
         (region (make-region :name name
                              :x 0 :y 0
                              :width (output-width output)
                              :height (output-height output)
                              :grouping (getf description :grouping)
                              :lifecycle (getf description :lifecycle)
                              :minimum (or (getf description :minimum) 1)
                              :group-names group-names
                              :layout nil)))
    (when spec
      (setf (region-layout region) (layout-from-spec spec :compositor compositor)))
    (dolist (group (coerce (region-groups region) 'list))
      (let ((group-name (workspace-name group)))
        (set-group-layout-object
         group
         (layout-spec-for-group compositor group-name spec
                                (group-layout-template compositor output-key
                                                       name group-name))
         compositor)))
    region))

(defun make-region-tree (description regions output compositor)
  "The tree DESCRIPTION places on OUTPUT, made from REGIONS descriptions.

A leaf is made with its grouping, lifecycle, group names and own layout; a split divides
the output's rectangle by direction and ratio with no gap, because a gap between frames
is a layout's business (D143)."
  (ecase (getf description :kind)
    (:region
     (let ((region-description
             (find (getf description :name) regions
                   :key (lambda (region) (getf region :name))
                   :test #'string-equal)))
       (unless region-description
         (error "the region tree names ~S, which the configuration does not describe"
                (getf description :name)))
       (region-from-description region-description output compositor)))
    (:split
     (let* ((first (make-region-tree (getf description :first) regions output compositor))
            (second (make-region-tree (getf description :second) regions output compositor))
            (split (make-region-split first second
                                      :direction (getf description :direction)
                                      :ratio (getf description :ratio))))
       (region-resize split 0 0 (output-width output) (output-height output))
       split))))

(defun default-region-tree-for-output (output)
  "One region covering OUTPUT, holding the groups OUTPUT's primary region has now."
  (let* ((old (output-primary-region output))
         (names (and old (map 'list #'workspace-name (region-groups old)))))
    (make-region :name nil
                 :x 0 :y 0
                 :width (output-width output) :height (output-height output)
                 :grouping (and old (region-grouping old))
                 :lifecycle (and old (region-lifecycle old))
                 :minimum (and old (region-minimum old))
                 :group-names (copy-list names))))

(defun define-region (name &rest options)
  "Define a region called NAME and return the region it made on each output.

OPTIONS are ordinary keyword arguments:

  :output NAME          the output this region belongs to, or every output
  :grouping :desktops   :desktops or :tags
  :lifecycle :fixed     :fixed or :dynamic
  :minimum N            the fewest groups a dynamic region keeps
  :groups (NAMES...)    the group names, in order
  :workspace-count N    how many numbered groups to make when :groups is omitted
  :layout TYPE          a layout name, or a list (TYPE :KEY VALUE ...)
  other keys            layout options, such as :master-count or :gaps

The name and the group names may be strings or symbols.  A region is a leaf of the
screen's tree; DEFINE-SPLIT joins regions into the tree.  A file with several regions
on one output must call DEFINE-SPLIT; a single region is installed as that output's
tree immediately."
  (let* ((compositor (config-compositor))
         (output-option (and (getf options :output)
                             (config-name-string (getf options :output) :downcase t)))
         (region-name (config-name-string name :downcase t))
         (groups (getf options :groups))
         (group-names (cond
                        (groups (mapcar #'config-group-name groups))
                        (t (loop for index below
                                 (or (getf options :workspace-count) 1)
                                 collect (format nil "~D" (1+ index))))))
         (layout-options (plist-without-keys options
                                             '(:output :grouping :lifecycle :minimum
                                               :groups :workspace-count :layout)))
         (spec (config-layout-spec (getf options :layout) layout-options))
         (description (list :kind :region
                            :name region-name
                            :grouping (config-keyword (or (getf options :grouping)
                                                          :desktops))
                            :lifecycle (config-keyword (or (getf options :lifecycle)
                                                           :fixed))
                            :minimum (or (getf options :minimum) 1)
                            :group-names group-names
                            :spec spec))
         (installed nil))
    (record-region-definition compositor output-option description)
    (dolist (output (config-target-outputs compositor output-option))
      (let ((first-p (not (region-defined-for-output-p output)))
            (region (region-from-description description output compositor)))
        (setf (gethash (cons (string-downcase (output-name output)) region-name)
                       *defined-regions*)
              region)
        (push region installed)
        ;; The first region on an output is a one-region screen until DEFINE-SPLIT
        ;; joins it to another.  A later region is only placed by that split, so
        ;; defining it does not install it over the first.
        (when (and first-p
                   (not (config-region-split compositor output-option))
                   (not (config-region-split
                         compositor (string-downcase (output-name output)))))
          (install-region-tree-object compositor output region))))
    (apply-layout compositor)
    (first installed)))

(defun split (direction ratio first second)
  "A split tree description dividing FIRST and SECOND by DIRECTION and RATIO.

DIRECTION is :row or :column and RATIO is the first side's share, such as 1/2.  FIRST
and SECOND are region names, region objects from DEFINE-REGION, or other SPLIT nodes.
This function only builds the description; DEFINE-SPLIT makes it an output's tree."
  (flet ((operand (value)
           (cond
             ((and (consp value) (member (getf value :kind) '(:region :split)))
              value)
             (t (list :kind :region
                      :name (config-name-string value :downcase t))))))
    (list :kind :split
          :direction (config-keyword direction)
          :ratio ratio
          :first (operand first)
          :second (operand second))))

(defun build-defined-tree (description output compositor)
  "The actual region tree DESCRIPTION describes on OUTPUT, using the defined regions."
  (ecase (getf description :kind)
    (:region
     (or (defined-region output (getf description :name))
         (error "there is no region named ~S on output ~S"
                (getf description :name) (output-name output))))
    (:split
     (let ((split (make-region-split
                   (build-defined-tree (getf description :first) output compositor)
                   (build-defined-tree (getf description :second) output compositor)
                   :direction (getf description :direction)
                   :ratio (getf description :ratio))))
       (region-resize split 0 0 (output-width output) (output-height output))
       split))))

(defun define-split (direction ratio first second &key output)
  "Make a split of FIRST and SECOND the region tree for OUTPUT (or every output).

This is the top-level form; nest SPLIT itself for a tree of three or more regions:

    (define-split :row 1/2 \"left\" (split :column 1/2 \"top\" \"bottom\"))"
  (let* ((compositor (config-compositor))
         (output-option (and output (config-name-string output :downcase t)))
         (description (split direction ratio first second)))
    (record-region-split compositor output-option description)
    (dolist (target (config-target-outputs compositor output-option))
      (install-region-tree-object
       compositor target
       (build-defined-tree description target compositor)))
    (apply-layout compositor)
    description))

(defun set-group-layout (region name &rest options)
  "Give the group NAME of REGION its own layout.

OPTIONS take :output and :layout like DEFINE-REGION, and every other key is a layout
option.  A group that names no layout is still declared, so the region knows it exists:

    (set-group-layout \"left\" \"2\" :layout :master :master-count 2)"
  (let* ((compositor (config-compositor))
         (output-option (and (getf options :output)
                             (config-name-string (getf options :output) :downcase t)))
         (region-name (config-name-string region :downcase t))
         (group-name (config-group-name name))
         (layout-options (plist-without-keys options '(:output :layout)))
         (spec (config-layout-spec (getf options :layout) layout-options))
         (found nil))
    (record-group-layout compositor output-option region-name group-name spec)
    (dolist (target (config-target-outputs compositor output-option))
      (let ((target-region (or (defined-region target region-name)
                               (region-named region-name compositor target))))
        (when target-region
          (setf found t)
          (let* ((group (region-group target-region group-name))
                 (workspace-spec
                   (cdr (assoc group-name (compositor-workspace-layout-specs compositor)
                               :test #'string=)))
                 (default-spec (compositor-default-layout-spec compositor))
                 (layout (cond
                           ((or spec workspace-spec)
                            (layout-from-spec (or spec workspace-spec)
                                              :compositor compositor))
                           ((region-layout target-region))
                           (default-spec
                            (layout-from-spec default-spec :compositor compositor))
                           (t
                            (layout-from-spec (list :type :master)
                                              :compositor compositor)))))
            (if group
                (setf (workspace-layout group) layout)
                (region-add-group target-region :name group-name
                                                :layout layout :select nil))))))
    (unless found
      (when (config-target-outputs compositor output-option)
        (error "there is no region named ~S~@[ on output ~S~]"
               region-name output-option)))
    (apply-layout compositor)
    (list region-name group-name spec)))
