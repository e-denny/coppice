;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; Configuration: Lisp loaded into the running image, and the setters it calls.
;;;;
;;;; There is no schema and no configuration object.  A test loads a file into a headless
;;;; compositor and reads the compositor: the key table, the layouts on its groups, the
;;;; region tree, the rules and the session settings.  A load that signals is reported by
;;;; the loader, and a later load replaces what the previous one installed.

(in-package #:cl-user)

(defpackage #:wayland.test.config
  (:use #:cl #:rove)
  (:local-nicknames (#:srv #:wayland.server)
                    (#:scene #:cf.scene)
                    (#:kb #:cf.keybindings)
                    (#:input #:cf.input)
                    (#:cf #:cf)
                    (#:reactor #:wayland.reactor)
                    (#:cfg #:rattoon.config))
  (:documentation
   "Tests for rattoon's configuration: loading a Lisp file into a compositor."))

(in-package #:wayland.test.config)

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;; ---------------------------------------------------------------------------

(defvar *directory-counter* 0)

(defun make-test-directory ()
  (let ((path (format nil "/tmp/cl-wayland-config-test-~D-~D/"
                      (get-universal-time) (incf *directory-counter*))))
    (ensure-directories-exist path)
    (wayland.ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

(defmacro with-directory ((directory) &body body)
  `(let ((,directory (make-test-directory)))
     (unwind-protect (locally ,@body)
       (ignore-errors (uiop:delete-directory-tree (pathname ,directory)
                                                  :validate t)))))

(defun write-config (directory text &key (name "init.lisp"))
  "Write TEXT as a configuration file in DIRECTORY and return its pathname."
  (let ((path (merge-pathnames name directory)))
    (with-open-file (stream path :direction :output :if-exists :supersede
                                 :if-does-not-exist :create)
      (write-string text stream))
    path))

(defun load-text (compositor text)
  "Write TEXT to a private file, load it into COMPOSITOR, and return COMPOSITOR."
  (with-directory (directory)
    (rattoon.init:load-config compositor (write-config directory text))))

(defun load-fails (compositor text)
  "Load TEXT into COMPOSITOR and return the CONFIG-ERROR it signals."
  (with-directory (directory)
    (handler-case
        (progn (rattoon.init:load-config compositor (write-config directory text))
               (error "expected ~S to be refused" text))
      (rattoon:config-error (condition) condition))))

(defmacro with-compositor ((compositor) &body body)
  "Run BODY against a headless rattoon session with no state and no config file."
  (let ((directory (gensym "DIRECTORY"))
        (session (gensym "SESSION")))
    `(let ((,directory (make-test-directory))
           (srv:*log-level* :warn))
       (unwind-protect
            (let* ((,session (rattoon:start :mode :headless
                                            :width 800 :height 600
                                            :workspace-count 3
                                            :display-name "rattoon-config-test"
                                            :runtime-dir ,directory
                                            :state-file nil
                                            :config-path nil))
                   (,compositor (rattoon:session-compositor ,session)))
              (unwind-protect (locally ,@body)
                (rattoon:stop ,session)))
         (ignore-errors (uiop:delete-directory-tree (pathname ,directory)
                                                    :validate t))))))

(defun binding-for (compositor key modifiers)
  (kb:binding-for (cf:compositor-keybindings compositor) key modifiers))

;;; ---------------------------------------------------------------------------
;;; A file is Lisp
;;; ---------------------------------------------------------------------------

(deftest a-configuration-file-is-evaluated-as-lisp
  (with-compositor (compositor)
    (load-text compositor "
(defun panel-groups () (list \"1\" \"2\"))
(set-default-layout :master :master-count (length (panel-groups)))
(loop for group in (panel-groups)
      do (set-workspace-layout group :dwindle))
(define-key \"Super+q\" (kill-window))")
    (ok (= 2 (rattoon:master-count
              (rattoon:workspace-layout (rattoon:workspace-named "3" compositor))))
        "a computed value reaches the setter")
    (ok (eq :dwindle
            (rattoon:layout-name
             (rattoon:workspace-layout (rattoon:workspace-named "1" compositor))))
        "a loop can call a setter more than once")
    (ok (find-symbol "PANEL-GROUPS" :rattoon-user)
        "a definition the file made stays in the image")))

(deftest a-file-may-define-a-function-a-binding-calls
  (with-compositor (compositor)
    (load-text compositor "
(defvar *opened* nil)
(defun open-terminal () (setf *opened* :yes))
(define-key \"Super+Return\" (open-terminal))")
    (let ((binding (binding-for compositor "Return"
                                input:+modifier-mod4+)))
      (ok binding "the key is in the table")
      (ok (functionp (kb:keybinding-function binding)))
      (funcall (kb:keybinding-function binding))
      (ok (eq :yes (symbol-value (find-symbol "*OPENED*" :rattoon-user)))
          "and the function runs when the key does"))))

(deftest a-load-that-signals-is-a-config-error
  (with-compositor (compositor)
    (let ((condition (load-fails compositor
                                 "(set-default-layout :master)
(error \"this form broke\")")))
      (ok (search "this form broke" (rattoon:config-error-detail condition))
          "the condition says what went wrong")
      (ok (search "init.lisp" (rattoon:config-error-file condition))
          "and names the file"))))

(deftest a-check-loads-the-file-without-starting-a-session
  (with-directory (directory)
    (let ((good (write-config directory
                              "(set-default-layout :master :master-count 3)
(define-key \"Super+q\" (quit))"
                              :name "good.lisp"))
          (bad (write-config directory "(set-default-layout)" :name "bad.lisp")))
      (multiple-value-bind (valid compositor) (rattoon.init:check-config good)
        (ok valid "a file that loads is a valid configuration")
        (ok (typep compositor 'rattoon:rattoon-compositor)
            "the check evaluated it against a throwaway compositor"))
      (multiple-value-bind (valid condition) (rattoon.init:check-config bad)
        (ok (not valid) "a file that signals is not valid")
        (ok (typep condition 'rattoon:config-error) "and the error is reported"))
      (ok (null rattoon:*session*) "checking starts no user session"))))

;;; ---------------------------------------------------------------------------
;;; The setters
;;; ---------------------------------------------------------------------------

(deftest the-layout-setters-change-the-groups
  (with-compositor (compositor)
    (load-text compositor
               "(set-default-layout :master :master-count 2 :master-ratio 1/2)
(set-workspace-layout \"2\" :scrolling :extent-presets '(1/3 1/2 1))")
    (ok (= 2 (rattoon:master-count
              (rattoon:workspace-layout (rattoon:workspace-named "1" compositor))))
        "the default layout is on the first group")
    (ok (eq :scrolling
            (rattoon:layout-name
             (rattoon:workspace-layout (rattoon:workspace-named "2" compositor))))
        "and the named group has its own")
    (ok (equal '(1/3 1/2 1)
               (rattoon:scrolling-extent-presets
                (rattoon:workspace-layout (rattoon:workspace-named "2" compositor))))
        "with the column presets it named")))

(deftest a-workspace-layout-called-again-replaces-the-first
  (with-compositor (compositor)
    (load-text compositor
               "(set-workspace-layout \"2\" :master)
(set-workspace-layout \"2\" :dwindle)")
    (ok (eq :dwindle
            (rattoon:layout-name
             (rattoon:workspace-layout (rattoon:workspace-named "2" compositor))))
        "the later call is the one in force")))

(deftest define-region-describes-a-leaf
  (with-compositor (compositor)
    (load-text compositor
               "(define-region \"left\" :groups '(\"code\" \"web\")
                    :layout :dwindle :gaps 4)")
    (let ((region (rattoon:region-named "left" compositor)))
      (ok region "the region is in the tree")
      (ok (equal '("code" "web")
                 (map 'list #'rattoon:workspace-name
                      (rattoon:region-groups region)))
          "with the group names it named")
      (ok (eq :desktops (rattoon:region-grouping region)))
      (ok (eq :fixed (rattoon:region-lifecycle region)))
      (ok (= 4 (rattoon:layout-gap (rattoon:workspace-layout
                                    (rattoon:region-group region "code"))))
          "and the region's layout on each group"))))

(deftest a-region-with-no-groups-gets-one-numbered-group
  (with-compositor (compositor)
    (load-text compositor "(define-region \"main\")")
    (ok (equal '("1")
               (map 'list #'rattoon:workspace-name
                    (rattoon:region-groups (rattoon:region-named "main" compositor)))))))

(deftest define-split-joins-two-regions
  (with-compositor (compositor)
    (load-text compositor
               "(define-region \"left\" :groups '(\"1\"))
(define-region \"right\" :groups '(\"1\"))
(define-split :row 1/2 \"left\" \"right\")")
    (let ((screens (rattoon:screens compositor)))
      (ok (= 2 (length screens)))
      (ok (string= "left" (rattoon:region-name (first screens))))
      (ok (string= "right" (rattoon:region-name (second screens))))
      (ok (equal '(0 0 400 600) (rattoon:region-rect (first screens))))
      (ok (equal '(400 0 400 600) (rattoon:region-rect (second screens)))))))

(deftest a-split-may-nest
  (with-compositor (compositor)
    (load-text compositor
               "(define-region \"left\" :groups '(\"1\"))
(define-region \"top\" :groups '(\"1\"))
(define-region \"bottom\" :groups '(\"1\"))
(define-split :row 1/2 \"left\" (split :column 1/2 \"top\" \"bottom\"))")
    (let* ((tree (first (rattoon:output-regions (rattoon:focused-output compositor))))
           (right (rattoon:region-second tree)))
      (ok (string= "left" (rattoon:region-name (rattoon:region-first tree))))
      (ok (typep right 'rattoon:region-split)
          "the second side is a split of its own")
      (ok (string= "top" (rattoon:region-name (rattoon:region-first right))))
      (ok (string= "bottom" (rattoon:region-name (rattoon:region-second right)))))))

(deftest set-group-layout-gives-a-group-its-own-layout
  (with-compositor (compositor)
    (load-text compositor
               "(define-region \"left\" :groups '(\"1\" \"2\"))
(set-group-layout \"left\" \"2\" :layout :master :master-count 3)")
    (let ((region (rattoon:region-named "left" compositor)))
      (ok (= 3 (rattoon:master-count
                (rattoon:workspace-layout (rattoon:region-group region "2"))))
          "the named group has its own master count")
      (ok (= 1 (rattoon:master-count
                (rattoon:workspace-layout (rattoon:region-group region "1"))))
          "and its neighbour keeps the default"))))

(deftest an-output-has-its-own-regions
  (with-compositor (compositor)
    (load-text compositor
               "(configure-output \"output-1\" :mode \"640x480\" :scale 1)
(define-region \"main\" :output \"output-1\" :groups '(\"1\" \"2\"))")
    (ok (= 640 (rattoon:output-width (rattoon:focused-output compositor)))
        "the mode resized the output")
    (ok (string= "main"
                 (rattoon:region-name
                  (first (rattoon:output-regions (rattoon:focused-output compositor)))))
        "and the region is the output's tree")))

(deftest decoration-colours-are-converted
  (with-compositor (compositor)
    (load-text compositor
               "(set-decoration :border-width 3 :border-active \"#ff0000\"
                                :client-side t)")
    (ok (= 3 (rattoon:decoration-border-width (rattoon:compositor-decoration compositor))))
    (ok (= #xFFFF0000 (rattoon:decoration-border-active
                       (rattoon:compositor-decoration compositor)))
        "a colour string becomes the renderer's premultiplied value")
    (ok (eq t (rattoon:compositor-client-side-decorations compositor)))))

(deftest the-session-setters-are-kept
  (with-compositor (compositor)
    (load-text compositor
               "(set-gaps :width 8 :margin 12)
(set-idle-policy :timeout 300 :blank 600 :lock-command '(\"swaylock\" \"-c\" \"101010\"))
(set-keyboard :layout \"us\" :variant \"colemak\" :options '(\"compose:ralt\" \"caps:escape\"))
(set-pointer :accel-speed 0.2 :natural-scroll t)
(set-cursor :size 24 :theme \"Adwaita\")
(set-drag-modifier :alt)")
    (ok (= 8 (rattoon:compositor-gaps compositor)))
    (ok (= 12 (rattoon:compositor-margin compositor)))
    (ok (= 300d0 (cf:compositor-idle-timeout compositor)))
    (ok (equal '("swaylock" "-c" "101010")
               (rattoon:compositor-lock-command compositor)))
    (ok (= 0.2 (getf (cf:compositor-pointer-settings compositor) :accel-speed)))
    (ok (= 24 (rattoon:compositor-cursor-size compositor)))
    (ok (string= "Adwaita" (rattoon:compositor-cursor-theme compositor)))
    (ok (= input:+modifier-mod1+ (rattoon:compositor-drag-modifier compositor)))))

(deftest environment-variables-are-a-session-alist
  (with-compositor (compositor)
    (load-text compositor
               "(set-environment-variables \"MOZ_ENABLE_WAYLAND\" \"1\"
                                           \"GDK_BACKEND\" \"wayland\")")
    (ok (equal '(("MOZ_ENABLE_WAYLAND" . "1") ("GDK_BACKEND" . "wayland"))
               (rattoon:compositor-environment compositor)))))

(deftest window-rules-are-kept-in-order
  (with-compositor (compositor)
    (load-text compositor
               "(add-window-rule :app-id \"firefox\" :workspace \"2\")
(add-window-rule :title \"Picture-in-Picture\" :float t :size \"640x360\"
                 :decoration '(:border-width 0))")
    (let ((first (first (rattoon:compositor-rules compositor)))
          (second (second (rattoon:compositor-rules compositor))))
      (ok (string= "firefox" (getf first :app-id)))
      (ok (eq t (getf second :float)))
      (ok (equal '(640 360) (getf second :size))
          "a size written as a string becomes two numbers")
      (ok (equal '(:border-width 0) (getf second :decoration))
          "a rule's chrome overrides are their own plist"))))

(deftest layer-rules-are-kept
  (with-compositor (compositor)
    (load-text compositor
               "(add-layer-rule :namespace \"waybar\" :layer :top :hide t)
(add-layer-rule :namespace \"swaybg\" :layer :background)")
    (ok (= 2 (length (rattoon:compositor-layer-rules compositor))))
    (ok (eq :top (rattoon:layer-rule-layer compositor "waybar")))
    (ok (eq :background (rattoon:layer-rule-layer compositor "swaybg")))))

;;; ---------------------------------------------------------------------------
;;; Keys
;;; ---------------------------------------------------------------------------

(deftest define-key-records-the-key-and-the-action
  (with-compositor (compositor)
    (load-text compositor "(define-key \"Super+Shift+1\" (switch-workspace \"1\"))")
    (let ((binding (binding-for compositor "1"
                                (logior input:+modifier-mod4+ input:+modifier-shift+))))
      (ok binding "the key and its modifiers are in the table")
      (ok (string= "switch-workspace" (kb:keybinding-description binding))
          "the action's head names the description"))))

(deftest a-later-define-key-replaces-the-same-key
  (with-compositor (compositor)
    (load-text compositor
               "(define-key \"Super+q\" (close-window))
(define-key \"Super+q\" (kill-window))")
    (let ((bindings
            (remove-if-not (lambda (binding)
                             (and (string-equal "q" (kb:keybinding-key binding))
                                  (= input:+modifier-mod4+
                                     (kb:keybinding-modifiers binding))))
                           (kb:keybinding-table-bindings
                            (cf:compositor-keybindings compositor)))))
      (ok (= 1 (length bindings)))
      (ok (string= "kill-window" (kb:keybinding-description (first bindings)))
          "the later binding is the one in force"))))

(deftest an-unknown-modifier-is-refused
  (with-compositor (compositor)
    (let ((condition (load-fails compositor
                                 "(define-key \"Hyper+q\" (close-window))")))
      (ok (search "HYPER" (rattoon:config-error-detail condition) :test #'char-equal)))))

(deftest the-old-section-names-are-gone
  (dolist (name '("BIND" "ENV" "LAYOUT" "WORKSPACE-LAYOUT" "DECORATION"))
    (multiple-value-bind (symbol status) (find-symbol name :rattoon.config)
      (declare (ignore symbol))
      (ok (not (eq status :external))
          (format nil "~A is no longer a configuration form" name)))))

;;; ---------------------------------------------------------------------------
;;; Loading again
;;; ---------------------------------------------------------------------------

(deftest a-later-load-replaces-what-the-previous-one-installed
  (with-compositor (compositor)
    (load-text compositor
               "(define-key \"Super+a\" (quit))
(add-window-rule :app-id \"old\" :workspace \"2\")")
    (ok (binding-for compositor "a" input:+modifier-mod4+))
    (load-text compositor
               "(define-key \"Super+b\" (quit))
(add-window-rule :app-id \"new\" :workspace \"3\")")
    (ok (null (binding-for compositor "a" input:+modifier-mod4+))
        "the key the new file no longer binds is gone")
    (ok (binding-for compositor "b" input:+modifier-mod4+)
        "and the key it does bind is there")
    (ok (equal '("new")
               (mapcar (lambda (rule) (getf rule :app-id))
                       (rattoon:compositor-rules compositor)))
        "the rules are the new file's, not an accumulation")))

(deftest a-session-starts-with-its-config-applied
  (with-directory (directory)
    (let* ((path (write-config directory
                               "(set-default-layout :master :master-count 3)
(set-decoration :border-width 5 :bar :never)"))
           (srv:*log-level* :warn)
           (session (rattoon:start :mode :headless
                                   :width 400 :height 300
                                   :display-name "rattoon-config-start"
                                   :runtime-dir directory
                                   :state-file nil
                                   :config-path path)))
      (unwind-protect
           (let ((compositor (rattoon:session-compositor session)))
             (ok (= 3 (rattoon:master-count
                       (rattoon:workspace-layout
                        (rattoon:current-workspace compositor))))
                 "the session's workspaces carry the configured layout")
             (ok (= 5 (rattoon:decoration-border-width
                       (rattoon:compositor-decoration compositor)))
                 "and so does its frame decoration"))
        (rattoon:stop session)))))

(deftest a-bad-config-does-not-start-a-session
  (with-directory (directory)
    (let ((path (write-config directory "(set-default-layout)"))
          (srv:*log-level* :warn))
      (ok (signals (rattoon:start :mode :headless
                                  :width 400 :height 300
                                  :display-name "rattoon-config-bad"
                                  :runtime-dir directory
                                  :state-file nil
                                  :config-path path)
                   'rattoon:config-error)
          "a file that signals is refused before a session exists")
      (ok (null rattoon:*session*) "and no session was left behind"))))

(deftest check-config-reports-without-starting
  (with-directory (directory)
    (let ((good (write-config directory "(set-default-layout :master)" :name "good.lisp"))
          (bad (write-config directory "(set-default-layout)" :name "bad.lisp")))
      (ok (= 0 (rattoon:main (list "--check-config" (namestring good))))
          "a file that loads checks clean")
      (ok (= 1 (rattoon:main (list "--check-config" (namestring bad))))
          "a file that signals fails the check")
      (ok (= 1 (rattoon:main (list "--check-config"
                                    "/nonexistent/rattoon/init.lisp")))
          "an explicitly named file that does not exist fails the check")
      (ok (null rattoon:*session*) "and checking started no session"))))

(deftest quit-asks-the-loop-to-stop
  (with-compositor (compositor)
    (ok (rattoon:quit compositor) "quit answers true")
    (ok (reactor:stopped-p (srv:display-reactor
                            (cf:compositor-display compositor)))
        "and the reactor has been asked to stop")))
