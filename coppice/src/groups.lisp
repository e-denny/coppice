;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The groups of a region, and the policy that divides one: filing a window into
;;;; another group, making and deleting a group, and choosing the layout.
;;;;
;;;; A region's groups are its workspaces when it is :DESKTOPS and its tags when it is
;;;; :TAGS, and these commands do not need to know which: ASSIGN-CLIENT already reads
;;;; the grouping, so "move this window to group 3" takes the window out of its old
;;;; group in the first case and adds the third tag in the second.  That is why a
;;;; configuration writes one pair of keys and gets the meaning its region declares.

(in-package #:cl-user)

(in-package #:coppice)

;;; ---------------------------------------------------------------------------
;;; Moving a window between groups
;;; ---------------------------------------------------------------------------

(defun move-window-to-workspace (target &key (follow t) (compositor *compositor*))
  "Move the focused window to the group TARGET and return it, or NIL.

TARGET is what SWITCH-WORKSPACE takes: a group, a name, an index, or :NEXT or
:PREVIOUS.  FOLLOW defaults to true, so the screen shows the group the window went to;
in a :TAGS region that also means the window now answers to the new tag as well as the
ones it had.  A FOLLOW of NIL leaves the screen on the group the key was pressed in and
gives the keyboard back to that group's window, which is the 'file this one away'
half of a pair of keys.  A window in no frame -- minimized, or the scratchpad -- has
nothing to file and answers NIL."
  (let* ((region (current-region compositor))
         (client (focused-window compositor))
         (group (and region (region-target-group region target)))
         (old (and region (region-selection region))))
    (when (and region client group (not (eq group old)))
      (assign-client :client client :region region :group group
                     :focus follow :compositor compositor)
      (unless follow
        (select-group region old compositor))
      client)))

;;; ---------------------------------------------------------------------------
;;; Making and deleting a group
;;; ---------------------------------------------------------------------------

(defun create-workspace (&key name (select t) (compositor *compositor*))
  "Add a group to the focused region and return it.

NAME defaults to the smallest number no group has, and must not be a name the region
already uses -- a second group called the same thing would make every binding that
names it mean two places, so it is an error rather than a duplicate.  SELECT defaults
to true, because a key that makes a group and leaves the screen where it was looks like
nothing happened; a file that makes one ahead of a launch passes :SELECT NIL.  The
region keeps its order, so a numbered name takes the place its number belongs in.  Works
the same for a tag set, where the new group is one more tag.  Returns the WORKSPACE."
  (let* ((region (current-region compositor))
         (group (and region
                     (if (and name (region-group region (string name)))
                         (error "the region already has a group named ~S" name)
                         (region-add-group region :name name)))))
    (when group
      (when select
        (select-group region group compositor))
      (when (compositor-state-file compositor)
        (ignore-errors (save-state compositor))))
    group))

(defun delete-workspace (&key workspace (compositor *compositor*))
  "Remove the empty group WORKSPACE from the focused region and return it, or NIL.

WORKSPACE defaults to the group being shown and may be a group, a name or an index.  A
group that still holds clients is refused, and so is a region's last group, because
windows deleted along with a group would be a worse answer than a refused key; the
caller that means it moves the windows first.  When the deleted group was the one shown,
the group before it takes the screen and the keyboard; deleting a group that was not
shown leaves the screen alone."
  (let* ((region (current-region compositor))
         (group (if workspace
                    (if (typep workspace 'workspace)
                        workspace
                        (region-target-group region workspace))
                    (and region (region-selection region))))
         (shown (and region group (eq group (region-selection region))))
         (removed (and region group (region-remove-group region group))))
    (when removed
      ;; The group's frames leave the region's set, so nothing will hide their chrome
      ;; for us; an empty frame still has a background and a border drawn.
      (dolist (frame (append (container-frames (workspace-frames removed))
                             (workspace-floating-frames removed)))
        (hide-frame-decoration frame))
      (when shown
        (let ((now (region-selection region)))
          (show-workspace now t)
          (apply-layout compositor)
          (let ((focus (or (workspace-focused now)
                           (first (remove nil (workspace-shown-windows now))))))
            (cf:focus-surface compositor (and (live-window-p focus) focus))))
        (when (compositor-state-file compositor)
          (ignore-errors (save-state compositor)))))
    removed))

;;; ---------------------------------------------------------------------------
;;; Choosing the layout
;;; ---------------------------------------------------------------------------

(defun set-layout (type &key group (compositor *compositor*))
  "Give GROUP the layout policy named TYPE and return the new layout.

GROUP defaults to the group shown in the focused region.  TYPE is a name the registry
has, so the built-in :MASTER, :DWINDLE, :MONOCLE, :SCROLLING, :FLOATING and :STACKING
and any policy a file defined with DEFINE-LAYOUT are all the same call.  The gaps and
the margin in force are kept, because they are the screen's spacing rather than the
policy's; the new policy's own options start at their defaults.  The group is laid out
again, so the change is visible at once.  Signals an error naming the registered
policies when TYPE is not one of them."
  (let* ((group (or (group-designator group compositor)
                    (current-workspace compositor)))
         (current (and group (workspace-effective-layout group)))
         (layout (and group
                      (make-layout type
                                   (list :gaps (or (and current (layout-gap current)) 0)
                                         :margin (or (and current (layout-margin current))
                                                     0))))))
    (when layout
      (setf (workspace-layout group) layout)
      (apply-layout compositor))
    layout))

(defun cycle-layout (&key group (compositor *compositor*))
  "Give GROUP the next layout policy in the registry and return the new layout.

GROUP defaults to the group shown in the focused region.  The order is LAYOUT-TYPES's
own and wraps, so repeated presses visit every policy once.  Two registry names that
build the same policy -- :MASTER and :MASTER-STACK are one -- count as one step, so a
press always changes the geometry.  Gaps and margin are kept, as SET-LAYOUT keeps them."
  (let* ((group (or (group-designator group compositor)
                    (current-workspace compositor)))
         (current (and group (workspace-effective-layout group)))
         (name (and current (layout-name current)))
         (types (layout-types))
         (next (and group
                    (loop for offset from 1 to (length types)
                          for type = (nth (mod (+ (or (position name types) -1)
                                                  offset)
                                               (length types))
                                          types)
                          ;; Two registry names can build one policy -- :MASTER and
                          ;; :MASTER-STACK are the same layout -- and a press that changed
                          ;; nothing on screen would look like a broken key.
                          unless (eq (layout-name (make-layout type)) name)
                            return type))))
    (and next (set-layout next :group group :compositor compositor))))
