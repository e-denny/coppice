;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; init.lisp: the configuration file is Lisp, and this is the file that loads it.
;;;;
;;;; A configuration is code.  The file is loaded into RATTOON-USER and every form is
;;;; evaluated: defun, defmethod, setf, when, dolist and a call to a function the file
;;;; just defined all work the way they do in init.el.  What a file says about the
;;;; session is said by calling a setter -- SET-DEFAULT-LAYOUT, DEFINE-REGION,
;;;; DEFINE-KEY, SET-ENVIRONMENT-VARIABLES and the rest -- and the setter changes the
;;;; running compositor there and then.  There is no schema, no reader, no configuration
;;;; object and no apply step: the language is Lisp, the values are whatever the
;;;; function's own lambda list accepts, and the form that runs is the form that was
;;;; written.
;;;;
;;;; A reload starts by putting the session back to the state a fresh file starts from
;;;; (BEGIN-CONFIGURATION), then evaluates the file.  A form that signals stops the load
;;;; there: the forms before it have already changed what they changed, exactly as the
;;;; same forms do at a REPL.  The condition is reported with the file, and the session
;;;; keeps running.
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
;;;;     $XDG_CONFIG_HOME/rattoon/plugins/, which is a file and a contract rather than a
;;;;     package manager.
;;;;
;;;; --check-config evaluates the file against a throwaway headless compositor and reports
;;;; whether it did.  A config error at startup is reported with its file and the session
;;;; stops; --debug-config lets the condition through so a terminal drops into the
;;;; debugger at the failing form.

