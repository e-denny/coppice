;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; An example plugin: a command, a hook, a query and a layout, in one file.
;;;;
;;;; Copy this file into $XDG_CONFIG_HOME/coppice/plugins/example.lisp (usually
;;;; ~/.config/coppice/plugins/) and add (load-plugin "example") to init.lisp.  A plugin
;;;; is loaded into its own package, COPPICE.PLUGIN/EXAMPLE, which already uses
;;;; COPPICE.INIT and COPPICE.CONFIG, so define-command, add-hook, advise and the section
;;;; macros are available here as they are in init.lisp.  The compositor's own package,
;;;; COPPICE, is not in that use list, so its functions are written with the prefix --
;;;; which is also the shortest way to see what a plugin may reach for.
;;;;
;;;; Four shapes of extension, smallest first:
;;;;
;;;;   a command  -- an ordinary function a key, the REPL or the eval channel calls
;;;;   a hook     -- a function that reacts to an event without redefining anything
;;;;   a query    -- a function that reads what the session holds
;;;;   a layout   -- a class that answers where a group's frames go
;;;;
;;;; A rule of thumb: put the behaviour in a command or a hook rather than patching a
;;;; function, and use advice only for the functions that have no dispatch.

;;; ---------------------------------------------------------------------------
;;; A command
;;; ---------------------------------------------------------------------------

(defvar *greetings* 0
  "How many times this plugin has been greeted in this image.")

(define-command greet ()
  "Write a greeting to the compositor's output and count it."
  (incf *greetings*)
  (format t "coppice: hello from the example plugin (~D)~%" *greetings*))

;;; ---------------------------------------------------------------------------
;;; A hook
;;; ---------------------------------------------------------------------------

(add-hook *startup-hook*
          (lambda (compositor)
            (declare (ignore compositor))
            (format t "coppice: the example plugin is loaded; (greet) says hello~%")
            (incf *greetings*)))

;;; ---------------------------------------------------------------------------
;;; A query
;;; ---------------------------------------------------------------------------

(defun workspace-names-now ()
  "The names of every group in this session, for a plugin's own use."
  (mapcar #'coppice:workspace-name (coppice:workspaces)))

;;; ---------------------------------------------------------------------------
;;; A layout: the geometry extension point
;;; ---------------------------------------------------------------------------

;; A layout is a class and one method.  COPPICE:LAYOUT-FRAME-RECTS is the required
;; answer -- a rectangle (X Y WIDTH HEIGHT) for each frame of the group -- and the other
;; two questions have defaults a tiling policy wants: COPPICE:LAYOUT-INSERTION says where
;; a new client's frame goes (:column), and COPPICE:LAYOUT-DISPLAY says which clients of
;; the group are shown (:frame, each frame's selected tab).  A fourth, optional,
;; COPPICE:LAYOUT-BOUNDARIES says which lines a pointer may drag; this policy divides its
;; region in two, so it offers none.
;;
;; COPPICE:DEFINE-LAYOUT registers the class under a name.  The name is a configuration's
;; :type from then on -- and a --check-config run learns it from this form, so a file that
;; defines its own policy can still be checked without being evaluated:
;;
;;     (layout :default :centred :margin 8 :gaps 8)
;;
;; COPPICE:LAYOUT-TYPES lists every name this image has, and
;; COPPICE:LAYOUT-DOCUMENTATION is the docstring below.

(defclass centred (coppice:layout) ()
  (:documentation
   "The first frame large, the rest in a row beneath it.

A deliberately small policy, to show the shape of one: it reads the group's frame list
and the layout's own spacing, does arithmetic, and says nothing about clients -- which of
a frame's tabs is shown is the frame's business, not the layout's."))

(defmethod coppice:layout-frame-rects ((layout centred) group x y width height)
  "The first frame two thirds of the region, the others sharing the strip below it."
  (multiple-value-bind (x y width height)
      (coppice:inset-rect x y width height (coppice:layout-margin layout))
    (let* ((frames (coppice:container-frames (coppice:workspace-frames group)))
           (main (first frames))
           (rest (rest frames))
           (gap (coppice:layout-gap layout))
           ;; Two thirds for the main frame; with nothing beneath it, all of the region.
           (main-height (if rest (max 1 (- height (floor height 3))) height))
           (strip-y (+ y main-height (if rest gap 0)))
           (strip-height (max 1 (- height main-height (if rest gap 0))))
           (strip (when rest (coppice:tile-sizes width (length rest) gap))))
      (coppice:pair-frames-with-rects
       frames
       (append (when main (list (list x y width main-height)))
               (loop for column in strip
                     for offset = 0 then (+ offset column gap)
                     collect (list (+ x offset) strip-y column strip-height)))))))

(coppice:define-layout :centred (options)
  "The first frame takes two thirds of the region; the rest share a row beneath it."
  (make-instance 'centred
                 :name :centred
                 :gap (getf options :gaps 0)
                 :margin (getf options :margin 0)))
