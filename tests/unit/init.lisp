;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The evaluated configuration: code in the file, hooks, advice and plugins.
;;;;
;;;; The configuration file is Lisp, so these tests cover the bargain: the same file may
;;;; define a function, compute a value and call a setter in a loop.  Loading is
;;;; evaluation; --check-config loads the same way without starting a session.  The
;;;; loader's report of a broken file, the debugger door, a reload and the plugin package
;;;; are the other half.

(in-package #:cl-user)

(defpackage #:wayland.test.init
  (:use #:cl #:rove)
  (:local-nicknames (#:srv #:wayland.server)
                    (#:scene #:cf.scene)
                    (#:kb #:cf.keybindings)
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

(defmacro with-rattoon-session ((compositor &key config-path) &body body)
  "Run BODY with COMPOSITOR bound in a headless RATTOON session.

The session listens on a private socket in a private runtime directory, logs only
warnings and keeps no state file.  CONFIG-PATH names the configuration file the
session loads, or NIL for none.  The session is stopped and its directory deleted
afterwards; returns BODY's value."
  (let ((directory (gensym "DIRECTORY"))
        (session (gensym "SESSION")))
    `(let ((,directory (make-test-directory))
           (srv:*log-level* :warn))
       (unwind-protect
            (let* ((,session (rattoon:start :mode :headless
                                            :width 400 :height 300
                                            :display-name "rattoon-init-test"
                                            :runtime-dir ,directory
                                            :state-file nil
                                            :config-path ,config-path))
                   (,compositor (rattoon:session-compositor ,session)))
              (unwind-protect (locally ,@body)
                (rattoon:stop ,session)))
         (ignore-errors (uiop:delete-directory-tree (pathname ,directory)
                                                    :validate t))))))

(defun normalise (form)
  "Return FORM with every symbol replaced by its lower-case name.

A recorded form carries the symbols of RATTOON-USER, while a form from a data file
carries those of RATTOON.CONFIG; the checker compares names, and so does this.
Conses are normalised recursively and every other object is returned unchanged."
  (typecase form
    (symbol (string-downcase (symbol-name form)))
    (cons (mapcar #'normalise form))
    (t form)))

(defun clear-hooks ()
  "Remove every installed hook and reset the hook bookkeeping.

The six hook variables, the hook contexts and the active configuration context are
cleared, so one test cannot leak into another."
  (dolist (variable '(rattoon.init:*startup-hook*
                      rattoon.init:*config-reloaded-hook*
                      rattoon.init:*window-mapped-hook*
                      rattoon.init:*window-closed-hook*
                      rattoon.init:*workspace-switched-hook*
                      rattoon.init:*focus-changed-hook*))
    (setf (symbol-value variable) nil))
  (clrhash rattoon.init::*hook-contexts*)
  (setf rattoon.init::*active-config-context* nil))

;;; ---------------------------------------------------------------------------
;;; The file is code
;;; ---------------------------------------------------------------------------

(deftest a-configuration-file-is-evaluated-as-lisp
  (with-rattoon-session (compositor)
    (with-test-directory (directory)
      (let ((path (write-file (merge-pathnames "init.lisp" directory)
                              "(defun panel-groups () (list \"1\" \"2\"))
(set-default-layout :master :master-count (length (panel-groups)))
(define-key \"Super+q\" (quit))")))
        (rattoon.init:load-config compositor path)
        (ok (= 2 (rattoon:master-count
                  (rattoon:workspace-layout (rattoon:workspace-named "1" compositor))))
            "a computed count reaches the setter")
        (ok (find-symbol "PANEL-GROUPS" :rattoon-user)
            "a definition the file made stays in the image")
        (ok (kb:binding-for (cf:compositor-keybindings compositor)
                            "q" input:+modifier-mod4+)
            "and a key is in the table")))))

(deftest a-file-may-mix-setters-and-its-own-code
  (with-rattoon-session (compositor)
    (with-test-directory (directory)
      (let ((path (write-file (merge-pathnames "init.lisp" directory)
                              "(defun choose-layout ()
  (if t :dwindle :master))
(when t
  (set-default-layout (choose-layout)))
(loop for group in '((\"2\" . :floating) (\"3\" . :master))
      do (set-workspace-layout (car group) (cdr group)))")))
        (rattoon.init:load-config compositor path)
        (ok (eq :dwindle
                (rattoon:layout-name
                 (rattoon:workspace-layout (rattoon:workspace-named "1" compositor))))
            "a setter takes the value its code computed")
        (ok (eq :floating
                (rattoon:layout-name
                 (rattoon:workspace-layout (rattoon:workspace-named "2" compositor))))
            "and a loop may call a setter more than once")))))

(deftest a-load-that-signals-is-a-config-error
  (with-rattoon-session (compositor)
    (with-test-directory (directory)
      (let* ((path (write-file (merge-pathnames "init.lisp" directory)
                               "(set-default-layout :master)
(error \"this form broke\")"))
             (rattoon.init:*debug-config* nil))
        (handler-case
            (progn (rattoon.init:load-config compositor path)
                   (ok nil "a form that signals must not load quietly"))
          (rattoon:config-error (condition)
            (ok (string= (namestring path) (rattoon:config-error-file condition))
                "the report names the file")
            (ok (search "this form broke" (rattoon:config-error-detail condition))
                "and what went wrong")))))))

(deftest debug-config-lets-the-condition-through
  (with-rattoon-session (compositor)
    (with-test-directory (directory)
      (let* ((path (write-file (merge-pathnames "init.lisp" directory)
                               "(error \"raw condition\")"))
             (rattoon.init:*debug-config* t))
        (handler-case
            (progn (rattoon.init:load-config compositor path)
                   (ok nil "the condition must not be swallowed"))
          (rattoon:config-error (condition)
            (declare (ignore condition))
            (ok nil "a raw error is what the debugger needs"))
          (error (condition)
            (ok (search "raw condition" (format nil "~A" condition))
                "the original condition reaches the caller")))))))

(deftest a-check-loads-the-file-without-keeping-what-it-installed
  (with-test-directory (directory)
    (let ((path (write-file (merge-pathnames "init.lisp" directory)
                            "(set-default-layout :master :master-count 3)
(add-hook *startup-hook* (lambda (compositor) (declare (ignore compositor))))")))
      (clear-hooks)
      (multiple-value-bind (valid compositor) (rattoon.init:check-config path)
        (ok valid "a file that loads checks clean")
        (ok (= 3 (rattoon:master-count
                  (rattoon:workspace-layout (rattoon:workspace-named "1" compositor))))
            "the throwaway compositor has the configuration")
        (ok (null rattoon.init:*startup-hook*)
            "the hook the check installed is removed again")))))

(deftest check-config-refuses-a-file-that-signals
  (with-test-directory (directory)
    (let ((path (write-file (merge-pathnames "init.lisp" directory)
                            "(set-default-layout)")))
      (multiple-value-bind (valid condition) (rattoon.init:check-config path)
        (ok (not valid) "a malformed call is a failure")
        (ok (typep condition 'rattoon:config-error)
            "and the condition is a configuration error")))))

;;; ---------------------------------------------------------------------------
;;; Hooks
;;; ---------------------------------------------------------------------------

(deftest a-hook-keeps-its-functions-in-the-order-it-was-told
  (clear-hooks)
  (let ((calls '()))
    (flet ((first-hook () (push :first calls))
           (second-hook () (push :second calls)))
      (rattoon.init:add-hook 'rattoon.init:*window-mapped-hook* #'first-hook)
      (rattoon.init:add-hook 'rattoon.init:*window-mapped-hook* #'second-hook :append t)
      (ok (equal (list #'first-hook #'second-hook)
                 rattoon.init:*window-mapped-hook*))
      (rattoon.init:run-hooks 'rattoon.init:*window-mapped-hook*)
      (ok (equal '(:second :first) calls) "a hook runs front to back")
      ;; Adding the same function again replaces its old entry rather than adding a second
      ;; copy, so a reload cannot make a hook run twice.
      (rattoon.init:add-hook 'rattoon.init:*window-mapped-hook* #'first-hook)
      (ok (equal (list #'first-hook #'second-hook)
                 rattoon.init:*window-mapped-hook*)
          "a function is in a hook at most once")
      (rattoon.init:remove-hook 'rattoon.init:*window-mapped-hook* #'first-hook)
      (ok (equal (list #'second-hook) rattoon.init:*window-mapped-hook*))
      (setf calls nil)
      (rattoon.init:run-hooks rattoon.init:*window-mapped-hook*)
      (ok (equal '(:second) calls) "a hook value works as well as its symbol"))))

(deftest one-bad-hook-does-not-silence-the-others
  (clear-hooks)
  (let ((ran nil))
    (rattoon.init:add-hook 'rattoon.init:*startup-hook*
                           (lambda (compositor)
                             (declare (ignore compositor))
                             (error "this hook is broken")))
    (rattoon.init:add-hook 'rattoon.init:*startup-hook*
                           (lambda (compositor)
                             (declare (ignore compositor))
                             (setf ran t))
                           :append t)
    (ok (= 1 (rattoon.init:run-hooks 'rattoon.init:*startup-hook* nil))
        "the good hook ran and the broken one was reported")
    (ok ran)))

(deftest the-events-are-wired-to-their-hooks
  (ok (rattoon.init:advised-p 'cf:on-new-toplevel) "a window that maps")
  (ok (rattoon.init:advised-p 'cf:focus-surface) "a focus change")
  (ok (rattoon.init:advised-p 'rattoon:switch-workspace) "a group switch")
  (ok (rattoon.init:advised-p 'rattoon::workspace-remove-window) "a window that leaves"))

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
  (ok (rattoon.init:advised-p 'rattoon:switch-workspace)
      "the event wiring does advise it")
  (ok (documentation 'rattoon:switch-workspace 'function)
      "and the command still documents itself")
  (unwind-protect
       (progn
         (rattoon.init:advise 'advice-test-function :after (lambda (value) value))
         (ok (documentation 'advice-test-function 'function)
             "and so does one a file advises"))
    (rattoon.init:unadvise 'advice-test-function)))

(deftest advice-wraps-before-after-and-around
  (unwind-protect
       (let ((calls '()))
         (rattoon.init:advise 'advice-test-function :before
                              (lambda (value)
                                (push (list :before value) calls)))
         (rattoon.init:advise 'advice-test-function :after
                              (lambda (value)
                                (push (list :after value) calls)))
         (ok (= 2 (advice-test-function 1)) "the original's answer comes back")
         (ok (equal '((:after 1) (:before 1)) calls)
             "after runs after the original, before runs before it")
         (rattoon.init:advise 'advice-test-function :around
                              (lambda (original value)
                                (push :around calls)
                                (1+ (funcall original value))))
         (setf calls nil)
         (ok (= 3 (advice-test-function 1))
             "the around advice may change the answer")
         (ok (equal '((:after 1) :around (:before 1)) calls)
             "the around advice wrapped the whole run"))
    (rattoon.init:unadvise 'advice-test-function))
  (ok (not (rattoon.init:advised-p 'advice-test-function)))
  (ok (= 2 (advice-test-function 1)) "and the original is back"))

(deftest advice-replaces-the-same-position
  (unwind-protect
       (progn
         (rattoon.init:advise 'advice-test-function :after (lambda (value) value))
         (rattoon.init:advise 'advice-test-function :after (lambda (value) value))
         (ok (= 1 (length (gethash 'advice-test-function rattoon.init::*advice*)))
             "one piece per position, so a reload does not stack them"))
    (rattoon.init:unadvise 'advice-test-function))
  (ok (signals (rattoon.init:advise 'advice-test-function :sideways (lambda () nil)))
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
           (rattoon.init:*plugin-path* plugins))
      (clear-hooks)
      (ok (equal path (rattoon.init:load-plugin "hello")))
      (let ((symbol (find-symbol "HELLO" "RATTOON.PLUGIN/HELLO")))
        (ok symbol "the plugin's package exists")
        (ok (eq :from-the-plugin (funcall symbol)) "and its function is there")
        (ok (= 1 (length rattoon.init:*startup-hook*))
            "a plugin may add a hook like a configuration file"))
      (ok (signals (rattoon.init:load-plugin "no-such-plugin"))
          "a name that does not exist is an error, not a silence"))))

(deftest the-shipped-example-plugin-carries-a-layout
  ;; Example code nobody loads is code that stops compiling.  This loads the file a person
  ;; copies, from the system's own directory, and checks what it promises: a function in
  ;; its package, a hook, and a layout whose geometry is the policy's own arithmetic.
  (let* ((shipped (asdf:system-relative-pathname "rattoon" "config/plugins/"))
         (rattoon.init:*plugin-path* shipped)
         ;; The registry is a copy for this test: PLUGIN-UNLOAD keeps a layout by design,
         ;; and CYCLE-LAYOUT walks the image's registry, so a policy loaded here would
         ;; change the next test's cycling order.
         (rattoon::*layouts* (rattoon::copy-layout-registry)))
    (clear-hooks)
    (unwind-protect
         (progn
           (ok (probe-file (merge-pathnames "example.lisp" shipped))
               "the example plugin ships with the system")
           (ok (equal (truename (merge-pathnames "example.lisp" shipped))
                      (truename (rattoon.init:load-plugin "example")))
               "and loads from the system's own directory")
           (ok (fboundp (find-symbol "GREET" "RATTOON.PLUGIN/EXAMPLE"))
               "the function it defines is in its package")
           (ok (= 1 (length rattoon.init:*startup-hook*))
               "its startup hook is installed")
           (ok (member :centred (rattoon:layout-types))
               "define-layout put its policy in the registry")
           (ok (stringp (rattoon:layout-documentation :centred))
               "sorted with the policy's docstring")
           (let* ((layout (rattoon:make-layout :centred '(:gaps 0 :margin 0)))
                  (group (rattoon:make-workspace :name "1" :layout layout)))
             (ok (eq (find-class (find-symbol "CENTRED"
                                              (rattoon.init:plugin-package-name
                                               "example")))
                     (class-of layout))
                 "the registry builds the class the plugin defined")
             (rattoon:workspace-add-window group 'a)
             (rattoon:workspace-add-window group 'b)
             (rattoon:workspace-add-window group 'c)
             (ok (equal (list (list 0 0 800 400)
                              (list 0 400 400 200)
                              (list 400 400 400 200))
                        (mapcar #'rest
                                (rattoon:workspace-frame-rects group 0 0 800 600)))
                 "two thirds on top, the other two sharing the row beneath")))
      (rattoon.init:plugin-unload "example"))))

;;; ---------------------------------------------------------------------------
;;; A session, a reload, and the hooks that fire
;;; ---------------------------------------------------------------------------

(deftest a-session-runs-its-startup-hook
  (clear-hooks)
  (let ((started nil)
        (directory (make-test-directory)))
    (unwind-protect
         (progn
           (rattoon.init:add-hook 'rattoon.init:*startup-hook*
                                  (lambda (compositor) (setf started compositor)))
           (let ((session (rattoon:start :mode :headless :width 200 :height 150
                                         :display-name "rattoon-init-start"
                                         :runtime-dir directory
                                         :state-file nil :config-path nil)))
             (unwind-protect
                  (ok (eq (rattoon:session-compositor session) started)
                      "the hook saw the compositor the session started")
               (rattoon:stop session)))
           (clear-hooks))
      (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))))

(deftest a-window-maps-through-the-hook
  (clear-hooks)
  (with-rattoon-session (compositor)
    (let ((mapped nil))
      (rattoon.init:add-hook 'rattoon.init:*window-mapped-hook*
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
                                  "(set-default-layout :master :master-count 2)"))
           (let ((session (rattoon:start :mode :headless :width 400 :height 300
                                         :display-name "rattoon-init-reload"
                                         :runtime-dir directory
                                         :state-file nil :config-path path)))
             (unwind-protect
                  (let ((compositor (rattoon:session-compositor session)))
                    (ok (= 2 (rattoon:master-count
                              (rattoon:workspace-layout
                               (rattoon:current-workspace compositor))))
                        "the session started on the file's layout")
                    (rattoon.init:add-hook
                     'rattoon.init:*config-reloaded-hook*
                     (lambda (compositor file)
                       (declare (ignore compositor))
                       (setf reloaded file)))
                    (write-file path "(set-default-layout :master :master-count 4)")
                    (let ((result (rattoon:reload-config compositor)))
                      (ok (eq compositor result) "the reload returns the compositor")
                      (ok (equal (pathname path) reloaded) "and the hook saw the file")
                      (ok (= 4 (rattoon:master-count
                                (rattoon:workspace-layout
                                 (rattoon:current-workspace compositor))))
                          "the new layout is in force")))
               (rattoon:stop session)))
           (clear-hooks))
      (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))))

(deftest a-reload-that-does-not-validate-changes-nothing
  (clear-hooks)
  (let ((directory (make-test-directory))
        (path nil))
    (unwind-protect
         (progn
           (setf path (write-file (merge-pathnames "init.lisp" directory)
                                  "(set-default-layout :master :master-count 2)"))
           (let ((session (rattoon:start :mode :headless :width 400 :height 300
                                         :display-name "rattoon-init-bad-reload"
                                         :runtime-dir directory
                                         :state-file nil :config-path path)))
             (unwind-protect
                  (let ((compositor (rattoon:session-compositor session)))
                    (write-file path "(set-default-layout :master :master-count 2)\n(error \"bad file\")")
                    (ok (signals (rattoon:reload-config compositor)
                                 'rattoon:config-error)
                        "a bad file is refused")
                    (ok (= 2 (rattoon:master-count
                              (rattoon:workspace-layout
                               (rattoon:current-workspace compositor))))
                        "and the session keeps the configuration it had"))
               (rattoon:stop session))))
      (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))))

;;; ---------------------------------------------------------------------------
;;; Functions a configuration defines
;;;
;;; A binding's action is Lisp, so a file may define an ordinary function and call it
;;; from a key.  There is no registry between the definition and the call: the function's
;;; lambda list is the only check.

(deftest a-config-may-define-a-function-a-binding-calls
  (with-rattoon-session (compositor)
    (with-test-directory (directory)
      (let ((path (write-file
                   (merge-pathnames "init.lisp" directory)
                   "(defvar *volume-step* nil)
(defun volume-up (&optional (step 5))
  \"Raise the volume by STEP.\"
  (setf *volume-step* step))
(define-key \"XF86AudioRaiseVolume\" (volume-up))
(define-key \"XF86AudioLowerVolume\" (volume-up 3))")))
        (rattoon.init:load-config compositor path)
        (let ((raise (kb:binding-for (cf:compositor-keybindings compositor)
                                     "XF86AudioRaiseVolume" 0))
              (lower (kb:binding-for (cf:compositor-keybindings compositor)
                                     "XF86AudioLowerVolume" 0)))
          (ok raise "the first key is in the table")
          (ok lower "and the second")
          (ok (null (symbol-value (find-symbol "*VOLUME-STEP*" :rattoon-user))))
          (funcall (kb:keybinding-function raise))
          (ok (= 5 (symbol-value (find-symbol "*VOLUME-STEP*" :rattoon-user)))
              "calling it without the optional argument uses its default")
          (funcall (kb:keybinding-function lower))
          (ok (= 3 (symbol-value (find-symbol "*VOLUME-STEP*" :rattoon-user)))
              "and with it, the argument the binding wrote"))))))

(deftest a-binding-action-is-ordinary-lisp
  ;; There is no command registry to consult: the body is evaluated at key-press time,
  ;; so an argument the function refuses is refused by the function, not by a checker.
  (with-rattoon-session (compositor)
    (with-test-directory (directory)
      (let ((path (write-file (merge-pathnames "init.lisp" directory)
                              "(define-key \"Super+x\" (list :one :two))")))
        (rattoon.init:load-config compositor path)
        (let ((binding (kb:binding-for (cf:compositor-keybindings compositor)
                                       "x" input:+modifier-mod4+)))
          (ok (equal '(:one :two)
                     (funcall (kb:keybinding-function binding)))
              "the body runs when the key does"))))))

;;; ---------------------------------------------------------------------------
;;; A reload applies the sections that changed and nothing else
;;;
;;; The documentation promises that changing one binding does not rebuild the tree or
;;; restart the idle clock; the test compares the identity of the region and the group
;;; objects.

(deftest a-reload-that-changes-a-binding-does-not-rebuild-the-tree
  (with-test-directory (directory)
    (let ((path (write-file (merge-pathnames "init.lisp" directory)
                            "(define-key \"Super+a\" (quit))")))
      (with-rattoon-session (compositor :config-path path)
        (let* ((region (first (rattoon:output-regions (rattoon:focused-output compositor))))
               (groups (coerce (rattoon:region-groups region) 'list)))
          (write-file path "(define-key \"Super+b\" (quit))")
          (rattoon:reload-config compositor)
          (let ((new-region (first (rattoon:output-regions
                                    (rattoon:focused-output compositor)))))
            (ok (eq region new-region)
                "a binding-only reload keeps the region tree")
            (ok (equal groups (coerce (rattoon:region-groups new-region) 'list))
                "and the group objects in it")))))))

(deftest a-reload-that-changes-the-layout-applies-the-new-one
  (with-test-directory (directory)
    (let ((path (write-file (merge-pathnames "init.lisp" directory)
                            "(set-default-layout :dwindle)")))
      (with-rattoon-session (compositor :config-path path)
        (let* ((region (first (rattoon:output-regions (rattoon:focused-output compositor))))
               (group (first (coerce (rattoon:region-groups region) 'list))))
          (ok (eq :dwindle (rattoon:layout-name (rattoon:workspace-layout group)))
              "the session starts on the configured layout")
          (write-file path "(set-default-layout :master)")
          (rattoon:reload-config compositor)
          (ok (eq group (first (coerce (rattoon:region-groups
                                        (first (rattoon:output-regions
                                                (rattoon:focused-output compositor))))
                                       'list)))
              "the group is the object that was there")
          (ok (eq :master (rattoon:layout-name (rattoon:workspace-layout group)))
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
                            "(define-key \"Super+a\" (quit))")))
      (with-rattoon-session (compositor :config-path path)
        (ok (rattoon::compositor-config-watch-timer compositor)
            "a session with a configuration file watches it")
        (write-file path "(define-key \"Super+b\" (quit))")
        (setf (rattoon::compositor-config-watch-date compositor) 0)
        (ok (rattoon::poll-config-file compositor)
            "a changed file is noticed and applied")
        (ok (kb:binding-for (cf:compositor-keybindings compositor)
                            "b" input:+modifier-mod4+)
            "with the binding the new file names")
        (ok (null (rattoon::poll-config-file compositor))
            "and the same date is not applied twice")))))

(deftest a-broken-configuration-on-disk-keeps-the-session-and-is-reported-once
  (with-test-directory (directory)
    (let ((path (write-file (merge-pathnames "init.lisp" directory)
                            "(define-key \"Super+a\" (quit))")))
      (with-rattoon-session (compositor :config-path path)
        (write-file path "(define-key")
        (setf (rattoon::compositor-config-watch-date compositor) 0)
        (ok (null (rattoon::poll-config-file compositor))
            "a file that does not load is refused")
        (ok (rattoon:current-workspace compositor)
            "and the session is still running")
        (ok (equal (pathname path) (rattoon:compositor-config-file compositor))
            "with the same configuration file")
        (ok (null (rattoon::poll-config-file compositor))
            "the refusal is not retried until the file changes again")))))

(deftest sighup-reloads-the-configuration
  (with-test-directory (directory)
    (let ((path (write-file (merge-pathnames "init.lisp" directory)
                            "(define-key \"Super+a\" (quit))")))
      (with-rattoon-session (compositor :config-path path)
        (write-file path "(define-key \"Super+b\" (quit))")
        (ok (rattoon::reload-on-sighup compositor)
            "SIGHUP applies the file")
        (ok (kb:binding-for (cf:compositor-keybindings compositor)
                            "b" input:+modifier-mod4+)
            "and the session runs the new binding")))))

;;; ---------------------------------------------------------------------------
;;; Unloading a plugin, and a reload that does not duplicate its hooks
;;;
;;; A plugin installs hooks and advice under its own package, which is what lets an unload
;;; remove exactly those; the hooks a reload installs are new function objects, so they
;;; belong to a fresh generation and the previous generation is removed.

(deftest a-plugin-can-be-unloaded
  (with-test-directory (directory)
    (write-file (merge-pathnames "poked.lisp" directory)
                "(defvar *pokes* 0)
(defun poke ()
  \"Poke once.\"
  (incf *pokes*))
(add-hook *startup-hook*
          (lambda (compositor) (declare (ignore compositor)) (incf *pokes*)))
(advise 'rattoon:parse-colour :after
        (lambda (&rest arguments) (declare (ignore arguments)) (incf *pokes*)))")
    (let* ((rattoon.init:*plugin-path* directory)
           (package (progn (rattoon.init:load-plugin "poked")
                           (find-package "RATTOON.PLUGIN/POKED")))
           (pokes (find-symbol "*POKES*" package))
           (poke (symbol-function (find-symbol "POKE" package))))
      (ok (fboundp (find-symbol "POKE" package))
          "the plugin's function is in its package")
      (ok (= 1 (length rattoon.init:*startup-hook*))
          "and its hook is installed")
      (funcall poke)
      (rattoon:parse-colour "#ffffff")
      (ok (= 2 (symbol-value pokes))
          "the function and the advice both ran")
      (ok (rattoon.init:plugin-unload "poked")
          "the plugin unloads")
      (ok (null rattoon.init:*startup-hook*)
          "its hook is gone")
      (rattoon:parse-colour "#ffffff")
      (ok (= 2 (symbol-value pokes))
          "and its advice no longer runs")
      (ok (null (find-package "RATTOON.PLUGIN/POKED"))
          "the package is deleted")
      (ok (signals (rattoon.init:plugin-unload "poked"))
          "unloading it twice is an error"))))

(deftest a-reload-does-not-duplicate-the-configuration-s-hooks
  (with-test-directory (directory)
    (let ((path (write-file
                 (merge-pathnames "init.lisp" directory)
                 "(add-hook *startup-hook*
          (lambda (compositor) (declare (ignore compositor))))")))
      (with-rattoon-session (compositor :config-path path)
        (ok (= 1 (length rattoon.init:*startup-hook*))
            "the file's hook is installed once")
        (rattoon:reload-config compositor)
        (ok (= 1 (length rattoon.init:*startup-hook*))
            "and a reload replaces it rather than adding a second copy")))))

;;; ---------------------------------------------------------------------------
;;; The shipped default configuration, and checking a file that is code
;;;

(deftest the-shipped-configuration-loads
  (with-rattoon-session (compositor)
    (let ((rattoon:*session* (make-instance 'rattoon:session :mode :drm
                                              :compositor compositor))
          (rattoon.init:*startup-hook* nil))
      (rattoon.init:load-config compositor (rattoon:system-config-file))
      (ok (> (length (kb:keybinding-table-bindings
                      (cf:compositor-keybindings compositor)))
             50)
          "the configuration rattoon ships loads and maps a desktop")
      (ok (kb:binding-for (cf:compositor-keybindings compositor)
                          "Return" input:+modifier-mod4+)
          "its terminal key is in the table")
      (ok (= 1 (rattoon:master-count
                (rattoon:workspace-layout (rattoon:workspace-named "1" compositor))))
          "and it arranges groups the way a desktop usually does"))))

(deftest check-config-loads-code-and-finds-a-file-that-signals
  (with-test-directory (directory)
    (let ((path (write-file (merge-pathnames "init.lisp" directory)
                            "(defvar *terminal* '(\"kitty\"))
(defun launch (&rest words)
  (apply 'spawn words))
(define-key \"Super+Return\" (launch \"kitty\"))
(set-default-layout :dwindle)")))
      (multiple-value-bind (valid compositor) (rattoon.init:check-config path)
        (ok valid "a file with definitions loads")
        (ok (fboundp (find-symbol "LAUNCH" :rattoon-user))
            "and the check leaves the definition it evaluated")
        (ok (eq :dwindle
                (rattoon:layout-name
                 (rattoon:workspace-layout
                  (rattoon:workspace-named "1" compositor))))
            "the throwaway compositor has the configured layout")))
    (let ((path (write-file (merge-pathnames "mistyped.lisp" directory)
                            "(set-default-layout)")))
      (multiple-value-bind (valid condition) (rattoon.init:check-config path)
        (ok (not valid) "a malformed call fails the check")
        (ok (typep condition 'rattoon:config-error) "as a configuration error")))))

(deftest the-user-file-wins-over-the-system-one
  (with-test-directory (directory)
    (let ((rattoon:*system-config-file* (rattoon:system-config-file)))
      (ok (string= (namestring (rattoon:system-config-file))
                   (namestring (rattoon:config-file-for-start :config-home directory)))
          "with no user file the system default is the starting point")
      (let ((user (write-file (merge-pathnames "rattoon/init.lisp" directory)
                              "(set-default-layout :master)")))
        (ok (equal (pathname user)
                   (rattoon:config-file-for-start :config-home directory))
            "and a user file replaces it")))))

(deftest spawn-runs-a-program-through-the-session-s-environment
  (let* ((recorded nil)
         (rattoon:*spawner* (lambda (&rest arguments)
                              (setf recorded arguments)
                              :fake-process)))
    (ok (eq :fake-process (rattoon:spawn "kitty" "-e" "htop"))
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
    (ok (eq :fake-process (rattoon:spawn-command '("kitty" "-e" "htop")))
        "the SPAWN command takes a list of words")))

(deftest a-spawned-program-is-told-to-speak-wayland
  ;; The setter's variables are the session's, not the image's: SPAWN puts the words in
  ;; the child's environment and leaves this process alone (D212).
  (with-rattoon-session (compositor :config-path nil)
    (with-test-directory (directory)
      (let* ((recorded nil)
             (rattoon:*spawner* (lambda (&rest arguments)
                                  (setf recorded arguments)
                                  :fake-process))
             (path (write-file (merge-pathnames "env.lisp" directory)
                               "(set-environment-variables \"RATTOON_TEST_TOOLKIT\" \"wayland\"
                                                    \"QT_QPA_PLATFORM\" \"wayland;xcb\")")))
        (rattoon.init:load-config compositor path)
        (ok (rattoon:spawn "kitty") "the program starts")
        (let ((command (first recorded)))
          (ok (member "RATTOON_TEST_TOOLKIT=wayland" command :test #'string=)
              "the setter's first variable is in the child's environment")
          (ok (member "QT_QPA_PLATFORM=wayland;xcb" command :test #'string=)
              "and so is the second")
          (ok (some (lambda (word) (search "WAYLAND_DISPLAY=" word)) command)
              "with the session's own WAYLAND_DISPLAY still there")
          (ok (null (uiop:getenv "RATTOON_TEST_TOOLKIT"))
              "and this image's own environment untouched"))))))

(deftest a-program-is-found-on-path
  (ok (rattoon:program-found-p "sh") "sh is on PATH")
  (ok (rattoon:program-found-p "/bin/sh") "and a path is probed as it is")
  (ok (not (rattoon:program-found-p "no-such-program-exists-here")))
  (ok (not (rattoon:program-found-p "/nonexistent/program"))))

(deftest the-shipped-configuration-maps-a-desktop-s-keys
  ;; This file is also what a session with no user file reads, so its map is the
  ;; compositor's out-of-the-box one: focus and move by direction, groups by number and
  ;; by step, group management, layout choice, and the window and session commands.
  ;; The prefix comes from SESSION-MODE (D236), so a TTY session is simulated by binding
  ;; *SESSION* to one: a headless fixture has no keyboard and takes Alt.
  (with-rattoon-session (compositor)
    (let ((rattoon:*session* (make-instance 'rattoon:session :mode :drm
                                              :compositor compositor))
          (rattoon.init:*startup-hook* nil))
      (rattoon.init:load-config compositor (rattoon:system-config-file))
      (let ((mod4 input:+modifier-mod4+)
            (mod1 input:+modifier-mod1+)
            (shift input:+modifier-shift+)
            (table (cf:compositor-keybindings compositor)))
        (labels ((key (name &optional (modifiers mod4))
                   (kb:binding-for table name modifiers))
                 (description (name &optional (modifiers mod4))
                   (let ((binding (key name modifiers)))
                     (and binding (kb:keybinding-description binding)))))
          (ok (string= "focus-window" (description "Left"))
              "an arrow focuses the window that way")
          (ok (string= "move-window" (description "Left" (logior mod4 shift)))
              "and shift with it moves this window there")
          (ok (string= "move-floating" (description "Left" (logior mod4 mod1)))
              "Super and Alt nudge a floating window instead")
          (ok (string= "resize-floating"
                       (description "Left" (logior mod4 mod1 shift)))
              "and with shift resizes from that edge")
          (ok (string= "focus-window" (description "l"))
              "the vim row does the same")
          (ok (string= "move-window" (description "k" (logior mod4 shift)))
              "Shift with a vim key moves as well")
          (ok (string= "focus-next-window" (description "Tab"))
              "tab walks the windows in layout order")
          (ok (string= "show-group" (description "2"))
              "a digit shows a group")
          (ok (string= "move-to-group" (description "2" (logior mod4 shift)))
              "and shift files the focused window into it")
          (ok (string= "switch-workspace" (description "bracketleft"))
              "a bracket steps back a group")
          (ok (string= "move-window-to-workspace"
                       (description "bracketright" (logior mod4 shift)))
              "and with shift takes the window a group forward")
          (ok (string= "create-workspace" (description "n" (logior mod4 shift)))
              "shift with n makes a group")
          (ok (string= "delete-workspace" (description "c" (logior mod4 shift)))
              "and shift with c deletes an empty one")
          (ok (string= "cycle-layout" (description "t")) "t cycles the layout")
          (ok (string= "lock-now" (description "Escape")) "escape locks the session")
          (ok (string= "close-window" (description "q")) "q closes the focused window")
          (ok (string= "scratchpad-toggle" (description "minus"))
              "minus shows the scratchpad")
          (ok (= 9 (length (remove-if-not
                            (lambda (binding)
                              (let ((key (kb:keybinding-key binding)))
                                (and (plusp (length key))
                                     (digit-char-p (char key 0))
                                     (= mod4 (kb:keybinding-modifiers binding)))))
                            (kb:keybinding-table-bindings table))))
              "nine digits show nine groups")
          (ok (= 9 (length (remove-if-not
                            (lambda (binding)
                              (let ((key (kb:keybinding-key binding)))
                                (and (plusp (length key))
                                     (digit-char-p (char key 0))
                                     (= (logior mod4 shift)
                                        (kb:keybinding-modifiers binding)))))
                            (kb:keybinding-table-bindings table))))
              "and nine more file a window into them"))))))

(deftest the-shipped-configuration-takes-alt-and-ctrl-when-it-is-nested
  ;; A nested session runs inside a compositor that already holds Super and does not pass
  ;; it down, so the same file must answer on Alt (D236).  The floating layer cannot take
  ;; Alt twice, so it uses Ctrl there: Alt+arrow still focuses, Alt+Shift+arrow still
  ;; moves the window, and Alt+Ctrl+arrow is the nudge.
  (with-rattoon-session (compositor)
    (let ((rattoon:*session* (make-instance 'rattoon:session :mode :nested
                                              :compositor compositor))
          (rattoon.init:*startup-hook* nil))
      (rattoon.init:load-config compositor (rattoon:system-config-file))
      (let ((mod4 input:+modifier-mod4+)
            (mod1 input:+modifier-mod1+)
            (ctrl input:+modifier-control+)
            (shift input:+modifier-shift+)
            (table (cf:compositor-keybindings compositor)))
        (labels ((description (name &optional (modifiers mod1))
                   (let ((binding (kb:binding-for table name modifiers)))
                     (and binding (kb:keybinding-description binding)))))
          (ok (string= "focus-window" (description "Left"))
              "an arrow focuses the window that way on Alt")
          (ok (string= "move-window" (description "Left" (logior mod1 shift)))
              "and shift with it moves this window there")
          (ok (string= "move-floating" (description "Left" (logior mod1 ctrl)))
              "Alt and Ctrl nudge a floating window, not Alt twice")
          (ok (string= "resize-floating"
                       (description "Left" (logior mod1 ctrl shift)))
              "and with shift resizes from that edge")
          (ok (null (kb:binding-for table "Left" mod4))
              "nothing is left on Super, which the parent would not deliver")
          (ok (string= "kill-window" (description "q" (logior mod1 shift)))
              "Alt+Shift+q still ends the focused client's connection")
          (ok (string= "quit" (description "Escape" (logior mod1 shift)))
              "and with Alt+Shift+Escape, while Alt+Escape still locks")
          (ok (string= "lock-now" (description "Escape"))
              "Alt+Escape is the lock"))))))
