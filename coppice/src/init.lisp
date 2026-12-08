;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; init.lisp: the configuration file is Lisp, and this is the file that says so.
;;;;
;;;; D141 decided that a configuration language with the syntax of code and the power of
;;;; neither is the worst of both.  So the file is read and *evaluated* in COPPICE-USER:
;;;; defun, defmethod, setf, when, dolist and a call to a function the file just defined
;;;; all work the way they do in init.el.  What the declarative sections become is the
;;;; interesting part: (region ...), (split ...), (bind ...) and the rest are macros --
;;;; defined in COPPICE.CONFIG, because that is where the names live -- that record the form
;;;; they were written as, and the recorded forms then go through the same checker and the
;;;; same atomic application the data dialect used.  The dialect did not go away; it became
;;;; sugar.
;;;;
;;;; That gives two ways to write any section, and the computed one matters:
;;;;
;;;;   (region main :groups ("1" "2" "3"))                            ; recorded as written
;;;;   (record-section (list 'region (panel-name) :groups (groups)))   ; computed
;;;;
;;;; The first must not evaluate MAIN, because a bare name is a name and every document
;;;; says so; the second exists for the times a name or a count is computed.  Both end up
;;;; as one form in one list, so the checker sees exactly what a data file would have given
;;;; it -- and a file that mixes them, wraps sections in a (when ...), or builds one with a
;;;; helper function is ordinally Lisp.
;;;;
;;;; Three other things live here because they are the same idea from other directions:
;;;;
;;;;   * HOOKS.  An event -- startup, a reload, a mapped window, a closed one, a group
;;;;     switch, a focus change -- has a list of functions, and ADD-HOOK/REMOVE-HOOK/
;;;;     RUN-HOOKS are how a file reacts without replacing the code that handled it.
;;;;   * ADVICE.  ADVISE wraps a named function with :before, :after or :around code, so a
;;;;     plain command can be adjusted without being copied.  A documented generic is
;;;;     still better served by a method; advice is for the functions.
;;;;   * PLUGINS.  LOAD-PLUGIN reads a file into its own package under
;;;;     $XDG_CONFIG_HOME/coppice/plugins/, which is a file and a contract rather than a
;;;;     package manager.
;;;;
;;;; --check-config still reads the file as data with the safe reader and checks it
;;;; without evaluating anything (D139): a clean check means the file is well formed, not
;;;; that it runs.  A config error at startup is reported with its file and the session
;;;; keeps the previous configuration or the defaults; --debug-config lets the condition
;;;; through so a terminal drops into the debugger at the failing form.

(in-package #:cl-user)

(in-package #:coppice.init)

;;; ---------------------------------------------------------------------------
;;; The package a configuration is evaluated in
;;; ---------------------------------------------------------------------------
;;
;; COPPICE-USER uses COPPICE.CONFIG, so every section name is a macro there, and imports
;; the hooks and advice.  It is made once and kept: redefinition is the point of an
;; image-based configuration, so a reload evaluates into the same package and the previous
;; load's functions stay until the new ones replace them.

(defpackage #:coppice-user
  (:use #:cl #:coppice.config)
  (:import-from #:coppice
                ;; The group commands and the lookup a file's own command bodies call: a
                ;; command defined in a file is ordinary code, compiled in this package.
                #:workspace-named #:switch-workspace #:move-window-to-workspace)
  (:import-from #:coppice.init
                #:record-section
                #:add-hook #:remove-hook #:run-hooks
                #:advise #:unadvise #:advised-p
                #:load-plugin #:*plugin-path*
                #:*startup-hook* #:*config-reloaded-hook*
                #:*window-mapped-hook* #:*window-closed-hook*
                #:*workspace-switched-hook* #:*focus-changed-hook*)
  (:documentation
   "The package a configuration file is read and evaluated in.

Sections come from COPPICE.CONFIG; hooks, advice and plugins from COPPICE.INIT.  A file
that needs the compositor's commands writes its own IMPORT-FROM, or calls them with the
package prefix; a function it defines stays here, where the next load can call it."))

(defvar *config-file* nil
  "The file being loaded, or NIL.  What an error message and a plugin's path use.")

(defvar *active-config-context* nil
  "The context the configuration in force installed its hooks and advice under, or NIL.

A fresh (list :config N) per load, so a reload can remove exactly the previous file's
hooks even though its functions are new objects.")
(defvar *sections* '()
  "The section forms a load has recorded so far, newest first; reversed when it ends.")

(defvar *debug-config* nil
  "When true, a configuration error is not turned into a report: it is signalled.

Set by --debug-config.  A session started with it either comes up configured or drops a
terminal into the debugger at the failing form, which is what a person debugging their own
file wants and exactly what a session manager must not have.")

;;; ---------------------------------------------------------------------------
;;; Recording a section
;;; ---------------------------------------------------------------------------

(defun record-section (form)
  "Record FORM as a configuration section and return FORM.

This is what every section macro expands to, and the escape hatch for a section whose
parts are computed: (record-section (list 'region name :groups groups)).  A recorded form
is never evaluated again; the checker reads it exactly as it would read the same line from
a data file."
  (push form *sections*)
  form)

;;; ---------------------------------------------------------------------------
;;; Hooks
;;; ---------------------------------------------------------------------------

(defvar *startup-hook* nil
  "Functions called once a session has started and its configuration is applied.

Each function is called with the compositor.")
(defvar *config-reloaded-hook* nil
  "Functions called after a configuration has been re-evaluated and applied.

Each function is called with the compositor and the new CONFIG.")
(defvar *window-mapped-hook* nil
  "Functions called when a window has been placed and is on screen.

Each function is called with the new surface and the compositor.")
(defvar *window-closed-hook* nil
  "Functions called when a window leaves its group: closed, or moved elsewhere.

Each function is called with the surface, as the group is about to forget it.")
(defvar *workspace-switched-hook* nil
  "Functions called when a region shows a different group.

Each function is called with the new group and the compositor.")
(defvar *focus-changed-hook* nil
  "Functions called when the keyboard moves to another window.

Each function is called with the newly focused surface (or NIL) and the compositor.")

(defparameter +hook-variables+
  '(*startup-hook* *config-reloaded-hook* *window-mapped-hook*
    *window-closed-hook* *workspace-switched-hook* *focus-changed-hook*)
  "Every hook variable, so a hook value can be traced back to its variable.")

(defun hook-variable (hook)
  "HOOK as the symbol whose value holds the list: a symbol or a variable's value.

Taking either is what makes both spellings work: (add-hook '*window-mapped-hook* ...) with
a symbol, and (add-hook *window-mapped-hook* ...) with its value.  Both are obvious, so
both are accepted."
  (cond
    ((and (symbolp hook) (member hook +hook-variables+ :test #'eq)) hook)
    ((listp hook)
     (or (find-if (lambda (symbol)
                    (and (boundp symbol)
                         (or (eq (symbol-value symbol) hook)
                             (equal (symbol-value symbol) hook))))
                  +hook-variables+)
         (error "~S is not a value of a coppice hook" hook)))
    (t (error "~S is not a coppice hook" hook))))

(defvar *extension-context* :core
  "Who is installing a hook or advice: :CORE, a (:CONFIG . N) generation, or a plugin package.

LOAD-PLUGIN binds it to the plugin's package and LOAD-CONFIG to a fresh generation, so an
unload and a reload can remove exactly what their source installed.  :CORE is the
compositor's own wiring, which is never unloaded.")

(defvar *hook-contexts* (make-hash-table :test #'eq)
  "Per hook variable, an alist from function to the context that added it.")

(defun add-hook (hook function &key append)
  "Add FUNCTION to HOOK, at the front, or at the end when APPEND is true.

Adding a function that is already there moves it rather than duplicating it: two copies of
one hook run twice, which is the kind of bug a configuration should not be able to express,
and a reload repeats every ADD-HOOK it wrote.  Returns HOOK-VARIABLE's new value."
  (let* ((variable (hook-variable hook))
         (functions (remove function (symbol-value variable) :test #'eq)))
    (setf (symbol-value variable)
          (if append (append functions (list function)) (cons function functions)))
    ;; Who put it there is what an unload removes; a function that moves keeps the
    ;; context of the call that last added it.
    (setf (gethash variable *hook-contexts*)
          (acons function *extension-context*
                 (remove function (gethash variable *hook-contexts*)
                         :key #'car :test #'eq)))))

(defun remove-hook (hook function)
  "Remove FUNCTION from HOOK; returns the hook's remaining functions.

Removing something that is not there is silent: a reload evaluates the same ADD-HOOK and
must not need to know what the previous load added."
  (let* ((variable (hook-variable hook))
         (functions (remove function (symbol-value variable) :test #'eq)))
    (setf (symbol-value variable) functions
          (gethash variable *hook-contexts*)
          (remove function (gethash variable *hook-contexts*)
                  :key #'car :test #'eq))))

(defun run-hooks (hook &rest arguments)
  "Call every function in HOOK with ARGUMENTS, in order; return how many ran.

A hook function that signals does not stop the others: a mistake in one of a
configuration's reactions must not take the session's other reactions with it, so each is
called inside a handler that logs and continues.  The count is what a test reads."
  (let ((variable (hook-variable hook))
        (count 0))
    (dolist (function (symbol-value variable))
      (handler-case
          (progn (apply function arguments) (incf count))
        (error (condition)
          (wayland.server:log-message
           :error "coppice: a hook function ~A signalled: ~A" function condition))))
    count))

;;; ---------------------------------------------------------------------------
;;; Advice
;;; ---------------------------------------------------------------------------
;;
;; Advice is a table consulted by *one* dispatcher per symbol, not a chain of wrappers.
;; The difference is a reload: a chain would nest one wrapper per load, and a table is just
;; rewritten.  One piece of advice per position, which is the useful contract -- "advise
;; the function's argument check" means one piece, not two.

(defvar *advice* (make-hash-table :test #'eq)
  "The advice per advised symbol: a list of (POSITION CONTEXT . FUNCTION).

CONTEXT is what *EXTENSION-CONTEXT* was when the piece was installed, which is what an
unload removes.  One piece per position is still the contract: a later ADVISE replaces the
earlier one, whatever its context, and the displaced core piece is put back by
REINSTALL-CORE-ADVICE when the replacing context goes away.")

(defvar *core-advice* nil
  "The compositor's own advice as (SYMBOL POSITION FUNCTION) triples.

Kept so that a plugin or a configuration that advises one of those positions can be
unloaded without leaving the event wiring unwrapped: the core advice is the fallback.")

(defvar *displaced-advice* (make-hash-table :test #'equal)
  "A core piece of advice that another context's ADVISE replaced, by (SYMBOL . POSITION).

When the replacing context is unloaded, its piece goes and this one comes back, so a
configuration that advises a position the event wiring also uses does not unwire the hook
for the rest of the session.")

(defvar *advised-originals* (make-hash-table :test #'eq)
  "The function each advised symbol had when its dispatcher was installed.")

(defun advised-p (symbol)
  "Whether SYMBOL currently carries advice."
  (and (gethash symbol *advice*) t))

(defun advice-entries (symbol)
  "SYMBOL's advice, :before and :around first, in a stable order."
  (sort (copy-list (gethash symbol *advice*)) #'string<
        :key (lambda (entry) (symbol-name (car entry)))))

(defun make-advice-dispatcher (symbol)
  "The function installed in SYMBOL's place: the original, wrapped by its advice."
  (lambda (&rest arguments)
    (let* ((entries (advice-entries symbol))
           (original (gethash symbol *advised-originals*))
           (before (remove-if-not (lambda (entry) (eq (car entry) :before)) entries))
           (after (remove-if-not (lambda (entry) (eq (car entry) :after)) entries))
           (around (find :around entries :key #'car)))
      (dolist (entry before) (apply (cddr entry) arguments))
      (let ((values (if around
                        (multiple-value-list (apply (cddr around) original arguments))
                        (multiple-value-list (apply original arguments)))))
        (dolist (entry after) (apply (cddr entry) arguments))
        (values-list values)))))

(defun advise (symbol position function)
  "Wrap SYMBOL's function with FUNCTION at POSITION (:before, :after or :around).

A :BEFORE or :AFTER function is called with the same arguments as the original, before or
after it; its values are ignored, which is why that is the right position for a change that
is not an answer.  An :AROUND function is called with the original function first, so it
may call it, not call it, or call it twice.  One piece of advice per position: advising the
same position again replaces what was there, which is what a reload of the same file means.
Returns SYMBOL.

Advising a symbol that names no function is refused rather than recorded: the advice would
never run, and a silent no-op is the worst way to find that out."
  (unless (and (fboundp symbol) (symbol-function symbol))
    (error "ADVISE: ~S names no function" symbol))
  (unless (member position '(:before :after :around))
    (error "ADVISE: ~S is not :BEFORE, :AFTER or :AROUND" position))
  (unless (gethash symbol *advice*)
    (let ((doc (documentation symbol 'function)))
      (setf (gethash symbol *advised-originals*) (symbol-function symbol))
      (setf (symbol-function symbol) (make-advice-dispatcher symbol))
      ;; SBCL keeps a function's documentation with the name, and installing a dispatcher
      ;; through SYMBOL-FUNCTION discards it -- so an advised command would answer NIL to
      ;; (DOCUMENTATION 'SWITCH-WORKSPACE 'FUNCTION) at the REPL, which is the one place a
      ;; person asks.  Put it back; UNADVISE restores a function that still carries it.
      (when doc (setf (documentation symbol 'function) doc))))
  (let ((previous (find position (gethash symbol *advice*) :key #'car)))
    (when (and previous
               (eq (second previous) :core)
               (not (eq *extension-context* :core)))
      (setf (gethash (cons symbol position) *displaced-advice*) previous)))
  (setf (gethash symbol *advice*)
        (acons position (cons *extension-context* function)
               (remove position (gethash symbol *advice*) :key #'car)))
  symbol)

(defun reinstall-core-advice ()
  "Re-install the compositor's own advice, so a displaced position is wrapped again.

Called after an unload or a configuration reload has removed its advice: a file that
advised the same position as the event wiring takes precedence while it is loaded, and the
wiring comes back when it is not.  Returns how many pieces were installed."
  (let ((*extension-context* :core)
        (count 0))
    (dolist (triple *core-advice*)
      (destructuring-bind (symbol position function) triple
        (advise symbol position function)
        (incf count)))
    count))

(defun unadvise-context (context)
  "Remove every piece of advice CONTEXT installed; returns how many went.

A position whose piece replaced a core one gets the core piece back, so unloading a
plugin or reloading a file cannot unwrap the event wiring; a symbol whose advice is all
gone gets its original function back."
  (let ((removed 0))
    (dolist (symbol (loop for symbol being the hash-keys of *advice* collect symbol))
      (let ((entries (gethash symbol *advice*))
            (kept '()))
        (dolist (entry entries)
          (if (eq (second entry) context)
              (progn
                (incf removed)
                (let ((displaced (gethash (cons symbol (car entry)) *displaced-advice*)))
                  (when displaced
                    (push displaced kept)
                    (remhash (cons symbol (car entry)) *displaced-advice*))))
              (push entry kept)))
        (setf kept (nreverse kept))
        (cond
          ((and entries (null kept))
           (let ((original (gethash symbol *advised-originals*)))
             (when original (setf (symbol-function symbol) original))
             (remhash symbol *advised-originals*)
             (remhash symbol *advice*)))
          ((plusp (- (length entries) (length kept)))
           (setf (gethash symbol *advice*) kept)))))
    removed))

(defun remove-hooks-with-context (context)
  "Remove every hook function CONTEXT added from every hook; returns how many went."
  (let ((removed 0))
    (dolist (variable +hook-variables+)
      (let ((owners (gethash variable *hook-contexts*)))
        (dolist (function (copy-list (symbol-value variable)))
          (when (eq (cdr (assoc function owners :test #'eq)) context)
            (setf (symbol-value variable)
                  (remove function (symbol-value variable) :test #'eq)
                  owners (remove function owners :key #'car :test #'eq))
            (incf removed)))
        (setf (gethash variable *hook-contexts*) owners)))
    removed))

(defun clear-extension (context)
  "Remove the hooks, advice and (for a plugin) commands CONTEXT installed.

A configuration's generations are lists, not packages, so its commands stay: a definition
the new file no longer contains staying is D140's asymmetry.  A plugin's commands are
removed with it, because the function they name is going away with the package.  Returns
how many things were removed."
  (let ((removed (+ (remove-hooks-with-context context)
                    (unadvise-context context))))
    (when (typep context 'package)
      (let ((before (length coppice::*user-commands*)))
        (setf coppice::*user-commands*
              (remove-if (lambda (entry)
                           (let ((function (getf (rest entry) :function)))
                             (and (symbolp function)
                                  (eq (symbol-package function) context))))
                         coppice::*user-commands*))
        (incf removed (- before (length coppice::*user-commands*)))))
    removed))

(defun unadvise (symbol)
  "Remove every piece of advice from SYMBOL and give its original function back.
Returns SYMBOL; a symbol with no advice is left alone."
  (let ((original (gethash symbol *advised-originals*)))
    (when original
      (setf (symbol-function symbol) original)
      (remhash symbol *advised-originals*)
      (remhash symbol *advice*)))
  symbol)

;;; ---------------------------------------------------------------------------
;;; Plugins
;;; ---------------------------------------------------------------------------

(defvar *plugin-path* nil
  "The directory LOAD-PLUGIN reads from, or NIL for XDG-CONFIG-HOME/coppice/plugins.")

(defun plugin-package-name (name)
  "The name of the package a plugin called NAME is loaded into, as a string."
  (format nil "COPPICE.PLUGIN/~A" (string-upcase (string name))))

(defun plugin-package (name)
  "The package a plugin called NAME is loaded into, made if it does not exist."
  (let ((package-name (plugin-package-name name)))
    (or (find-package package-name)
        (make-package package-name :use '(:cl :coppice.config :coppice.init)))))

(defun load-plugin (name)
  "Load the plugin NAME from the plugin path into its own package; return its pathname.

NAME is a symbol or string stem: (load-plugin \"which-key\") reads
$XDG_CONFIG_HOME/coppice/plugins/which-key.lisp into COPPICE.PLUGIN/WHICH-KEY, where the
plugin may define anything and add hooks.  A plugin is a file and a package; there is no
package manager, and a plugin that needs another loads it or offers an ASDF system in the
same directory.  Signals an error for a plugin that does not exist, because a typo in a
name should be heard about when the session starts rather than at the first key press."
  (let* ((directory (or *plugin-path*
                        (merge-pathnames "coppice/plugins/"
                                         (uiop:ensure-directory-pathname
                                          (or (let ((config-home (uiop:getenv "XDG_CONFIG_HOME")))
                                                (and config-home (plusp (length config-home))
                                                     config-home))
                                              (merge-pathnames
                                               ".config/" (user-homedir-pathname)))))))
         (path (merge-pathnames (make-pathname :name (string name) :type "lisp")
                                (pathname directory))))
    (unless (probe-file path)
      (error "LOAD-PLUGIN: ~S does not exist" (namestring path)))
    (let* ((package (plugin-package name))
           (*package* package)
           (*extension-context* package)
           (*config-file* path)
           (*read-eval* nil)
           (*compile-verbose* nil)
           (*load-verbose* nil))
      (load path :verbose nil :print nil))
    path))

(defun plugin-unload (name)
  "Unload the plugin NAME: its hooks, advice, commands and package; returns true.

Everything the compositor consults by name goes: the functions it put in hooks, the
positions it advised, the commands it registered and the package itself.  Definitions it
made that nobody registered stay in the image -- deleting a package cannot undo a defclass
or a defun, and a layout it registered stays in the registry -- which is the same asymmetry
a reload has (D140).  Signals an error for a plugin that is not loaded."
  (let ((package (find-package (plugin-package-name name))))
    (unless package
      (error "PLUGIN-UNLOAD: plugin ~S is not loaded" name))
    (clear-extension package)
    (delete-package package)
    t))

;;; ---------------------------------------------------------------------------
;;; Evaluation
;;; ---------------------------------------------------------------------------

(defun eval-config-file (path)
  "Read PATH and evaluate its forms in COPPICE-USER; return the recorded section forms.

Each top-level form is read and evaluated in order, so a form may use what the forms before
it defined.  The file is read with the ordinary readtable -- a configuration is code, and
#' and the rest are code's -- but with *READ-EVAL* NIL, because reading a value at read time
is a habit no configuration needs.

Returns two values: the sections, in file order, and the file's namestring.  A condition
while reading or evaluating is signalled to the caller untouched: LOAD-CONFIG decides
whether to report it or let it through."
  (let ((*package* (find-package :coppice-user))
        (*sections* '())
        (*config-file* path)
        (*read-eval* nil)
        (*compile-verbose* nil)
        (*load-verbose* nil))
    (with-open-file (stream path :direction :input)
      (loop for form = (read stream nil :eof)
            until (eq form :eof)
            do (eval form)))
    (values (reverse *sections*) (namestring (pathname path)))))

(defun load-config (path &key known-workspaces)
  "Evaluate the configuration at PATH and return the CONFIG its sections describe.

PATH is a pathname or a string.  The file is evaluated in COPPICE-USER; every section it
recorded -- by sugar or by RECORD-SECTION -- is then checked by the same
CHECK-CONFIG-FORMS the data dialect used, so an evaluated file and a data file meet the
same schema and the same referential checks before anything is applied.

A condition while reading or evaluating is reported as a CONFIG-ERROR naming the file --
unless *DEBUG-CONFIG* is true, in which case it is signalled as it is so a terminal drops
into the debugger at the failing form.  Nothing is applied here; APPLY-CONFIG is the step
that does."
  (let ((*extension-context* (list :config (gensym "CONFIG-"))))
    (handler-case
        (multiple-value-bind (forms file) (eval-config-file path)
          (let ((config (check-config-forms forms nil file
                                            :known-workspaces known-workspaces)))
            ;; The file is good: the previous load's hooks and advice go, so a reload
            ;; that repeats an ADD-HOOK has one copy of it, not one per load.
            (when *active-config-context*
              (clear-extension *active-config-context*))
            (setf *active-config-context* *extension-context*)
            config))
      (config-error (condition) (error condition))
      (error (condition)
        ;; A file that did not load leaves its hooks behind otherwise; its definitions
        ;; and advice stay, because code applies as it is evaluated (D183).
        (ignore-errors (clear-extension *extension-context*))
        (if *debug-config*
            (error condition)
            (error 'config-error
                   :detail (format nil "~A while evaluating the configuration"
                                   (type-of condition))
                   :file (namestring (pathname path))
                   :form (format nil "~A" condition)))))))

;;; ---------------------------------------------------------------------------
;;; Wiring the hooks to the events
;;; ---------------------------------------------------------------------------
;;
;; A hook needs a place to be called, and that place is a function the tree already calls
;; once per event.  Those places are wired with ADVISE here rather than with a call in each
;; of them, for the same reason a user advises: the event's handler stays the code that
;; knows the event, and the hook is added beside it.  CF:ON-NEW-TOPLEVEL is the generic coppice
;; already specializes, CF:FOCUS-SURFACE is the one function that moves the keyboard,
;; SWITCH-WORKSPACE is the one command that changes a group, and WORKSPACE-REMOVE-WINDOW is
;; the one place a group forgets a window.

(defun install-event-advice ()
  "Advise the four event points the hooks listen on, once.

The triples are kept on *CORE-ADVICE* so that a configuration or plugin which advises the
same position can be unloaded without leaving the event wiring unwrapped."
  (setf *core-advice*
        (list (list 'cf:on-new-toplevel :after
                    (lambda (compositor surface)
                      (run-hooks *window-mapped-hook* surface compositor)))
              (list 'cf:focus-surface :after
                    (lambda (compositor surface)
                      (run-hooks *focus-changed-hook* surface compositor)))
              (list 'coppice:switch-workspace :around
                    (lambda (original &rest arguments)
                      (let ((group (apply original arguments)))
                        (run-hooks *workspace-switched-hook* group
                                   (and (boundp 'coppice:*compositor*)
                                        coppice:*compositor*))
                        group)))
              (list 'coppice::workspace-remove-window :before
                    (lambda (workspace window)
                      (declare (ignore workspace))
                      (run-hooks *window-closed-hook* window)))
              ;; An overview's pictures are snapshots of windows, so one of a window that
              ;; has left its group would say the group still holds it; rebuilding is how
              ;; the overview follows a close rather than going away with the window.
              (list 'coppice::workspace-remove-window :after
                    (lambda (workspace window)
                      (declare (ignore workspace window))
                      (coppice:overview-refresh)))
              ;; A fullscreen window changes what a smart-hide bar should do and how
              ;; much space it may reserve; one arrangement keeps the two answers
              ;; together.
              (list 'wayland.server:toplevel-fullscreen-requested :after
                    (lambda (surface toplevel output)
                      (declare (ignore surface toplevel output))
                      (coppice:refresh-layer-layout)))
              (list 'wayland.server:toplevel-fullscreen-ended :after
                    (lambda (surface toplevel)
                      (declare (ignore surface toplevel))
                      (coppice:refresh-layer-layout)))))
  (reinstall-core-advice))

(install-event-advice)

(defun config-for-start (path workspace-count)
  "The CONFIG a session should start with, or NIL for the built-in defaults.

PATH is a pathname, a string, :DEFAULT or NIL.  :DEFAULT evaluates the file
DEFAULT-CONFIG-FILE names and answers NIL when it does not exist, so a session without a
configuration starts on the defaults; NIL means no file at all; any other path must exist
and be valid.  WORKSPACE-COUNT is how many groups the session will create, for the
referential check.

The file is evaluated (LOAD-CONFIG): a config made only of section forms still works,
because the sections are macros, and a config that defines a function or computes a name
works too.  --check-config is the other path, CHECK-CONFIG-FILE, and it evaluates nothing."
  (cond
    ((eq path :default)
     ;; The user's file, else the system's typical configuration, else the built-in
     ;; defaults: a fresh session has a starting point without writing a file first.
     (let ((default (coppice:config-file-for-start)))
       (when default
         (load-config default :known-workspaces (coppice::workspace-names workspace-count)))))
    ((null path) nil)
    (t (load-config path :known-workspaces (coppice::workspace-names workspace-count)))))

(defun reload-config-for (compositor path &key known-workspaces)
  "Evaluate PATH, apply it to COMPOSITOR, and run *CONFIG-RELOADED-HOOK*; return the CONFIG.

The file is evaluated afresh -- code is redefined in COPPICE-USER, hooks and advice are
re-registered -- and its sections are checked before anything is applied, so a file that
does not validate leaves the session on the configuration it already had.  A definition the
new file no longer contains stays until the image restarts, which is D140's asymmetry and
is kept on purpose: a package swap would break the closures and bindings that captured the
old definitions.

COMPOSITOR's remembered CONFIG becomes the new one, a layout and the decorations are
recomputed, and *CONFIG-RELOADED-HOOK* sees the new CONFIG.  Returns it."
  (let ((config (load-config path :known-workspaces known-workspaces)))
    (when config
      ;; The configuration in force is the comparison: a section the new file did not
      ;; change is not reapplied, so a reload that edits one binding leaves the region
      ;; tree, the idle clock and every window where they were.
      (coppice:apply-config compositor config
                            :previous (coppice:current-config compositor))
      (run-hooks *config-reloaded-hook* compositor config))
    config))

(defun coppice:reload-config (&optional (compositor coppice:*compositor*))
  "Re-evaluate the running session's configuration and apply it; return the CONFIG.

The file is the one the running configuration came from -- COPPICE:CURRENT-CONFIG's path --
so a reload means the same file the session started with, edited.  Code is redefined in
COPPICE-USER, hooks and advice are re-registered, the sections are checked before anything
is applied, and *CONFIG-RELOADED-HOOK* runs after the new configuration is in force.  A file
that does not validate leaves the session exactly as it was and signals its CONFIG-ERROR.
Returns the new CONFIG, or NIL for a session that has none."
  (let* ((config (and compositor (coppice:current-config compositor)))
         (path (and config (coppice:config-path config))))
    (unless path
      (error "RELOAD-CONFIG: this session has no configuration file"))
    (reload-config-for compositor path
                       :known-workspaces (coppice::workspace-names
                                          (length (coppice:workspaces))))))
