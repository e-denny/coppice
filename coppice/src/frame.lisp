;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; Frames: the containers a group's clients are arranged in.
;;;;
;;;; A frame is a container that holds a stack of clients; the one shown is the
;;;; selected tab.  A frame can be empty, which is a slot waiting for a client: the
;;;; user splits an empty frame into two, launches a program, and it lands in the
;;;; frame that was selected.  A split joins two containers and gives each a share of
;;;; the space, so a group's arrangement is a tree whose leaves are frames.
;;;;
;;;; Geometry is not here.  A layout reads the tree and returns a rectangle per
;;;; frame (LAYOUT.lisp); this file only says what the tree is and how a client moves
;;;; in and out of it.  Nothing here is a scene node or a client request, so the
;;;; whole structure can be built and checked on symbols.
;;;;
;;;; Stack order is oldest first, and the shown index points into it.  A frame with
;;;; more than one client is a tab group; rotating it is moving the shown index, and
;;;; focusing a client that lives in the frame shows it, so the same operation is
;;;; "next tab" and "next window" depending on what the frame holds.

(in-package #:cl-user)

(in-package #:coppice)

(defclass container ()
  ()
  (:documentation
   "A node of a group's arrangement: a FRAME leaf, or a FRAME-SPLIT of two containers.

CONTAINER-FRAMES is the interface that matters: every layout works on the leaves in
order and never needs to know the shape of the tree above them."))

(defclass frame (container)
  ((stack :initarg :stack :initform nil :accessor frame-stack)
   (shown :initarg :shown :initform 0 :accessor frame-shown)
   (rect :initarg :rect :initform nil :accessor frame-rect)
   (content-origin :initform nil :accessor frame-content-origin)
   (decoration :initarg :decoration :initform nil :accessor frame-decoration)
   (decoration-nodes :initform nil :accessor frame-decoration-nodes)
   (extent :initarg :extent :initform nil :accessor frame-extent)
   (maximized-p :initform nil :accessor frame-maximized-p)
   ;; The size a configure has already been repeated for, as (WIDTH HEIGHT), or NIL.
   ;; A client may drop or clamp the configure that arrives with the map, and the one
   ;; repeat per size is what keeps a client that really cannot take the size from
   ;; being asked again on every commit (RETRY-TOPLEVEL-SIZE).
   (configure-retried :initform nil :accessor frame-configure-retried)
   ;; Whether the frame's opening animation has already run for the window that
   ;; filled this slot; a client that maps before its first buffer starts it at
   ;; the first mapped commit instead (MOTION.lisp).
   (entered-p :initform nil :accessor frame-entered-p))
  (:documentation
   "One container of a group: a stack of clients with one of them shown.

STACK is the clients in the frame, oldest first; each is a mapped toplevel.  SHOWN is
the index of the visible one, so a frame with two or more clients is a tab group.  An
empty STACK is an empty frame: a slot the user made on purpose and has not filled.
RECT is the frame's own rectangle, set by a FLOATING layout and ignored by the others;
it is also where a split remembers where the user put a frame, and the rectangle a
floating frame keeps because no layout divides the space for it.  CONTENT-ORIGIN is
where the last layout put the content inside the frame, as (X Y), which is what lets a
commit put a client back when the window geometry it declared changes; it is NIL before
the first layout.

DECORATION is the DECORATION the frame draws with, resolved from the configuration
when a client joins it; DECORATION-NODES are the scene nodes that draw it, created on
first use.  EXTENT is the fraction of its region's width a scrolling column asks for, or
NIL for "whatever the layout says", which is what keeps the setting with the column when
the focus moves off it.  Both live with the frame, so hiding a group hides its chrome with its
clients and a frame that is thrown away takes its nodes with it.  MAXIMIZED-P is the
frame's own: a maximized frame is given the group's whole area and the other frames are
hidden behind it, so every tab of the frame is maximized together and a layout pass
restores the arrangement by recomputing it rather than by remembering it."))

(defclass frame-split (container)
  ((direction :initarg :direction :initform :row :accessor split-direction)
   (ratio :initarg :ratio :initform 1/2 :accessor split-ratio)
   (first :initarg :first :accessor split-first)
   (second :initarg :second :accessor split-second))
  (:documentation
   "Two containers sharing a space, divided by DIRECTION and RATIO.

DIRECTION is :ROW for side by side and :COLUMN for one above the other.  RATIO is
FIRST's share, between 0.05 and 0.95, so neither side can be squeezed out of
existence.  The split remembers how the user divided the space; a layout that lays
frames out automatically (MASTER-STACK) ignores it, and one that follows the tree
(DWINDLE) reads it."))

(defun make-frame (&key stack shown rect extent)
  "A frame holding STACK, showing the client at SHOWN, placed at RECT.

STACK defaults to empty, which is an empty frame.  SHOWN defaults to the last client
in the stack, because a client that arrives takes the focus.  RECT is (X Y WIDTH
HEIGHT) or NIL; the automatic layouts ignore it and a floating one uses it.  EXTENT is
the fraction of the region's width a scrolling layout gives this frame's column, or NIL
to let the layout decide.  Returns the frame."
  (let ((stack (copy-list stack)))
    (make-instance 'frame
                   :stack stack
                   :shown (or shown (max 0 (1- (length stack))))
                   :rect rect
                   :extent extent)))

(defun make-frame-split (first second &key (direction :row) (ratio 1/2))
  "A split of FIRST and SECOND, split by DIRECTION at RATIO.

RATIO is clamped to the range 0.05 to 0.95, which keeps both sides usable at any
size.  Returns the split."
  (make-instance 'frame-split
                 :first first :second second
                 :direction direction
                 :ratio (max 0.05 (min 0.95 ratio))))

;;; ---------------------------------------------------------------------------
;;; The leaves
;;; ---------------------------------------------------------------------------

(defgeneric container-frames (container)
  (:documentation
   "The frames of CONTAINER, in layout order, oldest first.

A FRAME answers a list of itself and a FRAME-SPLIT answers its children's frames in
order, so the order of this list is the order layouts tile in."))

(defmethod container-frames ((frame frame))
  (list frame))

(defmethod container-frames ((split frame-split))
  (append (container-frames (split-first split))
          (container-frames (split-second split))))

(defun container-clients (container)
  "Every client in CONTAINER, in frame order and then in each frame's stack order.

A client appears once, because a client is in one frame's stack; the same client can
still be a member of another group, which is a different tree."
  (loop for frame in (container-frames container)
        append (frame-stack frame)))

(defun container-frame-of (container client)
  "The frame of CONTAINER whose stack holds CLIENT, or NIL."
  (find-if (lambda (frame) (member client (frame-stack frame) :test #'eq))
           (container-frames container)))

(defun container-frame-count (container)
  "How many frames CONTAINER has, empty ones included."
  (length (container-frames container)))

(defun container-first-frame (container)
  "The first frame of CONTAINER in layout order, or NIL when it has none."
  (first (container-frames container)))

(defun container-last-frame (container)
  "The last frame of CONTAINER in layout order, or NIL when it has none."
  (car (last (container-frames container))))

(defun container-depth-direction (container frame)
  "The direction of the split FRAME sits under, or NIL when it is the root.

A DWINDLE insertion alternates away from this, so a new frame is split across the
space its target has rather than along it.  FRAME is compared with EQ, so it must be a
frame of CONTAINER, not a client that lives in one."
  (labels ((walk (node direction)
             (cond ((eq node frame) direction)
                   ((typep node 'frame) nil)
                   (t (or (walk (split-first node) (split-direction node))
                          (walk (split-second node) (split-direction node)))))))
    (walk container nil)))

;;; ---------------------------------------------------------------------------
;;; Clients in a frame
;;; ---------------------------------------------------------------------------

(defun frame-client-count (frame)
  "How many clients FRAME holds; zero for an empty frame."
  (length (frame-stack frame)))

(defun frame-empty-p (frame)
  "True when FRAME holds no client."
  (null (frame-stack frame)))

(defun frame-shown-client (frame)
  "The client of FRAME that is displayed, or NIL for an empty frame."
  (let ((stack (frame-stack frame)))
    (and stack (nth (min (frame-shown frame) (1- (length stack))) stack))))

(defun frame-add-client (frame client)
  "Put CLIENT at the end of FRAME's stack, show it, and return CLIENT.

A client already in the frame keeps its place and is shown rather than duplicated, so
adding twice is harmless.  The shown index follows the client, which is what makes a
new window the visible tab."
  (let ((index (position client (frame-stack frame) :test #'eq)))
    (unless index
      (setf (frame-stack frame) (append (frame-stack frame) (list client))
            index (1- (length (frame-stack frame)))))
    (setf (frame-shown frame) index)
    client))

(defun frame-remove-client (frame client)
  "Remove CLIENT from FRAME and return CLIENT, or NIL when it was not there.

The shown index stays on the same client when the client before it is removed and
moves back one when the shown client itself goes, so removing the visible tab shows
its neighbour instead of jumping to the first one."
  (let* ((stack (frame-stack frame))
         (index (position client stack :test #'eq))
         (shown (frame-shown frame)))
    (when index
      (setf (frame-stack frame) (remove client stack :test #'eq))
      (setf (frame-shown frame)
            (max 0 (min (if (< index shown) (1- shown) shown)
                        (1- (length (frame-stack frame))))))
      client)))

(defun frame-show-client (frame client)
  "Show CLIENT as FRAME's tab and return it, or NIL when CLIENT is not in FRAME.

Showing is setting the shown index; the client's pixels were already being kept, so
nothing is reconfigured."
  (let ((index (position client (frame-stack frame) :test #'eq)))
    (when index
      (setf (frame-shown frame) index)
      client)))

(defun frame-rotate (frame &key (direction :next))
  "Show the next (:NEXT) or previous (:PREVIOUS) client of FRAME and return it.

A frame with one client rotates to itself.  DIRECTION must be :NEXT or :PREVIOUS.
Returns the client now shown, or NIL for an empty frame."
  (let* ((stack (frame-stack frame))
         (count (length stack))
         (step (ecase direction (:next 1) (:previous -1))))
    (when (plusp count)
      (setf (frame-shown frame) (mod (+ (frame-shown frame) step) count))
      (frame-shown-client frame))))

;;; ---------------------------------------------------------------------------
;;; Splitting and pruning the tree
;;; ---------------------------------------------------------------------------

(defun container-split-frame (container frame &key (direction :row) (ratio 1/2))
  "Replace FRAME in CONTAINER with a split of FRAME and a new empty frame.

FRAME keeps what it holds, so splitting a frame with a client gives a client and an
empty slot beside it, and splitting an empty frame gives two empty slots: the user
then chooses where the next client goes.  DIRECTION and RATIO are the split's, as
MAKE-FRAME-SPLIT takes them.  Returns the new tree."
  (labels ((walk (node)
             (cond ((eq node frame)
                    (make-frame-split node (make-frame)
                                      :direction direction :ratio ratio))
                   ((typep node 'frame) node)
                   (t (make-frame-split (walk (split-first node))
                                        (walk (split-second node))
                                        :direction (split-direction node)
                                        :ratio (split-ratio node))))))
    (walk container)))

(defun container-without-frame (container frame)
  "Remove FRAME from CONTAINER and return the tree, or NIL when nothing is left.

The frame's sibling takes the split's place, so removing the last empty frame of a
group gives the group one frame again rather than an empty split.  A frame that is not
in CONTAINER leaves the tree unchanged."
  (labels ((walk (node)
             (cond ((eq node frame) nil)
                   ((typep node 'frame) node)
                   (t (let ((first (walk (split-first node)))
                            (second (walk (split-second node))))
                        (cond ((and first second)
                               (make-frame-split first second
                                                 :direction (split-direction node)
                                                 :ratio (split-ratio node)))
                              (t (or first second))))))))
    (walk container)))

(defun container-swap-frames (container one other)
  "Exchange ONE and OTHER in CONTAINER and return the tree.

The two frames trade places, so what each holds moves with it: this is a window moving
left past its neighbour rather than the two windows' contents swapping, which matters
for anything a frame remembers -- its tabs, its maximized state and the slot a launch
fills.  The splits keep their directions and ratios, so a window that changes places
across a split moves to the other side of the divider.  A frame that is not in
CONTAINER leaves the tree unchanged, because a stale frame is a caller's bug and not a
reason to lose the tree."
  (labels ((walk (node)
             (cond ((eq node one) other)
                   ((eq node other) one)
                   ((typep node 'frame) node)
                   (t (make-frame-split (walk (split-first node))
                                        (walk (split-second node))
                                        :direction (split-direction node)
                                        :ratio (split-ratio node))))))
    (if (and (member one (container-frames container) :test #'eq)
             (member other (container-frames container) :test #'eq))
        (walk container)
        container)))

(defun container-insert-frame (container frame &key target (direction :row) (ratio 1/2))
  "Put FRAME into CONTAINER beside TARGET, and return the new tree.

TARGET defaults to the last frame, so an appended frame follows the others in layout
order.  It must be a frame of CONTAINER; a target that is not there leaves the tree
unchanged, because a stale frame is a caller's bug and not a reason to lose the tree.
The new split takes DIRECTION and RATIO; TARGET keeps its place as the first child."
  (labels ((walk (node)
             (cond ((eq node target)
                    (make-frame-split node frame
                                      :direction direction :ratio ratio))
                   ((typep node 'frame) node)
                   (t (make-frame-split (walk (split-first node))
                                        (walk (split-second node))
                                        :direction (split-direction node)
                                        :ratio (split-ratio node))))))
    (if (eq container target)
        (make-frame-split container frame :direction direction :ratio ratio)
        (walk container))))