(in-package #:cl-user)

(in-package #:rattoon.init)

;;; ---------------------------------------------------------------------------
;;; The package a configuration is evaluated in
;;; ---------------------------------------------------------------------------
;;
;; RATTOON-USER uses RATTOON.CONFIG, where the setters live, and imports the hooks and
;; advice.  It is made once and kept: redefinition is the point of an image-based
;; configuration, so a reload evaluates into the same package and the previous load's
;; functions stay until the new ones replace them.

(defpackage #:rattoon-user
  (:use #:cl #:rattoon #:rattoon.config)
  (:import-from #:rattoon
                ;; The group commands and the lookup a file's own command bodies call: a
                ;; command defined in a file is ordinary code, compiled in this package.
                #:workspace-named #:switch-workspace #:move-window-to-workspace)
  (:import-from #:rattoon.init
                #:add-hook #:remove-hook #:run-hooks
                #:advise #:unadvise #:advised-p
                #:load-plugin #:*plugin-path*
                #:*startup-hook* #:*config-reloaded-hook*
                #:*window-mapped-hook* #:*window-closed-hook*
                #:*workspace-switched-hook* #:*focus-changed-hook*)
  (:documentation
   "The package a configuration file is evaluated in.

Setters come from RATTOON.CONFIG; hooks, advice and plugins from RATTOON.INIT.  A file
that needs the compositor's commands writes its own IMPORT-FROM, or calls them with the
package prefix; a function it defines stays here, where the next load can call it."))

(defvar *config-file* nil
  "The file being loaded, or NIL.  What an error message and a plugin's path use.")

(defvar *active-config-context* nil
  "The context the configuration in force installed its hooks and advice under, or NIL.

A fresh (list :config N) per load, so a reload can remove exactly the previous file's
hooks even though its functions are new objects.")
(defvar *debug-config* nil
  "When true, a configuration error is not turned into a report: it is signalled.

Set by --debug-config.  A session started with it either comes up configured or drops a
terminal into the debugger at the failing form, which is what a person debugging their own
file wants and exactly what a session manager must not have.")

;;; ---------------------------------------------------------------------------
;;; Hooks
;;; ---------------------------------------------------------------------------

(defvar *startup-hook* nil
  "Functions called once a session has started and its configuration is applied.

Each function is called with the compositor.")
(defvar *config-reloaded-hook* nil
  "Functions called after a configuration file has been loaded.

Each function is called with the compositor and the configuration file's pathname.")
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
         (error "~S is not a value of a rattoon hook" hook)))
    (t (error "~S is not a rattoon hook" hook))))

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
           :error "rattoon: a hook function ~A signalled: ~A" function condition))))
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
  "Remove the hooks and advice CONTEXT installed; return how many things went.

A configuration's generations are lists, not packages: a definition the new file no
longer contains stays, which is D140's asymmetry.  A plugin's package is deleted by
PLUGIN-UNLOAD after this, but definitions it made stay in the image for the same reason."
  (+ (remove-hooks-with-context context)
     (unadvise-context context)))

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
  "The directory LOAD-PLUGIN reads from, or NIL for XDG-CONFIG-HOME/rattoon/plugins.")

(defun plugin-package-name (name)
  "The name of the package a plugin called NAME is loaded into, as a string."
  (format nil "RATTOON.PLUGIN/~A" (string-upcase (string name))))

(defun plugin-package (name)
  "The package a plugin called NAME is loaded into, made if it does not exist."
  (let ((package-name (plugin-package-name name)))
    (or (find-package package-name)
        (make-package package-name :use '(:cl :rattoon.config :rattoon.init)))))

(defun load-plugin (name)
  "Load the plugin NAME from the plugin path into its own package; return its pathname.

NAME is a symbol or string stem: (load-plugin \"which-key\") reads
$XDG_CONFIG_HOME/rattoon/plugins/which-key.lisp into RATTOON.PLUGIN/WHICH-KEY, where the
plugin may define anything and add hooks.  A plugin is a file and a package; there is no
package manager, and a plugin that needs another loads it or offers an ASDF system in the
same directory.  Signals an error for a plugin that does not exist, because a typo in a
name should be heard about when the session starts rather than at the first key press."
  (let* ((directory (or *plugin-path*
                        (merge-pathnames "rattoon/plugins/"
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
  "Unload the plugin NAME: its hooks, advice and package; returns true.

Everything the compositor consults by name goes: the functions it put in hooks, the
positions it advised and the package itself.  Definitions it made that nobody registered
stay in the image -- deleting a package cannot undo a defclass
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

(defun load-config (compositor path &key (activate t))
  "Load PATH into COMPOSITOR, changing the running session as each form runs.

PATH is a pathname or a string.  BEGIN-CONFIGURATION removes what the previous file
installed, then the file is loaded in RATTOON-USER with the ordinary Lisp reader and
evaluator: a setter changes the compositor, a DEFUN defines a function, an ADD-HOOK adds
a hook.  There is no separate parsing step and no configuration object.

A condition while loading is reported as a CONFIG-ERROR naming the file -- unless
*DEBUG-CONFIG* is true, in which case it is signalled as it is so a terminal drops into
the debugger at the failing form.  A file that signals part-way has already changed what
the forms before it changed; the caller reports the condition and the session keeps
running.

ACTIVATE says whether this load becomes the configuration in force for hook and advice
bookkeeping.  A check passes NIL and removes the hooks it installed when it returns."
  (let ((rattoon:*compositor* compositor)
        (*extension-context* (list :config (gensym "CONFIG-")))
        (*config-file* path)
        (*package* (find-package :rattoon-user))
        (*compile-verbose* nil)
        (*load-verbose* nil))
    (rattoon::begin-configuration compositor)
    (handler-case
        (progn
          (load path :verbose nil :print nil)
          (setf (rattoon:compositor-config-file compositor) (pathname path))
          (if activate
              ;; The file loaded: the previous load's hooks and advice go, so a reload
              ;; that repeats an ADD-HOOK has one copy of it, not one per load.
              (progn
                (when *active-config-context*
                  (clear-extension *active-config-context*))
                (setf *active-config-context* *extension-context*))
              ;; A check evaluates the file but does not take over the running session:
              ;; the hooks and advice it installed go before it returns.
              (clear-extension *extension-context*))
          (rattoon:apply-layout compositor)
          (rattoon:sync-usable-area compositor)
          (cf:arrange-layer-surfaces compositor)
          (rattoon:refresh-layer-layout compositor)
          ;; The file has run: a reload that omitted SET-XWAYLAND must turn off a
          ;; supervisor the previous file started, while one that named the same
          ;; settings kept it running throughout.
          (rattoon::sync-xwayland compositor)
          compositor)
      (config-error (condition)
        (ignore-errors (clear-extension *extension-context*))
        (error condition))
      (error (condition)
        ;; A file that did not load leaves its hooks behind otherwise; its definitions
        ;; and advice stay, because code applies as it is evaluated (D183).
        (ignore-errors (clear-extension *extension-context*))
        (if *debug-config*
            (error condition)
            (error 'config-error
                   :detail (format nil "~A while loading the configuration"
                                   condition)
                   :file (namestring (pathname path))))))))

(defun eval-config-file (compositor path)
  "Load PATH into COMPOSITOR and return the compositor; a name kept for the REPL and tests."
  (load-config compositor path))

(defun check-config (path)
  "Load PATH into a throwaway compositor and report whether it did.

A configuration is Lisp and its setters change a session, so the only honest check is
to evaluate it against a session that is not the user's.  Returns true and that
compositor, or NIL and the CONFIG-ERROR.  The compositor is closed before returning."
  (let* ((directory (format nil "/tmp/rattoon-check-~D-~D/"
                            (get-universal-time) (random 1000000)))
         (rattoon:*compositor* rattoon:*compositor*)
         (rattoon::*xwayland-defer* t)
         (compositor nil))
    (ensure-directories-exist directory)
    (unwind-protect
         (handler-case
             (progn
               (setf compositor
                     (rattoon:make-rattoon :width 1280 :height 800
                                           :workspace-count 9
                                           :display-name "rattoon-check"
                                           :runtime-dir directory
                                           :state-file nil))
               (values t (load-config compositor path :activate nil)))
           (config-error (condition)
             (values nil condition)))
      (when compositor
        (ignore-errors (wayland.server:close-display (cf:compositor-display compositor))))
      (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))))

(defun report-config-check (path)
  "Load PATH and write the verdict, returning 0 for a configuration that loads, 1 otherwise.

A missing default file is not a failure: it means the built-in defaults apply.  An
explicitly named file that is missing is a failure, because a misspelled path should
not read as a valid empty configuration."
  (let* ((default-p (null path))
         (path (or path (rattoon:config-file-for-start))))
    (if (and default-p (or (null path) (not (probe-file path))))
        (progn
          (format t "config: no file at ~A; the built-in defaults apply~%"
                  (or path (rattoon:default-config-file)))
          0)
        (multiple-value-bind (valid result) (check-config path)
          (declare (ignore result))
          (if valid
              (progn
                (format t "config: ~A: loaded~%" path)
                0)
              (progn
                (format *error-output* "~A~%" result)
                1))))))

;;; ---------------------------------------------------------------------------
;;; Wiring the hooks to the events
;;; ---------------------------------------------------------------------------
;;
;; A hook needs a place to be called, and that place is a function the tree already calls
;; once per event.  Those places are wired with ADVISE here rather than with a call in each
;; of them, for the same reason a user advises: the event's handler stays the code that
;; knows the event, and the hook is added beside it.  CF:ON-NEW-TOPLEVEL is the generic rattoon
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
              (list 'rattoon:switch-workspace :around
                    (lambda (original &rest arguments)
                      (let ((group (apply original arguments)))
                        (run-hooks *workspace-switched-hook* group
                                   (and (boundp 'rattoon:*compositor*)
                                        rattoon:*compositor*))
                        group)))
              (list 'rattoon::workspace-remove-window :before
                    (lambda (workspace window)
                      (declare (ignore workspace))
                      (run-hooks *window-closed-hook* window)))
              ;; An overview's pictures are snapshots of windows, so one of a window that
              ;; has left its group would say the group still holds it; rebuilding is how
              ;; the overview follows a close rather than going away with the window.
              (list 'rattoon::workspace-remove-window :after
                    (lambda (workspace window)
                      (declare (ignore workspace window))
                      (rattoon:overview-refresh)))
              ;; A fullscreen window changes what a smart-hide bar should do and how
              ;; much space it may reserve; one arrangement keeps the two answers
              ;; together.
              (list 'wayland.server:toplevel-fullscreen-requested :after
                    (lambda (surface toplevel output)
                      (declare (ignore surface toplevel output))
                      (rattoon:refresh-layer-layout)))
              (list 'wayland.server:toplevel-fullscreen-ended :after
                    (lambda (surface toplevel)
                      (declare (ignore surface toplevel))
                      (rattoon:refresh-layer-layout)))))
  (reinstall-core-advice))

(install-event-advice)

(defun reload-config-for (compositor path)
  "Load PATH into COMPOSITOR and run *CONFIG-RELOADED-HOOK*; return COMPOSITOR.

The file is loaded afresh -- code is redefined in RATTOON-USER, hooks and advice are
re-registered -- and each setter changes the running session as it runs.  A definition
the new file no longer contains stays until the image restarts, which is D140's
asymmetry and is kept on purpose: a package swap would break the closures and bindings
that captured the old definitions."
  (load-config compositor path)
  (run-hooks *config-reloaded-hook* compositor (rattoon:compositor-config-file compositor))
  compositor)

(defun rattoon:reload-config (&optional (compositor rattoon:*compositor*))
  "Reload the running session's configuration and return COMPOSITOR.

The file is the one the running configuration came from, RATTOON:COMPOSITOR-CONFIG-FILE,
so a reload means the same file the session started with, edited.  Code is redefined in
RATTOON-USER, hooks and advice are re-registered, and *CONFIG-RELOADED-HOOK* runs after
the new configuration is in force.  A file that signals leaves the session with whatever
the forms before the failing one changed, and signals its CONFIG-ERROR."
  (let ((path (and compositor (rattoon:compositor-config-file compositor))))
    (unless path
      (error "RELOAD-CONFIG: this session has no configuration file"))
    (reload-config-for compositor path)))
