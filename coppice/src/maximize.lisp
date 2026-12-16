;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; Maximize and minimize: a frame that takes the group's area, and a window that
;;;; leaves the arrangement with a way back.
;;;;
;;;; Both are layout decisions, so they live in this model rather than in the framework.
;;;; Maximize is a frame's state: the layout gives that frame the group's whole area and
;;;; hides the others behind it, so restoring is a recomputation and never a remembered
;;;; geometry, and every tab of the frame is maximized together.  Minimize removes a
;;;; client from its group and keeps it in the group's minimized list: still mapped,
;;;; still alive, hidden, and put back where the user asks for it.
;;;;
;;;; The protocol half is two hooks and a configure.  A client's set_maximized is an
;;;; xdg_toplevel state the configure can carry, so SESSION-LOCK's sibling XDG-SHELL asks
;;;; this file through TOPLEVEL-MAXIMIZE-REQUESTED; minimize has no configure state and is
;;;; only recorded, because there is nothing a client could do with the news.  A taskbar's
;;;; set_maximized/set_minimized arrive through the foreign-toplevel hooks and do the same
;;;; thing, so a window is maximized the same way whoever asked.
;;;;
;;;; Activation is the way back from a taskbar: SHOW-AND-FOCUS-SURFACE is specialised
;;;; here, so clicking a minimized window in a bar puts it back into its group instead of
;;;; showing a node the model does not contain.

