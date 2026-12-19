;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The configuration file: where it comes from, what a load resets, and DEFINE-KEY.
;;;;
;;;; A configuration is Lisp loaded into the running image.  There is no schema, no
;;;; parsing and no second representation: the setters in the files they configure
;;;; change the compositor directly, and this file holds the few things that belong to
;;;; the load as a whole -- the paths a session reads, the reset before a load, and the
;;;; one macro (DEFINE-KEY) whose body must run at key-press time rather than at load.

(in-package #:cl-user)

(in-package #:rattoon)

;;; ---------------------------------------------------------------------------
;;; Where the file comes from
;;; ---------------------------------------------------------------------------

(defun default-config-file (&key (config-home (uiop:getenv "XDG_CONFIG_HOME")))
  "The configuration file to use when none is named.

CONFIG-HOME defaults to $XDG_CONFIG_HOME and falls back to ~/.config, as the XDG base
directory specification says.  Returns a pathname, whether or not it exists."
  (merge-pathnames
   "rattoon/init.lisp"
   (uiop:ensure-directory-pathname
    (or (and config-home (plusp (length config-home)) config-home)
        (merge-pathnames ".config/" (user-homedir-pathname))))))

(defparameter *system-config-file* nil
  "The system-wide configuration to fall back on, or NIL to search for one.

NIL means the search SYSTEM-CONFIG-FILE performs: the first rattoon/init.lisp under
$XDG_DATA_DIRS, then this tree's own config/init.lisp, which is what a checkout has
before anything is installed.  A packaged build may set this to the file it installed.")

(defun system-config-file (&key (data-dirs (uiop:getenv "XDG_DATA_DIRS")))
  "The system-wide default configuration, or NIL when the tree has none.

DATA-DIRS defaults to $XDG_DATA_DIRS, and to the specification's default when that is
unset.  A directory that has rattoon/init.lisp wins in order; with none, the file shipped
in this checkout answers, so a session started from the source tree has the same starting
point an installed one would."
  (or *system-config-file*
      (loop for directory in (uiop:split-string (or data-dirs "/usr/local/share:/usr/share")
                                                :separator ":")
            for path = (and (plusp (length directory))
                            (merge-pathnames "rattoon/init.lisp"
                                             (uiop:ensure-directory-pathname directory)))
            when (and path (probe-file path))
              return path)
      (ignore-errors (asdf:system-relative-pathname "rattoon" "config/init.lisp"))))

(defun config-file-for-start (&key (config-home (uiop:getenv "XDG_CONFIG_HOME")))
  "The file a session with no --config reads: the user's, else the system one.

Returns NIL only when neither exists -- a tree with no home configuration and no shipped
default -- which means the built-in defaults.  This is the difference between the
*bare* built-in behaviour and the *typical* configuration rattoon ships: a fresh user gets
keybindings, layouts, a decoration and an idle policy without writing a file first."
  (let ((user (default-config-file :config-home config-home)))
    (or (and (probe-file user) user)
        (let ((system (system-config-file)))
          (and system (probe-file system) system)))))

;;; ---------------------------------------------------------------------------
;;; Starting a load
;;; ---------------------------------------------------------------------------

(defun begin-configuration (compositor)
  "Put COMPOSITOR back to the state a fresh configuration file starts from.

A reload evaluates a file into the session that is already running, so what the previous
file installed has to go first: the keys it bound, its window and layer rules, its
templates for screens and regions, and the session settings a file sets.  What is not
reset is structure: an output keeps its region tree and its clients until a file installs
a new tree, which is what makes a reload that edits one binding leave every window where
it was.

The reset is not a validation pass.  A file that fails part-way leaves the state it had
already changed, because loading code is applying it; the caller reports the condition
and the session keeps running."
  (dolist (pair (compositor-config-bindings compositor))
    (cf:remove-keybinding compositor (car pair) :modifiers (cdr pair)))
  (setf (compositor-config-bindings compositor) nil
        (compositor-rules compositor) nil
        (compositor-layer-rules compositor) nil
        (compositor-decoration compositor) +plain-decoration+
        (compositor-client-side-decorations compositor) nil
        (compositor-animation-settings compositor) nil
        (compositor-gaps compositor) 0
        (compositor-margin compositor) 0
        (compositor-environment compositor) nil
        (compositor-drag-modifier compositor) input:+modifier-mod4+
        (compositor-cursor-size compositor) +cursor-size+
        (compositor-cursor-theme compositor) nil
        (compositor-lock-command compositor) nil
        (compositor-xwayland-enabled compositor) nil
        (compositor-xwayland-command compositor) nil
        (compositor-configured-outputs compositor) nil
        (compositor-region-definitions compositor) nil
        (compositor-region-splits compositor) nil
        (compositor-group-layout-specs compositor) nil
        (compositor-default-layout-spec compositor) nil
        (compositor-workspace-layout-specs compositor) nil)
  (cancel-all-animations compositor)
  (clear-custom-curves)
  (cf.render:clear-custom-effects)
  (setf (compositor-transition-groups compositor) nil
        (compositor-scratchpad-dim compositor) nil
        (compositor-dialog-shades compositor) nil)
  (clrhash *defined-regions*)
  (cf:set-idle-policy compositor :timeout nil :blank nil)
  (cf:set-pointer-settings compositor nil)
  (set-focus-follows-mouse compositor nil)
  (dolist (group (compositor-groups compositor))
    (setf (workspace-layout group)
          (layout-from-spec (list :type :master) :compositor compositor)))
  (answer-decoration-modes compositor)
  (sync-decorations compositor)
  (refresh-cursor compositor)
  (refresh-layer-layout compositor)
  (sync-usable-area compositor)
  (apply-layout compositor)
  compositor)

;;; ---------------------------------------------------------------------------
;;; Keys
;;; ---------------------------------------------------------------------------

(defun define-key-binding (spec function source)
  "Record FUNCTION as the action for the key SPEC; SOURCE is the written form.

This is what DEFINE-KEY expands to.  The binding goes into the compositor's key table
now, and the pair is remembered so the next load can remove exactly what this one added."
  (let* ((compositor (config-compositor))
         (action (first source))
         (description
           (cond
             ((and (consp action) (symbolp (first action)))
              (string-downcase (symbol-name (first action))))
             ((symbolp action) (string-downcase (symbol-name action)))
             (t nil))))
    (multiple-value-bind (modifiers key) (parse-key-spec spec)
      (cf:add-keybinding compositor key function
                         :modifiers modifiers
                         :description (or description spec))
      (setf (compositor-config-bindings compositor)
            (cons (cons key modifiers)
                  (remove-if (lambda (pair)
                               (and (string-equal key (car pair))
                                    (= modifiers (cdr pair))))
                             (compositor-config-bindings compositor))))
      key)))

(defmacro define-key (spec &body body)
  "Bind the key SPEC to BODY, which runs when the key is pressed.

    (define-key \"Super+Return\" (launch \"kitty\"))
    (define-key \"Super+q\" (close-window))

BODY is Lisp, evaluated at key-press time in the package the file is loaded into.  A
later DEFINE-KEY for the same key replaces this one."
  `(define-key-binding ,spec (lambda () ,@body) ',body))
