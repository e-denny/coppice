;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The evaluated configuration: code in the file, hooks, advice and plugins.
;;;;
;;;; The configuration file is Lisp, so these tests cover the bargain: the same file may
;;;; define a function, compute a name and wrap a section in (when ...), the declarative
;;;; sections keep their meaning, and --check-config refuses to evaluate anything.  The
;;;; loader's report of a broken file, the debugger door, a reload and the plugin package
;;;; are the other half.

(in-package #:cl-user)

(defpackage #:wayland.test.init
  (:use #:cl #:rove)
  (:local-nicknames (#:srv #:wayland.server)
                    (#:scene #:cf.scene)
                    (#:input #:cf.input)
                    (#:cf #:cf))
  (:documentation "Tests for the evaluated configuration: code, hooks, advice, plugins."))

(in-package #:wayland.test.init)

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;; ---------------------------------------------------------------------------
;;; Each test that touches files or a session gets its own directory and socket, so a
;;; failure leaves nothing behind and two tests cannot collide.

(defvar *directory-counter* 0)

;; Return a fresh private directory under /tmp as a namestring.  The name combines the
;; universal time with a counter, so two calls in the same second get different directories;
;; the directory is created with mode #o700 and the returned string ends in a slash.
(defun make-test-directory ()
  (let ((path (format nil "/tmp/cl-wayland-init-test-~D-~D/"
                      (get-universal-time) (incf *directory-counter*))))
    (ensure-directories-exist path)
    (wayland.ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

;; Write TEXT and a newline to PATH, creating any missing parent directories.  PATH is a
;; pathname or a namestring and TEXT is a string; an existing file is replaced.  Returns PATH.
(defun write-file (path text)
  (ensure-directories-exist path)
  (with-open-file (out path :direction :output :if-exists :supersede)
    (format out "~A~%" text))
  path)

;; Call BODY with a fresh test directory and delete the directory afterwards.  BODY
;; receives the directory namestring; deletion errors are ignored, so a failed cleanup cannot
;; mask the test's own result.  Returns BODY's value.
(defun with-directory (body)
  (let ((directory (make-test-directory)))
    (unwind-protect (funcall body directory)
      (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))))

;; Evaluate BODY with DIRECTORY bound to a fresh test directory, which is deleted after
;; BODY returns or unwinds.  Returns BODY's value.
(defmacro with-test-directory ((directory) &body body)
  `(with-directory (lambda (,directory) ,@body)))

(defmacro with-coppice-session ((compositor &key config-path) &body body)
  "Run BODY with COMPOSITOR bound in a headless CoPPICE session.

The session listens on a private socket in a private runtime directory, logs only
warnings and keeps no state file.  CONFIG-PATH names the configuration file the
session loads, or NIL for none.  The session is stopped and its directory deleted
afterwards; returns BODY's value."
  (let ((directory (gensym "DIRECTORY"))
        (session (gensym "SESSION")))
    `(let ((,directory (make-test-directory))
           (srv:*log-level* :warn))
       (unwind-protect
            (let* ((,session (coppice:start :mode :headless
                                            :width 400 :height 300
                                            :display-name "coppice-init-test"
                                            :runtime-dir ,directory
                                            :state-file nil
                                            :config-path ,config-path))
                   (,compositor (coppice:session-compositor ,session)))
              (unwind-protect (locally ,@body)
                (coppice:stop ,session)))
         (ignore-errors (uiop:delete-directory-tree (pathname ,directory)
                                                    :validate t))))))

(defun normalise (form)
  "Return FORM with every symbol replaced by its lower-case name.

A recorded form carries the symbols of COPPICE-USER, while a form from a data file
carries those of COPPICE.CONFIG; the checker compares names, and so does this.
Conses are normalised recursively and every other object is returned unchanged."
  (typecase form
    (symbol (string-downcase (symbol-name form)))
    (cons (mapcar #'normalise form))
    (t form)))

(defun clear-hooks ()
  "Remove every installed hook and reset the hook bookkeeping.

The six hook variables, the hook contexts and the active configuration context are
cleared, so one test cannot leak into another."
  (dolist (variable '(coppice.init:*startup-hook*
                      coppice.init:*config-reloaded-hook*
                      coppice.init:*window-mapped-hook*
                      coppice.init:*window-closed-hook*
                      coppice.init:*workspace-switched-hook*
                      coppice.init:*focus-changed-hook*))
    (setf (symbol-value variable) nil))
  (clrhash coppice.init::*hook-contexts*)
  (setf coppice.init::*active-config-context* nil))

;;; ---------------------------------------------------------------------------
;;; The file is code
;;; ---------------------------------------------------------------------------

(deftest a-section-is-recorded-as-it-was-written
  (with-test-directory (directory)
    (let ((path (write-file (merge-pathnames "init.lisp" directory)
                            "(region main :groups (\"1\" \"2\"))")))
      (multiple-value-bind (sections file) (coppice.init:eval-config-file path)
        (ok (equal '(("region" "main" "groups" ("1" "2")))
                   (mapcar #'normalise sections))
            "a bare name stays a name, not a variable")
        (ok (string= (namestring path) file))))))

(deftest a-config-may-define-and-call-its-own-code
  (with-test-directory (directory)
    (let ((path (write-file
                 (merge-pathnames "init.lisp" directory)
                 "(defun panel-name () \"bar\")
(defun panel-groups () (list \"1\" \"2\"))
(region main :groups (\"1\" \"2\") :layout :dwindle)
(record-section (list 'region (panel-name) :groups (panel-groups)))
(when t (split :row 1/2 main bar))")))
      (multiple-value-bind (sections file)
          (coppice.init:eval-config-file path)
        (declare (ignore file))
        (ok (equal (normalise (first sections))
                   '("region" "main" "groups" ("1" "2") "layout" "dwindle")))
        (ok (equal (normalise (second sections))
                   '("region" "bar" "groups" ("1" "2")))
            "a computed name is a section like any other")
        (ok (equal (normalise (third sections)) '("split" "row" 1/2 "main" "bar"))
            "and code around a section changes when it is recorded, not how"))
    ;; Definitions made by the file stay in COPPICE-USER, so the next load can call them.
    (ok (fboundp (find-symbol "PANEL-NAME" "COPPICE-USER"))))))

(deftest the-session-settings-are-sections-a-lisp-file-can-write
  ;; A file evaluated in COPPICE-USER writes (keyboard ...) and (pointer ...) the way it
  ;; writes (layout ...), so the section is a macro as well as a form the data reader
  ;; knows.  Without the macro the shipped file's commented examples would be the only
  ;; copy of a section nobody could actually write.
  (with-test-directory (directory)
    (let* ((path (write-file (merge-pathnames "init.lisp" directory)
                             "(keyboard :layout \"de\" :repeat-rate 30)
(pointer :accel-speed 0.25 :focus-follows-mouse t :focus-delay 0.2)"))
           (config (coppice.init:load-config path)))
      (ok (equal "de" (getf (coppice:config-keyboard config) :layout))
          "the keyboard section is recorded by the macro")
      (ok (= 30 (getf (coppice:config-keyboard config) :repeat-rate)))
      (ok (= 0.25 (getf (coppice:config-pointer config) :accel-speed)))
      (ok (eq t (getf (coppice:config-pointer config) :focus-follows-mouse)))
      (ok (= 0.2 (getf (coppice:config-pointer config) :focus-delay))))))

(deftest every-section-is-a-form-a-lisp-file-can-write
  ;; The schema and the macro namespace have to agree: a section the data reader knows
  ;; but COPPICE-USER has no macro for is a section a Lisp file cannot write, which is a
  ;; mistake the shipped file is the first to make.
  (dolist (entry (coppice:config-schema))
    (let* ((name (string-upcase (string (first entry))))
           (symbol (find-symbol name "COPPICE.CONFIG")))
      (ok (and symbol (macro-function symbol))
          (format nil "~A is a section a file can write, not only a name the reader knows"
                  name)))))

(deftest an-evaluated-file-and-a-data-file-meet-the-same-checker
  (with-test-directory (directory)
    (let* ((path (write-file (merge-pathnames "init.lisp" directory)
                             "(layout :default :master :master-count 2)
(region main :groups (\"1\" \"2\"))"))
           (evaluated (coppice.init:load-config path :known-workspaces '("1" "2")))
           (data (coppice:parse-config path :known-workspaces '("1" "2"))))
      (ok (eql (coppice:config-section-count evaluated)
               (coppice:config-section-count data))
          "both paths count the same sections")
      (ok (equal (coppice:config-default-layout evaluated)
                 (coppice:config-default-layout data))
          "and agree about what they mean")
      (labels ((without-lines (regions)
                 (mapcar (lambda (region)
                           (let ((copy (copy-list region)))
                             (remf copy :line)
                             copy))
                         regions)))
        (ok (equal (without-lines (coppice:config-regions evaluated))
                   (without-lines (coppice:config-regions data)))
            "the same region descriptions, apart from a line number")))))

(deftest check-config-still-refuses-code
  (with-test-directory (directory)
    (let ((reader-eval (write-file (merge-pathnames "eval.lisp" directory)
                                   "(layout :default #.(progn 1 :master))")))
      (multiple-value-bind (ok condition) (coppice:check-config reader-eval)
        (ok (not ok) "the safe reader refuses #. and the rest")
        (ok (search "#." (format nil "~A" condition))
            "and says so in terms of the reader macro")))
    ;; The same file evaluated is a configuration, because the loaded path is meant to run
    ;; code.
    (let ((path (write-file (merge-pathnames "code.lisp" directory)
                            "(defun my-layout () (list 'layout :default :master :master-count 3))
(record-section (my-layout))")))
      (let ((config (coppice.init:load-config path)))
        (ok config "a file with code loads")
        (ok (eq :master (getf (coppice:config-default-layout config) :type))
            "and the answer its code computed is what the checker checked")))))

(deftest a-broken-file-is-a-report-and-not-a-crash
  (with-test-directory (directory)
    (let* ((path (write-file (merge-pathnames "init.lisp" directory)
                             "(layout :default :master)
(undefined-function-here 1)"))
           (coppice.init:*debug-config* nil))
      (handler-case
          (progn (coppice.init:load-config path)
                 (ok nil "an undefined function must not load quietly"))
        (coppice:config-error (condition)
          (ok (string= (namestring path) (coppice:config-error-file condition))
              "the report names the file")
          (ok (search "UNDEFINED-FUNCTION" (coppice:config-error-detail condition))
              "and what went wrong"))))))

(deftest debug-config-lets-the-condition-through
  (with-test-directory (directory)
    (let* ((path (write-file (merge-pathnames "init.lisp" directory)
                             "(undefined-function-here 1)"))
           (coppice.init:*debug-config* t))
      (handler-case
          (progn (coppice.init:load-config path)
                 (ok nil "the condition must not be swallowed"))
        (coppice:config-error (condition)
          (declare (ignore condition))
          (ok nil "a raw error is what the debugger needs"))
        (undefined-function ()
          (ok t "an undefined function reaches the caller as itself"))))))

;;; ---------------------------------------------------------------------------
;;; Hooks
;;; ---------------------------------------------------------------------------

(deftest a-hook-keeps-its-functions-in-the-order-it-was-told
  (clear-hooks)
  (let ((calls '()))
    (flet ((first-hook () (push :first calls))
           (second-hook () (push :second calls)))
      (coppice.init:add-hook 'coppice.init:*window-mapped-hook* #'first-hook)
      (coppice.init:add-hook 'coppice.init:*window-mapped-hook* #'second-hook :append t)
      (ok (equal (list #'first-hook #'second-hook)
                 coppice.init:*window-mapped-hook*))
      (coppice.init:run-hooks 'coppice.init:*window-mapped-hook*)
      (ok (equal '(:second :first) calls) "a hook runs front to back")
      ;; Adding the same function again replaces its old entry rather than adding a second
      ;; copy, so a reload cannot make a hook run twice.
      (coppice.init:add-hook 'coppice.init:*window-mapped-hook* #'first-hook)
      (ok (equal (list #'first-hook #'second-hook)
                 coppice.init:*window-mapped-hook*)
          "a function is in a hook at most once")
      (coppice.init:remove-hook 'coppice.init:*window-mapped-hook* #'first-hook)
      (ok (equal (list #'second-hook) coppice.init:*window-mapped-hook*))
      (setf calls nil)
      (coppice.init:run-hooks coppice.init:*window-mapped-hook*)
      (ok (equal '(:second) calls) "a hook value works as well as its symbol"))))

(deftest one-bad-hook-does-not-silence-the-others
  (clear-hooks)
  (let ((ran nil))
    (coppice.init:add-hook 'coppice.init:*startup-hook*
                           (lambda (compositor)
                             (declare (ignore compositor))
                             (error "this hook is broken")))
    (coppice.init:add-hook 'coppice.init:*startup-hook*
                           (lambda (compositor)
                             (declare (ignore compositor))
                             (setf ran t))
                           :append t)
    (ok (= 1 (coppice.init:run-hooks 'coppice.init:*startup-hook* nil))
        "the good hook ran and the broken one was reported")
    (ok ran)))

(deftest the-events-are-wired-to-their-hooks
  (ok (coppice.init:advised-p 'cf:on-new-toplevel) "a window that maps")
  (ok (coppice.init:advised-p 'cf:focus-surface) "a focus change")
  (ok (coppice.init:advised-p 'coppice:switch-workspace) "a group switch")
  (ok (coppice.init:advised-p 'coppice::workspace-remove-window) "a window that leaves"))

;;; ---------------------------------------------------------------------------
;;; Advice
;;; ---------------------------------------------------------------------------

(defun advice-test-function (value)
  "Return VALUE plus one.

The function is the plain target of the advice tests: it has no state of its own, so
the tests can observe what the advice does to its call and its result."
  (1+ value))

(deftest advice-keeps-a-function-s-docstring
  ;; ADVISE installs its dispatcher with SYMBOL-FUNCTION, and SBCL keeps a function's
  ;; documentation with the name -- so without the restore, every advised command would
  ;; answer NIL to (DOCUMENTATION ... 'FUNCTION) at the REPL, which is exactly where the
  ;; docs point a person.  The compositor's own event wiring advises SWITCH-WORKSPACE.
  (ok (coppice.init:advised-p 'coppice:switch-workspace)
      "the event wiring does advise it")
  (ok (documentation 'coppice:switch-workspace 'function)
      "and the command still documents itself")
  (unwind-protect
       (progn
         (coppice.init:advise 'advice-test-function :after (lambda (value) value))
         (ok (documentation 'advice-test-function 'function)
             "and so does one a file advises"))
    (coppice.init:unadvise 'advice-test-function)))

(deftest advice-wraps-before-after-and-around
  (unwind-protect
       (let ((calls '()))
         (coppice.init:advise 'advice-test-function :before
                              (lambda (value)
                                (push (list :before value) calls)))
         (coppice.init:advise 'advice-test-function :after
                              (lambda (value)
                                (push (list :after value) calls)))
         (ok (= 2 (advice-test-function 1)) "the original's answer comes back")
         (ok (equal '((:after 1) (:before 1)) calls)
             "after runs after the original, before runs before it")
         (coppice.init:advise 'advice-test-function :around
                              (lambda (original value)
                                (push :around calls)
                                (1+ (funcall original value))))
         (setf calls nil)
         (ok (= 3 (advice-test-function 1))
             "the around advice may change the answer")
         (ok (equal '((:after 1) :around (:before 1)) calls)
             "the around advice wrapped the whole run"))
    (coppice.init:unadvise 'advice-test-function))
  (ok (not (coppice.init:advised-p 'advice-test-function)))
  (ok (= 2 (advice-test-function 1)) "and the original is back"))

(deftest advice-replaces-the-same-position
  (unwind-protect
       (progn
         (coppice.init:advise 'advice-test-function :after (lambda (value) value))
         (coppice.init:advise 'advice-test-function :after (lambda (value) value))
         (ok (= 1 (length (gethash 'advice-test-function coppice.init::*advice*)))
             "one piece per position, so a reload does not stack them"))
    (coppice.init:unadvise 'advice-test-function))
  (ok (signals (coppice.init:advise 'advice-test-function :sideways (lambda () nil)))
      "a position that is not advice is refused"))

;;; ---------------------------------------------------------------------------
;;; Plugins
;;; ---------------------------------------------------------------------------

(deftest a-plugin-loads-into-its-own-package
  (with-test-directory (directory)
    (let* ((plugins (merge-pathnames "plugins/" directory))
           (path (write-file (merge-pathnames "hello.lisp" plugins)
                             "(defun hello () :from-the-plugin)
(add-hook *startup-hook* (lambda (compositor) (declare (ignore compositor)) :waved))"))
           (coppice.init:*plugin-path* plugins))
      (clear-hooks)
      (ok (equal path (coppice.init:load-plugin "hello")))
      (let ((symbol (find-symbol "HELLO" "COPPICE.PLUGIN/HELLO")))
        (ok symbol "the plugin's package exists")
        (ok (eq :from-the-plugin (funcall symbol)) "and its function is there")
        (ok (= 1 (length coppice.init:*startup-hook*))
            "a plugin may add a hook like a configuration file"))
      (ok (signals (coppice.init:load-plugin "no-such-plugin"))
          "a name that does not exist is an error, not a silence"))))

(deftest the-shipped-example-plugin-carries-a-layout
  ;; Example code nobody loads is code that stops compiling.  This loads the file a person
  ;; copies, from the system's own directory, and checks what it promises: a command in
  ;; the registry, a hook, and a layout whose geometry is the policy's own arithmetic.
  (let* ((shipped (asdf:system-relative-pathname "coppice" "config/plugins/"))
         (coppice.init:*plugin-path* shipped)
         ;; The registry is a copy for this test: PLUGIN-UNLOAD keeps a layout by design,
         ;; and CYCLE-LAYOUT walks the image's registry, so a policy loaded here would
         ;; change the next test's cycling order.
         (coppice::*layouts* (coppice::copy-layout-registry)))
    (clear-hooks)
    (unwind-protect
         (progn
           (ok (probe-file (merge-pathnames "example.lisp" shipped))
               "the example plugin ships with the system")
           (ok (equal (truename (merge-pathnames "example.lisp" shipped))
                      (truename (coppice.init:load-plugin "example")))
               "and loads from the system's own directory")
           (ok (member "GREET" (coppice:commands)
                       :key (lambda (command) (getf command :name)) :test #'string=)
               "(commands) lists the command it defines")
           (ok (= 1 (length coppice.init:*startup-hook*))
               "its startup hook is installed")
           (ok (member :centred (coppice:layout-types))
               "define-layout put its policy in the registry")
           (ok (stringp (coppice:layout-documentation :centred))
               "sorted with the policy's docstring")
           (let* ((layout (coppice:make-layout :centred '(:gaps 0 :margin 0)))
                  (group (coppice:make-workspace :name "1" :layout layout)))
             (ok (eq (find-class (find-symbol "CENTRED"
                                              (coppice.init:plugin-package-name
                                               "example")))
                     (class-of layout))
                 "the registry builds the class the plugin defined")
             (coppice:workspace-add-window group 'a)
             (coppice:workspace-add-window group 'b)
             (coppice:workspace-add-window group 'c)
             (ok (equal (list (list 0 0 800 400)
                              (list 0 400 400 200)
                              (list 400 400 400 200))
                        (mapcar #'rest
                                (coppice:workspace-frame-rects group 0 0 800 600)))
                 "two thirds on top, the other two sharing the row beneath")))
      (coppice.init:plugin-unload "example"))))

;;; ---------------------------------------------------------------------------
;;; A session, a reload, and the hooks that fire
;;; ---------------------------------------------------------------------------

(deftest a-session-runs-its-startup-hook
  (clear-hooks)
  (let ((started nil)
        (directory (make-test-directory)))
    (unwind-protect
         (progn
           (coppice.init:add-hook 'coppice.init:*startup-hook*
                                  (lambda (compositor) (setf started compositor)))
           (let ((session (coppice:start :mode :headless :width 200 :height 150
                                         :display-name "coppice-init-start"
                                         :runtime-dir directory
                                         :state-file nil :config-path nil)))
             (unwind-protect
                  (ok (eq (coppice:session-compositor session) started)
                      "the hook saw the compositor the session started")
               (coppice:stop session)))
           (clear-hooks))
      (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))))

(deftest a-window-maps-through-the-hook
  (clear-hooks)
  (with-coppice-session (compositor)
    (let ((mapped nil))
      (coppice.init:add-hook 'coppice.init:*window-mapped-hook*
                             (lambda (surface compositor)
                               (declare (ignore compositor))
                               (setf mapped surface)))
      (let* ((client (make-instance 'srv:client :id 501
                                    :display (cf:compositor-display compositor)
                                    :fd -1))
             (surface (make-instance 'cf:cf-surface :client client :id 502
                                                   :interface nil :version 1)))
        (setf (srv:surface-owner surface)
              (make-instance 'cf:cf-compositor :client client :id 503
                                               :interface nil :version 1
                                               :headless compositor)
              (srv:surface-current-buffer surface)
              (make-instance 'srv:shm-buffer :pool nil :offset 0 :width 4 :height 4
                                             :stride 16 :format 0)
              (srv:surface-mapped-p surface) t)
        (cf:on-new-toplevel compositor surface)
        (ok (eq surface mapped) "a window that maps runs the hook")))))

(deftest a-reload-applies-the-new-file-and-runs-its-hook
  (clear-hooks)
  (let ((directory (make-test-directory))
        (path nil)
        (reloaded nil))
    (unwind-protect
         (progn
           (setf path (write-file (merge-pathnames "init.lisp" directory)
                                  "(layout :default :master :master-count 2)"))
           (let ((session (coppice:start :mode :headless :width 400 :height 300
                                         :display-name "coppice-init-reload"
                                         :runtime-dir directory
                                         :state-file nil :config-path path)))
             (unwind-protect
                  (let ((compositor (coppice:session-compositor session)))
                    (ok (= 2 (coppice:master-count
                              (coppice:workspace-layout
                               (coppice:current-workspace compositor))))
                        "the session started on the file's layout")
                    (coppice.init:add-hook
                     'coppice.init:*config-reloaded-hook*
                     (lambda (compositor config)
                       (declare (ignore compositor))
                       (setf reloaded config)))
                    (write-file path "(layout :default :master :master-count 4)")
                    (let ((config (coppice:reload-config compositor)))
                      (ok config "the reload returns the new configuration")
                      (ok (eq config reloaded) "and the hook saw it")
                      (ok (= 4 (coppice:master-count
                                (coppice:workspace-layout
                                 (coppice:current-workspace compositor))))
                          "the new layout is in force")))
               (coppice:stop session)))
           (clear-hooks))
      (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))))

(deftest a-reload-that-does-not-validate-changes-nothing
  (clear-hooks)
  (let ((directory (make-test-directory))
        (path nil))
    (unwind-protect
         (progn
           (setf path (write-file (merge-pathnames "init.lisp" directory)
                                  "(layout :default :master :master-count 2)"))
           (let ((session (coppice:start :mode :headless :width 400 :height 300
                                         :display-name "coppice-init-bad-reload"
                                         :runtime-dir directory
                                         :state-file nil :config-path path)))
             (unwind-protect
                  (let ((compositor (coppice:session-compositor session)))
                    (write-file path "(layout :default :master :master-count 0)")
                    (ok (signals (coppice:reload-config compositor)
                                 'coppice:config-error)
                        "a bad file is refused")
                    (ok (= 2 (coppice:master-count
                              (coppice:workspace-layout
                               (coppice:current-workspace compositor))))
                        "and the session keeps the configuration it had"))
               (coppice:stop session))))
      (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))))

;;; ---------------------------------------------------------------------------
;;; Commands a configuration defines
;;;
;;; A command is an ordinary function plus a registry entry, so a binding may name it,
;;; (commands) lists it, and the REPL calls the same function.  The checker must know the
;;; arity and the options before anything runs, which is why the entry is made when the
;;; definition is evaluated rather than when the binding is.

(deftest a-config-may-define-a-command-a-binding-calls
  (with-test-directory (directory)
    (let* ((path (write-file
                  (merge-pathnames "init.lisp" directory)
                  "(defvar *volume-step* nil)
(define-command volume-up (&optional (step 5))
  \"Raise the volume by STEP.\"
  (setf *volume-step* step))
(bind \"XF86AudioRaiseVolume\" (volume-up))
(bind \"XF86AudioLowerVolume\" (volume-up 3))"))
           (config (coppice.init:load-config path))
           (raise (find "XF86AudioRaiseVolume" (coppice:config-bindings config)
                        :key #'coppice:config-binding-key :test #'string=))
           (lower (find "XF86AudioLowerVolume" (coppice:config-bindings config)
                        :key #'coppice:config-binding-key :test #'string=)))
      (let ((entry (find "VOLUME-UP" (coppice:commands)
                         :key (lambda (command) (getf command :name))
                         :test #'string=)))
        (ok entry "(commands) lists the command the file defined")
        (ok (getf entry :user) "and marks it as a configuration's own"))
      (ok (functionp (coppice:config-binding-function raise))
          "a binding holds a closure that calls the function the file defined")
      (ok (null (symbol-value (find-symbol "*VOLUME-STEP*" :coppice-user))))
      (funcall (coppice:config-binding-function raise))
      (ok (= 5 (symbol-value (find-symbol "*VOLUME-STEP*" :coppice-user)))
          "calling it without the optional argument uses its default")
      (funcall (coppice:config-binding-function lower))
      (ok (= 3 (symbol-value (find-symbol "*VOLUME-STEP*" :coppice-user)))
          "and with it, the argument the binding wrote"))))

(deftest a-user-command-s-arity-and-options-are-checked
  (with-test-directory (directory)
    (coppice.init:load-config
     (write-file (merge-pathnames "commands.lisp" directory)
                 "(define-command set-volume (level &key sink)
  (list level sink))"))
    (flet ((check (text)
             (coppice:parse-config (write-file (merge-pathnames "check.lisp" directory)
                                               text))))
      (ok (check "(bind \"Super+v\" (set-volume 50 :sink \"music\"))")
          "the required argument and a declared option are accepted")
      (ok (check "(bind \"Super+v\" (set-volume 50))")
          "and an option may be left out")
      (let ((condition (handler-case (progn (check "(bind \"Super+v\" (set-volume))") nil)
                         (coppice:config-error (condition) condition))))
        (ok (search "SET-VOLUME" (or (coppice:config-error-detail condition) "")
                    :test #'char-equal)
            "a missing required argument is refused, naming the command"))
      (let ((condition (handler-case (progn (check "(bind \"Super+v\" (set-volume 1 2))") nil)
                         (coppice:config-error (condition) condition))))
        (ok (search "SET-VOLUME" (or (coppice:config-error-detail condition) "")
                    :test #'char-equal)
            "too many position arguments are refused too"))
      (let ((condition (handler-case (progn (check "(bind \"Super+v\" (set-volume 1 :speed 2))") nil)
                         (coppice:config-error (condition) condition))))
        (ok (search "SET-VOLUME" (or (coppice:config-error-detail condition) "")
                    :test #'char-equal)
            "an option the command did not declare is refused")))))

;;; ---------------------------------------------------------------------------
;;; A reload applies the sections that changed and nothing else
;;;
;;; The documentation promises that changing one binding does not rebuild the tree or
;;; restart the idle clock; the test compares the identity of the region and the group
;;; objects.

(deftest a-reload-that-changes-a-binding-does-not-rebuild-the-tree
  (with-test-directory (directory)
    (let ((path (write-file (merge-pathnames "init.lisp" directory)
                            "(bind \"Super+a\" (quit))")))
      (with-coppice-session (compositor :config-path path)
        (let* ((region (first (coppice:output-regions (coppice:focused-output compositor))))
               (groups (coerce (coppice:region-groups region) 'list)))
          (write-file path "(bind \"Super+b\" (quit))")
          (coppice:reload-config compositor)
          (let ((new-region (first (coppice:output-regions
                                    (coppice:focused-output compositor)))))
            (ok (eq region new-region)
                "a binding-only reload keeps the region tree")
            (ok (equal groups (coerce (coppice:region-groups new-region) 'list))
                "and the group objects in it")))))))

(deftest a-reload-that-changes-the-layout-applies-the-new-one
  (with-test-directory (directory)
    (let ((path (write-file (merge-pathnames "init.lisp" directory)
                            "(layout :default :dwindle)")))
      (with-coppice-session (compositor :config-path path)
        (let* ((region (first (coppice:output-regions (coppice:focused-output compositor))))
               (group (first (coerce (coppice:region-groups region) 'list))))
          (ok (eq :dwindle (coppice:layout-name (coppice:workspace-layout group)))
              "the session starts on the configured layout")
          (write-file path "(layout :default :master)")
          (coppice:reload-config compositor)
          (ok (eq group (first (coerce (coppice:region-groups
                                        (first (coppice:output-regions
                                                (coppice:focused-output compositor))))
                                       'list)))
              "the group is the object that was there")
          (ok (eq :master (coppice:layout-name (coppice:workspace-layout group)))
              "with the layout the new file names"))))))

;;; ---------------------------------------------------------------------------
;;; Triggers: SIGHUP and a change on disk
;;;
;;; Both run in the reactor, between messages, and both report a file that does not
;;; validate rather than signalling it into the loop.  The tests set the recorded write
;;; date back because a file system stamps modification times to the second and two writes
;;; can share one.

(deftest a-configuration-edited-on-disk-is-reloaded-by-the-poll
  (with-test-directory (directory)
    (let ((path (write-file (merge-pathnames "init.lisp" directory)
                            "(bind \"Super+a\" (quit))")))
      (with-coppice-session (compositor :config-path path)
        (ok (coppice::compositor-config-watch-timer compositor)
            "a session with a configuration file watches it")
        (let ((old (coppice:current-config compositor)))
          (write-file path "(bind \"Super+b\" (quit))")
          (setf (coppice::compositor-config-watch-date compositor) 0)
          (ok (coppice::poll-config-file compositor)
              "a changed file is noticed and applied")
          (ok (not (eq old (coppice:current-config compositor)))
              "the session is on the new configuration")
          (ok (find "b" (coppice:config-bindings
                         (coppice:current-config compositor))
                    :key #'coppice:config-binding-key :test #'string=)
              "with the binding the new file names")
          (ok (null (coppice::poll-config-file compositor))
              "and the same date is not applied twice"))))))

(deftest a-broken-configuration-on-disk-keeps-the-session-and-is-reported-once
  (with-test-directory (directory)
    (let ((path (write-file (merge-pathnames "init.lisp" directory)
                            "(bind \"Super+a\" (quit))")))
      (with-coppice-session (compositor :config-path path)
        (let ((old (coppice:current-config compositor)))
          (write-file path "(bind")
          (setf (coppice::compositor-config-watch-date compositor) 0)
          (ok (null (coppice::poll-config-file compositor))
              "a file that does not validate is refused")
          (ok (eq old (coppice:current-config compositor))
              "and the session keeps the configuration it had")
          (ok (null (coppice::poll-config-file compositor))
              "the refusal is not retried until the file changes again"))))))

(deftest sighup-reloads-the-configuration
  (with-test-directory (directory)
    (let ((path (write-file (merge-pathnames "init.lisp" directory)
                            "(bind \"Super+a\" (quit))")))
      (with-coppice-session (compositor :config-path path)
        (write-file path "(bind \"Super+b\" (quit))")
        (ok (coppice::reload-on-sighup compositor)
            "SIGHUP applies the file")
        (ok (find "b" (coppice:config-bindings
                       (coppice:current-config compositor))
                  :key #'coppice:config-binding-key :test #'string=)
            "and the session runs the new binding")))))

;;; ---------------------------------------------------------------------------
;;; Unloading a plugin, and a reload that does not duplicate its hooks
;;;
;;; A plugin installs hooks, advice and commands under its own package, which is what
;;; lets an unload remove exactly those; the hooks a reload installs are new function
;;; objects, so they belong to a fresh generation and the previous generation is removed.

(deftest a-plugin-can-be-unloaded
  (with-test-directory (directory)
    (write-file (merge-pathnames "poked.lisp" directory)
                "(defvar *pokes* 0)
(define-command poke ()
  \"Poke once.\"
  (incf *pokes*))
(add-hook *startup-hook*
          (lambda (compositor) (declare (ignore compositor)) (incf *pokes*)))
(advise 'coppice::workspace-names :after
        (lambda (&rest arguments) (declare (ignore arguments)) (incf *pokes*)))")
    (let* ((coppice.init:*plugin-path* directory)
           (package (progn (coppice.init:load-plugin "poked")
                           (find-package "COPPICE.PLUGIN/POKED")))
           (pokes (find-symbol "*POKES*" package))
           (poke (symbol-function (find-symbol "POKE" package))))
      (ok (find "POKE" (coppice:commands)
                :key (lambda (command) (getf command :name)) :test #'string=)
          "the plugin's command is registered")
      (ok (= 1 (length coppice.init:*startup-hook*))
          "and its hook is installed")
      (funcall poke)
      (coppice::workspace-names 3)
      (ok (= 2 (symbol-value pokes))
          "the command and the advice both ran")
      (ok (coppice.init:plugin-unload "poked")
          "the plugin unloads")
      (ok (null (find "POKE" (coppice:commands)
                      :key (lambda (command) (getf command :name)) :test #'string=))
          "its command is gone")
      (ok (null coppice.init:*startup-hook*)
          "its hook is gone")
      (coppice::workspace-names 3)
      (ok (= 2 (symbol-value pokes))
          "and its advice no longer runs")
      (ok (null (find-package "COPPICE.PLUGIN/POKED"))
          "the package is deleted")
      (ok (signals (coppice.init:plugin-unload "poked"))
          "unloading it twice is an error"))))

(deftest a-reload-does-not-duplicate-the-configuration-s-hooks
  (with-test-directory (directory)
    (let ((path (write-file
                 (merge-pathnames "init.lisp" directory)
                 "(add-hook *startup-hook*
          (lambda (compositor) (declare (ignore compositor))))")))
      (with-coppice-session (compositor :config-path path)
        (ok (= 1 (length coppice.init:*startup-hook*))
            "the file's hook is installed once")
        (coppice:reload-config compositor)
        (ok (= 1 (length coppice.init:*startup-hook*))
            "and a reload replaces it rather than adding a second copy")))))

;;; ---------------------------------------------------------------------------
;;; The shipped default configuration, and checking a file that is code
;;;

(deftest the-shipped-configuration-is-valid-and-has-sections
  (multiple-value-bind (valid config skipped)
      (coppice:check-config (coppice:system-config-file))
    (ok valid "the configuration coppice ships checks clean")
    (ok (> (coppice:config-section-count config) 10)
        "and it describes a desktop, not a token file")
    (ok (plusp skipped)
        "with the declarations and expressions --check-config cannot run counted")))

(deftest check-config-accepts-code-and-checks-the-bindings-around-it
  (with-test-directory (directory)
    (let* ((path (write-file (merge-pathnames "init.lisp" directory)
                             "(defvar *terminal* '(\"kitty\"))
(define-command launch (&rest words)
  (apply 'spawn words))
(bind \"Super+Return\" (launch \"kitty\"))
(layout :default :dwindle)"))
           (valid (coppice:check-config path)))
      (ok valid
          "a command defined in the file is registered for the length of the check")
      (multiple-value-bind (valid config skipped) (coppice:check-config path)
        (ok valid)
        (ok (= 2 (coppice:config-section-count config))
            "the bind and the layout are the sections")
        (ok (= 2 skipped) "the defvar and the define-command are code"))))
  (with-test-directory (directory)
    (let ((path (write-file (merge-pathnames "init.lisp" directory)
                            "(layuot :default :master)")))
      (multiple-value-bind (valid condition) (coppice:check-config path)
        (ok (not valid) "a mistyped section is still refused in check mode")
        (ok (search "LAYOUT" (or (coppice:config-error-hint condition) "")
                    :test #'char-equal)
            "with the section that was probably meant")))))

(deftest the-user-file-wins-over-the-system-one
  (with-test-directory (directory)
    (let ((coppice:*system-config-file* (coppice:system-config-file)))
      (ok (string= (namestring (coppice:system-config-file))
                   (namestring (coppice:config-file-for-start :config-home directory)))
          "with no user file the system default is the starting point")
      (let ((user (write-file (merge-pathnames "coppice/init.lisp" directory)
                              "(layout :default :master)")))
        (ok (equal (pathname user)
                   (coppice:config-file-for-start :config-home directory))
            "and a user file replaces it")))))

(deftest spawn-runs-a-program-through-the-session-s-environment
  (let* ((recorded nil)
         (coppice:*spawner* (lambda (&rest arguments)
                              (setf recorded arguments)
                              :fake-process)))
    (ok (eq :fake-process (coppice:spawn "kitty" "-e" "htop"))
        "spawn answers the launcher's process")
    ;; UIOP's launcher takes one command and then its keywords; a flattened word list
    ;; would read ENV's words as keywords and the call would be refused.
    (ok (= 7 (length recorded))
        "the launcher is called with a command and its keywords")
    (ok (equal '("/usr/bin/env" "kitty" "-e" "htop") (first recorded))
        "the command asks ENV for the program and its arguments")
    (ok (equal '(:wait nil :output :interactive :error-output :interactive)
               (rest recorded))
        "with the detached, interactive settings")
    (ok (eq :fake-process (coppice:spawn-command '("kitty" "-e" "htop")))
        "the SPAWN command takes a list of words")))

(deftest a-spawned-program-is-told-to-speak-wayland
  ;; The (env ...) section is the session's, not the image's: SPAWN puts the words in the
  ;; child's environment and leaves this process alone (D212).
  (with-coppice-session (compositor :config-path nil)
    (let* ((recorded nil)
           (coppice:*spawner* (lambda (&rest arguments)
                                (setf recorded arguments)
                                :fake-process)))
      (coppice:apply-config
       compositor
       (coppice:parse-config
        (write-file (merge-pathnames "env.lisp" (make-test-directory))
                    "(env \"COPPICE_TEST_TOOLKIT\" \"wayland\" \"QT_QPA_PLATFORM\" \"wayland;xcb\")")))
      (ok (coppice:spawn "kitty") "the program starts")
      (let ((command (first recorded)))
        (ok (member "COPPICE_TEST_TOOLKIT=wayland" command :test #'string=)
            "the section's first variable is in the child's environment")
        (ok (member "QT_QPA_PLATFORM=wayland;xcb" command :test #'string=)
            "and so is the second")
        (ok (some (lambda (word) (search "WAYLAND_DISPLAY=" word)) command)
            "with the session's own WAYLAND_DISPLAY still there")
        (ok (null (uiop:getenv "COPPICE_TEST_TOOLKIT"))
            "and this image's own environment untouched")))))

(deftest a-program-is-found-on-path
  (ok (coppice:program-found-p "sh") "sh is on PATH")
  (ok (coppice:program-found-p "/bin/sh") "and a path is probed as it is")
  (ok (not (coppice:program-found-p "no-such-program-exists-here")))
  (ok (not (coppice:program-found-p "/nonexistent/program"))))

(deftest every-section-in-the-schema-has-a-macro-a-file-can-evaluate
  ;; The checker reads a file as data, so a section the schema knows and COPPICE-USER does
  ;; not is caught only when a file is *evaluated*: the checker passes, and the session
  ;; then dies on an undefined function.  `(drag ...)` was exactly that (D210).
  (dolist (entry (coppice:config-schema))
    (let ((name (string-upcase (string (first entry)))))
      (ok (macro-function (find-symbol name :coppice-user))
          (format nil "a file can write (~A ...) and have it recorded" name)))))

(deftest the-shipped-configuration-evaluates
  ;; The hook is bound so the file's startup hook does not outlive the test: evaluating
  ;; the default must not leave a session that would spawn a bar from the test image.
  (let ((coppice.init:*startup-hook* nil))
    (let ((config (coppice.init:load-config (coppice:system-config-file))))
      (ok config "the shipped configuration evaluates")
      (ok (find "Return" (coppice:config-bindings config)
                :key #'coppice:config-binding-key :test #'string=)
          "its terminal key is a checked binding to a command it defined")
      (ok (eq :master (getf (coppice:config-default-layout config) :type))
          "and it arranges groups the way a desktop usually does"))))

(deftest the-shipped-configuration-maps-a-desktop-s-keys
  ;; This file is also what a session with no user file reads, so its map is the
  ;; compositor's out-of-the-box one: focus and move by direction, groups by number and
  ;; by step, group management, layout choice, and the window and session commands.
  (let ((coppice.init:*startup-hook* nil))
    (let* ((config (coppice.init:load-config (coppice:system-config-file)))
           (bindings (coppice:config-bindings config))
           (mod4 input:+modifier-mod4+)
           (mod1 input:+modifier-mod1+)
           (shift input:+modifier-shift+))
      ;; The recorded action is the form as read in COPPICE-USER, so its head is compared
      ;; by name: the file writes (focus-window :direction :left).
      (flet ((action (key &optional (modifiers mod4))
               (let* ((binding (find-if
                                (lambda (binding)
                                  (and (string-equal key (coppice:config-binding-key binding))
                                       (= modifiers
                                          (coppice:config-binding-modifiers binding))))
                                bindings))
                      (form (and binding (third (coppice:config-binding-source binding)))))
                 (and form (cons (string-upcase (symbol-name (first form))) (rest form))))))
        (ok (equal '("FOCUS-WINDOW" :direction :left) (action "Left"))
            "an arrow focuses the window that way")
        (ok (equal '("MOVE-WINDOW" :direction :left) (action "Left" (logior mod4 shift)))
            "and shift with it moves this window there")
        (ok (equal '("MOVE-FLOATING" :left) (action "Left" (logior mod4 mod1)))
            "Super and Alt nudge a floating window instead")
        (ok (equal '("RESIZE-FLOATING" :left)
                   (action "Left" (logior mod4 mod1 shift)))
            "and with shift resizes from that edge")
        (ok (equal '("FOCUS-WINDOW" :direction :right) (action "l"))
            "the vim row does the same")
        (ok (equal '("MOVE-WINDOW" :direction :up) (action "k" (logior mod4 shift)))
            "Shift with a vim key moves as well")
        (ok (equal '("FOCUS-NEXT-WINDOW") (action "Tab"))
            "tab walks the windows in layout order")
        (ok (equal '("SHOW-GROUP" "2") (action "2"))
            "a digit shows a group")
        (ok (equal '("MOVE-TO-GROUP" "2") (action "2" (logior mod4 shift)))
            "and shift files the focused window into it")
        (ok (equal '("SWITCH-WORKSPACE" :previous) (action "bracketleft"))
            "a bracket steps back a group")
        (ok (equal '("MOVE-WINDOW-TO-WORKSPACE" :next)
                   (action "bracketright" (logior mod4 shift)))
            "and with shift takes the window a group forward")
        (ok (equal '("CREATE-WORKSPACE") (action "n" (logior mod4 shift)))
            "shift with n makes a group")
        (ok (equal '("DELETE-WORKSPACE") (action "c" (logior mod4 shift)))
            "and shift with c deletes an empty one")
        (ok (equal '("CYCLE-LAYOUT") (action "t")) "t cycles the layout")
        (ok (equal '("LOCK") (action "Escape")) "escape locks the session")
        (ok (equal '("CLOSE-WINDOW") (action "q")) "q closes the focused window")
        (ok (equal '("SCRATCHPAD-TOGGLE") (action "minus")) "minus shows the scratchpad")
        (ok (= 9 (length (remove-if-not
                          (lambda (binding)
                            (let ((key (coppice:config-binding-key binding)))
                              (and (plusp (length key))
                                   (digit-char-p (char key 0))
                                   (= mod4 (coppice:config-binding-modifiers binding)))))
                          bindings)))
            "nine digits show nine groups")
        (ok (= 9 (length (remove-if-not
                          (lambda (binding)
                            (let ((key (coppice:config-binding-key binding)))
                              (and (plusp (length key))
                                   (digit-char-p (char key 0))
                                   (= (logior mod4 shift)
                                      (coppice:config-binding-modifiers binding)))))
                          bindings)))
            "and nine more file a window into them")))))