(in-package #:cl-user)

(in-package #:coppice)

;;; ---------------------------------------------------------------------------
;;; Where a client is
;;; ---------------------------------------------------------------------------

(defun window-context (window &optional (compositor *compositor*))
  "The group, region and frame WINDOW occupies, as three values, or NIL.

A client is in one frame of one group of one region per output.  Three values rather
than one object because max and min need the frame for their question and the region
for the area, and a minimized client has a group but no frame."
  (when (and window compositor)
    (dolist (output (compositor-outputs compositor))
      (dolist (region (region-leaves (first (output-regions output))))
        (dolist (group (coerce (region-groups region) 'list))
          (let ((frame (workspace-frame-of group window)))
            (when frame
              (return-from window-context (values group region frame)))))))))

(defun workspace-holding (window &optional (compositor *compositor*))
  "The group that holds WINDOW, in a frame or minimized, or NIL when none does.

The minimized list is searched too, because a minimized window is exactly the one a
taskbar activation has to find a home for."
  (when (and window compositor)
    (dolist (output (compositor-outputs compositor))
      (dolist (region (region-leaves (first (output-regions output))))
        (dolist (group (coerce (region-groups region) 'list))
          (when (or (workspace-frame-of group window)
                    (member window (workspace-minimized group) :test #'eq))
            (return-from workspace-holding group)))))))

(defun toplevel-surface (toplevel)
  "The wl_surface a toplevel draws through, or NIL when its shell is gone."
  (let ((shell (srv:xdg-toplevel-shell-surface toplevel)))
    (and shell (srv:xdg-surface-surface shell))))

;;; ---------------------------------------------------------------------------
;;; Maximize
;;; ---------------------------------------------------------------------------

(defun notify-frame-state (frame)
  "Tell every taskbar the state of each client of FRAME; returns FRAME.

A maximize is a state a bar shows as well as a layout change, and only the toplevel
knows both, so the two are updated together."
  (dolist (client (frame-stack frame))
    (let ((toplevel (window-toplevel client)))
      (when toplevel (srv:notify-foreign-toplevel-state toplevel))))
  frame)

(defun set-frame-maximized (frame maximized &optional (compositor *compositor*))
  "Maximize FRAME, or restore it with MAXIMIZED NIL, and return FRAME.

The frame's flag is the whole model change; the layout does the rest -- the area for the
frame, hidden neighbours, and the configure that tells each client its new state with
the size it occupies.  Restoring recomputes the arrangement, so a frame that was
maximized while the output was one size comes back correctly at another.  Returns FRAME."
  (unless (eq (frame-maximized-p frame) (and maximized t))
    (setf (frame-maximized-p frame) (and maximized t))
    (apply-layout compositor)
    (sync-decorations compositor)
    (notify-frame-state frame)
    (cf:request-frame compositor))
  frame)

(defun maximize-window (window &optional (compositor *compositor*))
  "Maximize WINDOW's frame, focus it, and return the frame or NIL.

The window's group must be in a region: the region is the area a maximized frame
fills, and a group that belongs to no region has no answer to give.  Returns NIL for a
window that is in no frame, which is a client that has just mapped or one that is
minimized."
  (multiple-value-bind (group region frame) (window-context window compositor)
    (when (and group region frame)
      (let ((client (frame-shown-client frame)))
        (when client (cf:focus-surface compositor client)))
      (set-frame-maximized frame t compositor))))

(defun unmaximize-window (window &optional (compositor *compositor*))
  "Restore WINDOW's frame to the layout's arrangement and return the frame or NIL."
  (multiple-value-bind (group region frame) (window-context window compositor)
    (declare (ignore region))
    (when (and group frame)
      (set-frame-maximized frame nil compositor))))

(defun toggle-maximized-window (&optional (compositor *compositor*))
  "Maximize the focused window's frame, or restore it when it is maximized.

COMPOSITOR defaults to *COMPOSITOR*.  This is the command a binding calls; it answers
NIL when the selected group has no focused client and the frame otherwise."
  (let* ((region (current-region compositor))
         (group (and region (region-selection region)))
         (window (and group (workspace-focused group))))
    (when window
      (multiple-value-bind (group region frame) (window-context window compositor)
        (declare (ignore group region))
        (when frame
          (set-frame-maximized frame (not (frame-maximized-p frame)) compositor))))))

;;; ---------------------------------------------------------------------------
;;; Minimize
;;; ---------------------------------------------------------------------------

(defun minimize-window (window &optional (compositor *compositor*))
  "Take WINDOW out of its group's arrangement, hide it, and return WINDOW or NIL.

The client stays mapped and its toplevel stays alive; what changes is that it is no
longer in a frame, so the layout gives its space back to the neighbours as a closed
window would, and it is remembered in the group's minimized list.  The keyboard goes to
the window that takes its place, exactly as a close does.  A client that is not in a
frame -- one already minimized, or one that has just mapped -- is refused with NIL."
  (multiple-value-bind (group region frame) (window-context window compositor)
    (declare (ignore region))
    (when (and group frame)
      (let ((node (cf:surface-scene-node window))
            (toplevel (window-toplevel window))
            (rect (frame-visual-rect frame compositor)))
        ;; The minimize transition keeps the node visible while it shrinks and
        ;; fades; with animation off the node goes away at once, as before.
        (unless (and rect (animate-window-minimize compositor window frame rect t))
          (when node (setf (scene:node-visible-p node) nil)))
        (workspace-remove-window group window)
        (push window (workspace-minimized group))
        (when toplevel (srv:set-toplevel-minimized toplevel))
        (let ((next (workspace-focused group)))
          (cf:focus-surface compositor (and (live-window-p next) next)))
        (apply-layout compositor)
        (sync-decorations compositor)
        (cf:request-frame compositor))
      window)))

(defun minimize-focused-window (&optional (compositor *compositor*))
  "Minimize the focused window of the selected group and return it, or NIL.

COMPOSITOR defaults to *COMPOSITOR*.  This is the command a binding calls."
  (let* ((region (current-region compositor))
         (group (and region (region-selection region)))
         (window (and group (workspace-focused group))))
    (and window (minimize-window window compositor))))

(defun ensure-group-shown (group &optional (compositor *compositor*))
  "Make GROUP the group its region is showing, and return GROUP.

A region displays one group, so a window whose group is hidden has no place to be
raised on until its group is the one selected: drawing it over the group on screen
would be two groups on one region.  The minimized way back and an activation both
arrive with such a window, which is why the switch has one answer."
  (let ((region (workspace-region group)))
    (when (and region (not (eq group (region-selection region))))
      (switch-workspace group :region region :compositor compositor)))
  group)

(defun restore-minimized-window (group window &optional (compositor *compositor*))
  "Put WINDOW back into GROUP, show it, focus it and return it.

The window joins the group the way a new one does -- the layout's insertion rule
decides where -- so restoring never resurrects a frame whose geometry no longer fits
the screen.  Returns WINDOW, or NIL when it was not in GROUP's minimized list."
  (when (member window (workspace-minimized group) :test #'eq)
    (setf (workspace-minimized group)
          (remove window (workspace-minimized group) :test #'eq))
    ;; The window comes to the person who asked for it: a group that is not the one
    ;; on its region would put the restored window back into a hidden group.
    (ensure-group-shown group compositor)
    (let ((node (cf:surface-scene-node window))
          (toplevel (window-toplevel window)))
      (when node (setf (scene:node-visible-p node) t))
      (workspace-add-window group window :focus t)
      (when toplevel (srv:clear-toplevel-minimized toplevel)))
    (cf:focus-surface compositor (and (live-window-p window) window))
    (apply-layout compositor)
    (sync-decorations compositor)
    (let ((rect (frame-visual-rect (workspace-frame-of group window) compositor)))
      (when rect
        (animate-window-minimize compositor window (workspace-frame-of group window)
                                 rect nil)))
    (cf:request-frame compositor)
    window))

(defun unminimize-window (&key window (compositor *compositor*))
  "Bring a minimized window back and focus it, or return NIL when there is none.

WINDOW, when given, is the client to restore; otherwise the most recently minimized
window of the selected group is chosen, and when that group has none, the most recently
minimized window of the compositor is restored in its own group and that group is shown.
A minimized client that has since been destroyed is dropped and the search continues.
This is the way back a binding calls; a taskbar's activation reaches the same function
through SHOW-AND-FOCUS-SURFACE."
  (let* ((region (current-region compositor))
         (selected (and region (region-selection region))))
    (cond
      (window
       (let ((group (workspace-holding window compositor)))
         (and group (restore-minimized-window group window compositor))))
      ((and selected (workspace-minimized selected))
       (restore-minimized-window selected (first (workspace-minimized selected))
                                 compositor))
      (t
       (block search
         (dolist (output (compositor-outputs compositor))
           (dolist (leaf (region-leaves (first (output-regions output))))
             (dolist (group (coerce (region-groups leaf) 'list))
               (dolist (candidate (copy-list (workspace-minimized group)))
                 (when (live-window-p candidate)
                   (return-from search
                     (restore-minimized-window group candidate compositor)))
                 (setf (workspace-minimized group)
                       (remove candidate (workspace-minimized group) :test #'eq)))))
           nil))))))

;;; ---------------------------------------------------------------------------
;;; The protocol
;;; ---------------------------------------------------------------------------

(defmethod srv:toplevel-maximize-requested ((surface cf:cf-surface)
                                            (toplevel srv:xdg-toplevel))
  "SURFACE's client asked to be maximized: maximize its frame and return true.

The client is not told directly here; the layout pass that follows configures it with
the state and the size it must occupy, which is the one configure that answers the
request.  Returns NIL when the window is not in a group with a region."
  (declare (ignore toplevel))
  (and (maximize-window surface *compositor*) t))

(defmethod srv:toplevel-maximize-ended ((surface cf:cf-surface)
                                        (toplevel srv:xdg-toplevel))
  "SURFACE's client left maximized: restore its frame and return true.

The restored size is the layout's answer; the configure that carries it and the cleared
state is the layout pass's.  Returns NIL when the window is in no frame."
  (declare (ignore toplevel))
  (and (unmaximize-window surface *compositor*) t))

(defmethod srv:toplevel-minimize-requested ((surface cf:cf-surface)
                                            (toplevel srv:xdg-toplevel))
  "SURFACE's client asked to be minimized: hide it and return true.

A client cannot un-minimize itself, so this is a one-way request; the way back is the
user's -- a binding, or a taskbar activating the window.  Returns NIL when the window
is not in a frame."
  (declare (ignore toplevel))
  (and (minimize-window surface *compositor*) t))

(defmethod srv:foreign-toplevel-maximize-requested ((toplevel srv:xdg-toplevel)
                                                    maximize-p)
  "A taskbar asked for TOPLEVEL's window to be maximized, or restored.

The same two functions a client's own request reaches, so the layout cannot tell who
asked.  Returns the frame when the state changed, NIL otherwise."
  (let ((surface (toplevel-surface toplevel)))
    (when surface
      (if maximize-p
          (maximize-window surface *compositor*)
          (unmaximize-window surface *compositor*)))))

(defmethod srv:foreign-toplevel-minimize-requested ((toplevel srv:xdg-toplevel)
                                                    minimize-p)
  "A taskbar asked for TOPLEVEL's window to be minimized, or restored.

Un-minimizing from a bar is the same path as activating the window, because a bar that
can hide a window and not bring it back is a trap.  Returns the window when the state
changed, NIL otherwise."
  (let ((surface (toplevel-surface toplevel)))
    (when surface
      (if minimize-p
          (minimize-window surface *compositor*)
          (unminimize-window :window surface :compositor *compositor*)))))

(defmethod cf:show-and-focus-surface ((compositor coppice-compositor) surface)
  "Show SURFACE's window, restoring it into its group when it was minimized.

A minimized client has no frame, so the framework's default -- make the node visible
and focus it -- would draw a window the model does not contain.  This is the seam
activation arrives through: an xdg-activation token and a taskbar's activate both end
here, so the way back is the same for both.

An activation is also a focus move that no command makes, so the group is shown first
and the model and the chrome are brought up to date afterwards: the window a bar chose
is the one the next key acts on, and a window of a group that is not on its region is
shown with its group rather than painted over the group that was on screen."
  (let ((group (workspace-holding surface compositor)))
    (if (and group (member surface (workspace-minimized group) :test #'eq))
        (let ((restored (restore-minimized-window group surface compositor)))
          (when restored (sync-focused-window compositor))
          (and restored t))
        (progn
          ;; Before the raise, not after: selecting a group lays it out and gives its
          ;; remembered window the keyboard, which would undo the activation's own
          ;; focus if it came second.  An unmapped surface is left alone, because the
          ;; framework's answer to it is NIL and nothing should move for it.
          (when (and group (srv:surface-mapped-p surface))
            (ensure-group-shown group compositor))
          (let ((shown (call-next-method)))
            (when shown
              (sync-focused-window compositor)
              (sync-decorations compositor))
            shown)))))
