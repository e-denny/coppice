;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; An example plugin: a command, a hook and a helper, in one file.
;;;;
;;;; Copy this file into $XDG_CONFIG_HOME/coppice/plugins/example.lisp (usually
;;;; ~/.config/coppice/plugins/) and add (load-plugin "example") to init.lisp.  A plugin
;;;; is loaded into its own package, COPPICE.PLUGIN/EXAMPLE, which already uses
;;;; COPPICE.INIT and COPPICE.CONFIG, so define-command, add-hook, advise and the section
;;;; macros are available here as they are in init.lisp.
;;;;
;;;; A rule of thumb: put the behaviour in a command or a hook rather than patching a
;;;; function, and use advice only for the functions that have no dispatch.

(defvar *greetings* 0
  "How many times this plugin has been greeted in this image.")

(define-command greet ()
  "Write a greeting to the compositor's output and count it."
  (incf *greetings*)
  (format t "coppice: hello from the example plugin (~D)~%" *greetings*))

(add-hook *startup-hook*
          (lambda (compositor)
            (declare (ignore compositor))
            (format t "coppice: the example plugin is loaded; (greet) says hello~%")
            (incf *greetings*)))

(defun workspace-names-now ()
  "The names of every group in this session, for a plugin's own use."
  (mapcar #'coppice:workspace-name (coppice:workspaces)))
