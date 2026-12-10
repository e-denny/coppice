;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; Configuration: reading it as data, checking it, and applying it.
;;;;
;;;; The reader is tested on a file, because what matters about it is what it refuses
;;;; (#. and the rest of the dispatch macros, a file that is too big, a form that nests
;;;; too deep) and where it says so (the line a form starts on).  The schema is tested
;;;; on forms, because every error has to name what was wrong and what was probably
;;;; meant.  Applying is tested on a headless compositor, because the claim is about the
;;;; running model: the layouts the workspaces carry and the bindings the table answers
;;;; with.

(in-package #:cl-user)

(defpackage #:wayland.test.config
  (:use #:cl #:rove)
  (:local-nicknames (#:srv #:wayland.server)
                    (#:scene #:cf.scene)
                    (#:kb #:cf.keybindings)
                    (#:input #:cf.input)
                    (#:cf #:cf)
                    (#:reactor #:wayland.reactor)
                    (#:cfg #:coppice.config))
  (:documentation
   "Tests for coppice's configuration reader, the schema and application.

Each part is driven through the surface that makes its claim testable: the reader
through files, the schema through forms, and application through a headless session."))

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
  "Write TEXT as a configuration file in DIRECTORY and return its pathname.

NAME is the name of the file, INIT.LISP by default.  An existing file of that name
is replaced.  Returns the pathname of the file written."
  (let ((path (merge-pathnames name directory)))
    (with-open-file (stream path :direction :output :if-exists :supersede
                                 :if-does-not-exist :create)
      (write-string text stream))
    path))

(defun check-fails (text &key (known-workspaces nil) (hint nil))
  "Parse TEXT, require that it signals a CONFIG-ERROR, and return the condition.

TEXT is written to a private file that is removed afterwards.  KNOWN-WORKSPACES is
handed to COPPICE:PARSE-CONFIG as the group names the file may refer to, and
defaults to NIL, meaning no group name is checked.  When HINT is given, the
condition's hint must contain it, compared case-insensitively."
  (with-directory (directory)
    (let ((path (write-config directory text)))
      (handler-case
          (progn (coppice:parse-config path :known-workspaces known-workspaces)
                 (error "expected ~S to be refused" text))
        (coppice:config-error (condition)
          (when hint
            (ok (search hint (or (coppice:config-error-hint condition) "") :test #'char-equal)
                (format nil "the error names ~S, got ~S" hint
                        (coppice:config-error-hint condition))))
          condition)))))

(defun parse-text (text &key (known-workspaces '("1" "2" "3")))
  (with-directory (directory)
    (coppice:parse-config (write-config directory text)
                          :known-workspaces known-workspaces)))

(defmacro with-compositor ((compositor) &body body)
  "Run BODY against a headless coppice session with no state and no config file.

COMPOSITOR is a variable name, not a value; it is bound to the session's compositor.
The session is headless at 800 by 600 with three workspaces, keeps its runtime files
in a private directory, and the server's log level is set to :WARN.  The session is
stopped and the directory removed when BODY exits.  Returns the values of BODY."
  (let ((directory (gensym "DIRECTORY"))
        (session (gensym "SESSION")))
    `(let ((,directory (make-test-directory))
           (srv:*log-level* :warn))
       (unwind-protect
            (let* ((,session (coppice:start :mode :headless
                                            :width 800 :height 600
                                            :workspace-count 3
                                            :display-name "coppice-config-test"
                                            :runtime-dir ,directory
                                            :state-file nil
                                            :config-path nil))
                   (,compositor (coppice:session-compositor ,session)))
              (unwind-protect (locally ,@body)
                (coppice:stop ,session)))
         (ignore-errors (uiop:delete-directory-tree (pathname ,directory)
                                                    :validate t))))))

;;; ---------------------------------------------------------------------------
;;; The reader
;;; ---------------------------------------------------------------------------

(deftest the-reader-returns-forms-and-their-lines
  (with-directory (directory)
    (let ((path (write-config directory
                              ";; a comment
(layout :default :master)

(workspace-layout \"2\" :master :gaps 4)
")))
      (multiple-value-bind (forms lines) (cfg:read-config-file path)
        (ok (= 2 (length forms)) "two forms are read")
        (ok (equal '(2 4) lines)
            (format nil "the lines are the forms' own, got ~S" lines))
        (ok (string= "LAYOUT" (symbol-name (first (first forms))))
            "a form is data with its section name")))))

(deftest the-reader-refuses-reader-evaluation
  (check-fails "(layout :default :master :master-count #.(+ 1 2))"))

(deftest the-reader-refuses-the-other-dispatch-macros
  (check-fails "(layout :default :master :master-count #'foo)")
  (with-directory (directory)
    (let ((path (write-config directory "(layout :default :master :master-count 1)")))
      (multiple-value-bind (forms) (cfg:read-config-file path)
        (ok (= 1 (length forms)) "a plain file still reads")))))

(deftest the-reader-refuses-a-file-that-is-too-large
  (with-directory (directory)
    (let ((path (merge-pathnames "big.lisp" directory)))
      (with-open-file (stream path :direction :output :if-exists :supersede
                                   :if-does-not-exist :create)
        (dotimes (index (1+ (* 512 1024)))
          (declare (ignore index))
          (write-char #\Space stream)))
      (ok (signals (cfg:read-config-file path) 'coppice:config-error)
          "a file over the size cap is refused before it is read"))))

(deftest the-reader-refuses-a-form-that-nests-too-deep
  (with-directory (directory)
    (let ((path (write-config
                 directory
                 (concatenate 'string
                              (make-string 40 :initial-element #\()
                              (make-string 40 :initial-element #\))))))
      (ok (signals (cfg:read-config-file path) 'coppice:config-error)
          "forty levels of nesting is more than a configuration needs"))))

(deftest a-missing-file-is-a-configuration-error
  (ok (signals (cfg:read-config-file "/nonexistent/coppice/init.lisp")
               'coppice:config-error)
      "a path that does not exist is reported as such"))

;;; ---------------------------------------------------------------------------
;;; The schema
;;; ---------------------------------------------------------------------------

(deftest a-valid-file-becomes-a-config
  (let ((config (parse-text "(layout :default :master :master-count 2
                                    :master-ratio 0.5 :gaps 4)
(workspace-layout \"2\" :master :master-count 1)
(bind \"Super+Shift+1\" (switch-workspace \"1\"))")))
    (ok (equal '(:type :master :master-count 2 :master-ratio 0.5 :gaps 4)
               (coppice:config-default-layout config))
        "the default layout keeps the type and the values the file gave, and only those")
    (ok (equal '(("2" :type :master :master-count 1))
               (coppice:config-workspace-layouts config))
        "the workspace layout is keyed by the workspace's name, and its silence about
         spacing is silence rather than a zero")
    (ok (= 1 (length (coppice:config-bindings config)))
        "one binding was read")
    (let ((binding (first (coppice:config-bindings config))))
      (ok (string= "1" (coppice:config-binding-key binding))
          "the binding keeps the key name")
      (ok (= (logior input:+modifier-mod4+ input:+modifier-shift+)
             (coppice:config-binding-modifiers binding))
          "Super is mod4 and Shift is shift"))))

(deftest a-file-s-own-layout-name-is-checked
  ;; --check-config does not evaluate the file, but a DEFINE-LAYOUT form declares a policy
  ;; the check can read, the way DEFINE-COMMAND declares a command a binding may name.  The
  ;; name is registered for the length of the check only, so the running image's registry
  ;; is unchanged and a typo in the name is still refused.
  (with-directory (directory)
    (let* ((before (coppice:layout-types))
           (path (write-config
                  directory
                  "(defclass check-only-policy (coppice:layout) ())

(coppice:define-layout :check-only (options)
  \"A policy only this file has.\"
  (declare (ignore options))
  nil)

(layout :default :check-only :margin 8)
"))
           (config (coppice:parse-config path :allow-code t)))
      (ok (equal '(:type :check-only :margin 8)
                 (coppice:config-default-layout config))
          "the layout section is checked against the name the file declared")
      (ok (equal before (coppice:layout-types))
          "and the name lives only for the check")))
  (let ((condition (check-fails "(layout :default :never-defined-policy)")))
    (ok (eq :never-defined-policy (coppice:config-error-got condition))
        "a name no form declared is still an unknown layout type")))

(deftest an-unknown-section-names-the-ones-that-exist
  (let ((condition (check-fails "(layuot :default :master)")))
    (ok (search "LAYOUT" (or (coppice:config-error-hint condition) "") :test #'char-equal)
        (format nil "the hint suggests layout, got ~S" (coppice:config-error-hint condition)))
    (ok (= 1 (coppice:config-error-line condition))
        "the error carries the line")))

(deftest an-unknown-key-suggests-the-right-one
  (check-fails "(layout :default :master :master-cont 2)"
               :hint "MASTER-COUNT"))

(deftest a-wrong-type-is-refused-with-the-expected-type
  (let ((condition (check-fails "(layout :default :master :master-count two)")))
    (ok (search "positive integer" (coppice:config-error-detail condition)
                :test #'char-equal)
        "the message says what was expected")))

(deftest a-key-with-no-value-is-refused
  (check-fails "(layout :default :master :master-count)"))

(deftest an-unknown-modifier-is-refused
  (let ((condition (check-fails "(bind \"Hyper+a\" (quit))")))
    (ok (search "HYPER" (coppice:config-error-detail condition) :test #'char-equal)
        "the message names the modifier")))

(deftest an-unknown-command-is-refused
  (check-fails "(bind \"Super+a\" (explode))"))

(deftest a-command-with-the-wrong-arity-is-refused
  (check-fails "(bind \"Super+a\" (quit 1))"))

(deftest a-workspace-reference-is-checked-when-the-workspaces-are-known
  (check-fails "(workspace-layout \"9\" :master)" :known-workspaces '("1" "2"))
  (check-fails "(bind \"Super+a\" (switch-workspace \"9\"))"
               :known-workspaces '("1" "2"))
  (ok (parse-text "(workspace-layout \"9\" :master)" :known-workspaces nil)
      "without a session there are no workspace names to check against"))

(deftest the-same-binding-twice-is-refused
  (check-fails "(bind \"Super+a\" (quit))
(bind \"Super+A\" (focus-next-window))"))

(deftest the-default-layout-twice-is-refused
  (check-fails "(layout :default :master)
(layout :default :master :gaps 2)"))

(deftest the-schema-is-available-to-the-repl
  (let ((schema (coppice:config-schema)))
    (ok (find :layout schema :key #'first)
        "the layout section is in the schema")
    (ok (find :bind schema :key #'first)
        "and so is bind")))

;;; ---------------------------------------------------------------------------
;;; The commands a key map is made of
;;; ---------------------------------------------------------------------------

(deftest the-commands-a-group-key-map-needs-are-in-the-schema
  (let ((names (mapcar (lambda (command) (getf command :name)) (coppice:commands))))
    (dolist (name '("FOCUS-WINDOW" "MOVE-WINDOW" "MOVE-WINDOW-TO-WORKSPACE"
                    "CREATE-WORKSPACE" "DELETE-WORKSPACE" "SET-LAYOUT" "CYCLE-LAYOUT"))
      (ok (member name names :test #'string=)
          (format nil "~A is a command a binding may name" name)))))

(deftest a-direction-is-checked-against-the-directions-that-exist
  (ok (parse-text "(bind \"Super+Left\" (focus-window :direction :left))")
      "focus-window takes a screen direction")
  (ok (parse-text "(bind \"Super+Tab\" (focus-window :direction :next))")
      "as well as the layout order")
  (check-fails "(bind \"Super+x\" (focus-window :direction :sideways))" :hint "LEFT")
  (ok (parse-text "(bind \"Super+Shift+Left\" (move-window :direction :left))"))
  (check-fails "(bind \"Super+x\" (move-window :direction :next))")
  (check-fails "(bind \"Super+x\" (move-window :direction :sideways))" :hint "LEFT"))

(deftest a-group-command-takes-a-step-as-well-as-a-name
  (let ((known '("1" "2" "3")))
    (ok (parse-text "(bind \"Super+bracketright\" (switch-workspace :next))"
                    :known-workspaces known)
        "next is a group to switch to")
    (ok (parse-text "(bind \"Super+Shift+bracketleft\"
                          (move-window-to-workspace :previous :follow nil))"
                    :known-workspaces known)
        "and a group to file a window into")
    (check-fails "(bind \"Super+x\" (switch-workspace :sideways))"
                 :known-workspaces known)
    (ok (parse-text "(bind \"Super+5\" (switch-workspace 2))"
                    :known-workspaces known)
        "an index still names a group")))

(deftest the-group-and-layout-commands-take-their-options
  (ok (parse-text "(bind \"Super+Shift+n\" (create-workspace :name \"code\"))")
      "a new group may be named")
  (ok (parse-text "(bind \"Super+Shift+c\" (delete-workspace :workspace \"2\"))")
      "and a deleted one may be chosen")
  (ok (parse-text "(bind \"Super+t\" (cycle-layout :group \"2\"))")
      "a layout choice takes a group")
  (ok (parse-text "(bind \"Super+Shift+f\" (set-layout :floating))")
      "and naming a policy is a command")
  (check-fails "(bind \"Super+x\" (create-workspace :name))")
  (check-fails "(bind \"Super+x\" (delete-workspace :workspace 9))")
  (let ((condition (check-fails "(bind \"Super+x\" (set-layout :nope))")))
    (ok (search "layout" (coppice:config-error-detail condition) :test #'char-equal)
        "an unknown policy is called what it is")))

;;; ---------------------------------------------------------------------------
;;; Applying
;;; ---------------------------------------------------------------------------

(deftest applying-a-config-sets-layouts-and-bindings
  (with-compositor (compositor)
    (with-directory (directory)
    (let* ((path (write-config directory
                               "(layout :default :master :master-count 2 :master-ratio 0.5)
(workspace-layout \"2\" :master :master-count 1 :gaps 4)
(bind \"Alt+j\" (quit))"))
           (config (coppice:parse-config path
                                         :known-workspaces '("1" "2" "3"))))
      (coppice:apply-config compositor config)
      (let ((layout (coppice:workspace-layout (coppice:workspace-named "1" compositor))))
        (ok (= 2 (coppice:master-count layout))
            "workspace 1 gets the default layout")
        (ok (= 0 (coppice:layout-gap layout))
            "and its gap"))
      (let ((layout (coppice:workspace-layout (coppice:workspace-named "2" compositor))))
        (ok (= 1 (coppice:master-count layout))
            "workspace 2 gets its own master count")
        (ok (= 4 (coppice:layout-gap layout))
            "and its own gap"))
      (ok (eq config (coppice:current-config compositor))
          "the compositor reports the configuration it is running")
      (let ((binding (kb:binding-for (cf:compositor-keybindings compositor)
                                     "j" input:+modifier-mod1+)))
        (ok (and binding (string= "quit" (kb:keybinding-description binding)))
            "the config binding replaces the default Alt+j"))
      (coppice:apply-config compositor nil)
      (ok (= 1 (coppice:master-count
                (coppice:workspace-layout (coppice:workspace-named "1" compositor))))
          "applying no config restores the default layout")
      (let ((binding (kb:binding-for (cf:compositor-keybindings compositor)
                                     "j" input:+modifier-mod1+)))
        (ok (and binding (string= "focus next window"
                                  (kb:keybinding-description binding)))
            "and restores the default binding it had replaced"))))))

(deftest a-session-starts-with-its-config-applied
  (with-directory (directory)
    (let* ((path (write-config directory
                               "(layout :default :master :master-count 3)
(decoration :border-width 5 :bar :never)"))
           (srv:*log-level* :warn)
           (session (coppice:start :mode :headless
                                   :width 400 :height 300
                                   :display-name "coppice-config-start"
                                   :runtime-dir directory
                                   :state-file nil
                                   :config-path path)))
      (unwind-protect
           (let ((compositor (coppice:session-compositor session)))
             (ok (= 3 (coppice:master-count
                       (coppice:workspace-layout
                        (coppice:current-workspace compositor))))
                 "the session's workspaces carry the configured layout")
             (ok (= 5 (coppice:decoration-border-width
                       (coppice:compositor-decoration compositor)))
                 "and so does its frame decoration"))
        (coppice:stop session)))))

(deftest a-bad-config-does-not-start-a-session
  (with-directory (directory)
    (let* ((path (write-config directory "(layout :default :master :master-count 0)"))
           (srv:*log-level* :warn))
      (ok (signals (coppice:start :mode :headless
                                  :width 400 :height 300
                                  :display-name "coppice-config-bad"
                                  :runtime-dir directory
                                  :state-file nil
                                  :config-path path)
                   'coppice:config-error)
          "an invalid file is refused before a session exists")
      (ok (null coppice:*session*) "and no session was left behind"))))

(deftest check-config-reports-without-starting
  (with-directory (directory)
    (let ((good (write-config directory "(layout :default :master)" :name "good.lisp"))
          (bad (write-config directory "(layout :default :nope)" :name "bad.lisp")))
      (ok (= 0 (coppice:main (list "--check-config" (namestring good))))
          "a valid file checks clean")
      (ok (= 1 (coppice:main (list "--check-config" (namestring bad))))
          "an invalid file fails the check")
      (ok (= 1 (coppice:main (list "--check-config"
                                    "/nonexistent/coppice/init.lisp")))
          "an explicitly named file that does not exist fails the check")
      (ok (null coppice:*session*) "and checking started no session"))))


(deftest quit-asks-the-loop-to-stop
  (with-compositor (compositor)
    (ok (coppice:quit compositor) "quit answers true")
    (ok (reactor:stopped-p (srv:display-reactor
                            (cf:compositor-display compositor)))
        "and the reactor has been asked to stop")))

;;; ---------------------------------------------------------------------------
;;; Regions, splits and groups
;;; ---------------------------------------------------------------------------

(deftest a-region-section-describes-a-leaf
  (let* ((config (parse-text "(region :left :grouping :desktops :lifecycle :dynamic
                                     :minimum 2 :groups (\"code\" \"web\")
                                     :layout :dwindle :gaps 8)"))
         (region (first (coppice:config-regions config))))
    (ok (string= "left" (getf region :name))
        "a keyword, a symbol and a string are the same region name")
    (ok (eq :desktops (getf region :grouping)))
    (ok (eq :dynamic (getf region :lifecycle)))
    (ok (= 2 (getf region :minimum)))
    (ok (equal '("code" "web") (getf region :group-names)))
    (ok (equal '(:type :dwindle :gaps 8) (getf region :spec))
        "the spec is what the file wrote: the session's margin is added when it is built")
    (ok (equal '(:kind :region :name "left") (coppice:config-region-tree config))
        "a lone region fills the screen")))

(deftest a-region-numbers-its-groups-when-the-file-is-silent
  (let* ((config (parse-text "(region main :workspace-count 3)"))
         (region (first (coppice:config-regions config))))
    (ok (equal '("1" "2" "3") (getf region :group-names)))
    (ok (= 1 (getf region :minimum)) "the minimum defaults to one group")
    (ok (null (getf region :spec)) "a region with no layout uses the default")
    (let* ((one (parse-text "(region main)")))
      (ok (equal '("1") (getf (first (coppice:config-regions one)) :group-names))
          "a region with nothing said has one group"))))

(deftest a-split-joins-two-regions
  (let* ((config (parse-text "(region left :layout :dwindle)
(region right :layout :floating)
(split :row 0.5 left right)"))
         (tree (coppice:config-region-tree config)))
    (ok (eq :split (getf tree :kind)))
    (ok (eq :row (getf tree :direction)))
    (ok (= 0.5 (getf tree :ratio)))
    (ok (equal '(:kind :region :name "left") (getf tree :first)))
    (ok (equal '(:kind :region :name "right") (getf tree :second)))
    (ok (= 2 (length (coppice:config-regions config))))))

(deftest a-nested-split-joins-three-regions
  (let* ((config (parse-text "(region a)
(region b)
(region c)
(split :row 0.5 a (split :column 0.3 b c))"))
         (tree (coppice:config-region-tree config)))
    (ok (eq :row (getf tree :direction)))
    (ok (eq :column (getf (getf tree :second) :direction))
        "an operand may be a split of its own")))

(deftest a-group-section-configures-a-group
  (let* ((config (parse-text "(region main :groups (\"1\" \"2\"))
(group main web :layout (master-stack :master-count 2))"))
         (region (first (coppice:config-regions config)))
         (entry (first (coppice:config-group-layouts config))))
    (ok (equal '("1" "2" "web") (getf region :group-names))
        "a group section declares the group it configures")
    (ok (equal (cons nil "main") (first entry))
        "the key is the output and the region; a file with one tree has no output name")
    (ok (equal '(:type :master-stack :master-count 2)
               (cdr (assoc "web" (rest entry) :test #'string=)))
        "the group keeps its own layout spec, with no spacing it did not ask for")))

(deftest a-scrolling-layout-takes-extent-presets-and-a-default-extent
  (let* ((config (parse-text "(region main :layout (:scrolling
                                        :extent-presets (1/3 1/2 2/3 1)
                                        :default-extent 1/2))"))
         (spec (getf (first (coppice:config-regions config)) :spec)))
    (ok (eq :scrolling (getf spec :type)))
    (ok (= 4 (length (getf spec :extent-presets)))
        "the presets are kept in the order the file wrote them")
    (ok (= 1.0 (fourth (getf spec :extent-presets)))
        "and the whole region is a preset like any other")
    (ok (= 0.5 (getf spec :default-extent))
        "the default extent is the fraction a new column takes"))
  (check-fails "(region main :layout (:scrolling :extent-presets ()))")
  (check-fails "(region main :layout (:scrolling :extent-presets (1/2 2)))")
  (check-fails "(region main :layout (:scrolling :extent-presets 1/2))")
  (check-fails "(region main :layout (:scrolling :default-extent 0))")
  (check-fails "(region main :layout (:scrolling :default-extent 1.5))"))

(deftest a-binding-may-name-a-scroll-direction
  (let* ((config (parse-text "(bind \"Super+ScrollDown\" (switch-workspace :next))"))
         (binding (first (coppice:config-bindings config))))
    (ok (string= "ScrollDown" (coppice:config-binding-key binding))
        "a scroll direction is a key name the binding table can hold")
    (ok (= input:+modifier-mod4+ (coppice:config-binding-modifiers binding)))
    (ok (functionp (coppice:config-binding-function binding))
        "and it runs the command like any other binding"))
  (ok (parse-text "(bind \"Super+Ctrl+Shift+ScrollLeft\" (switch-workspace :previous))")
      "three modifiers and a horizontal scroll are a binding too")
  (check-fails "(bind \"Super+ScrollDown\" (switch-workspace :next))
(bind \"Super+ScrollDown\" (switch-workspace :previous))"))

(deftest the-extent-commands-are-checked-like-any-other
  (ok (parse-text "(bind \"Super+r\" (cycle-extent))"))
  (ok (parse-text "(bind \"Super+Shift+r\" (cycle-extent :direction :previous))"))
  (ok (parse-text "(bind \"Super+4\" (set-extent 2/3))"))
  (check-fails "(bind \"Super+r\" (cycle-extent :direction :sideways))" :hint ":NEXT")
  (check-fails "(bind \"Super+r\" (set-extent))")
  (check-fails "(bind \"Super+r\" (set-extent 2))"))

(deftest a-layout-key-on-a-section-wins-over-the-form-s
  (let* ((config (parse-text "(region main :layout (:dwindle :gaps 4) :gaps 8)"))
         (spec (getf (first (coppice:config-regions config)) :spec)))
    (ok (= 8 (getf spec :gaps))
        "the key written on the section is the one that is used")))

(deftest a-split-naming-an-unknown-region-suggests-the-declared-one
  (let ((condition (check-fails "(region left)
(region right)
(split :row 0.5 left rght)" :hint "RIGHT")))
    (ok (= 3 (coppice:config-error-line condition))
        "the error names the line the split starts on")))

(deftest a-region-that-no-split-places-is-refused
  (check-fails "(region left)
(region right)" :hint "split"))

(deftest a-region-placed-twice-is-refused
  (check-fails "(region left)
(region right)
(split :row 0.5 left left)"))

(deftest two-top-level-splits-are-refused
  (check-fails "(region a)
(region b)
(region c)
(region d)
(split :row 0.5 a b)
(split :row 0.5 c d)"))

(deftest a-split-with-no-region-declared-is-refused
  (check-fails "(split :row 0.5 left right)"))

(deftest a-split-needs-a-direction-and-a-ratio
  (check-fails "(region left)
(region right)
(split :row left right)")
  (check-fails "(region left)
(region right)
(split :diagonal 0.5 left right)" :hint "ROW"))

(deftest a-region-declared-twice-is-refused
  (check-fails "(region main)
(region main)"))

(deftest a-region-minimum-cannot-exceed-its-groups
  (check-fails "(region main :groups (\"1\") :minimum 3)"))

(deftest a-region-takes-groups-or-a-count
  (check-fails "(region main :groups (\"1\") :workspace-count 2)"))

(deftest a-group-name-appears-once-in-a-region
  (check-fails "(region main :groups (\"code\" \"code\"))"))

(deftest layout-options-need-a-layout-type
  (check-fails "(region main :gaps 8)" :hint ":layout"))

(deftest an-unknown-region-key-suggests-the-right-one
  (check-fails "(region main :groupingg :tags)" :hint "GROUPING"))

(deftest a-region-lifecycle-and-grouping-are-checked
  (check-fails "(region main :lifecycle :sometimes)" :hint "DYNAMIC")
  (check-fails "(region main :grouping :spaces)" :hint "TAGS"))

(deftest a-region-layout-type-must-be-registered
  (check-fails "(region main :layout :nope)"))

(deftest a-group-section-needs-its-region
  (check-fails "(group main web :layout :dwindle)")
  (check-fails "(region main)
(group mian web :layout :dwindle)" :hint "main"))

(deftest one-group-section-per-group
  (check-fails "(region main)
(group main web :layout :dwindle)
(group main web :layout :floating)"))

(deftest a-group-declared-by-a-file-is-known-to-bindings
  (ok (parse-text "(region main :groups (\"code\" \"web\"))
(bind \"Super+a\" (switch-workspace \"code\"))"
                  :known-workspaces '("1" "2"))
      "a group the file declares is a name a binding may use"))

(deftest a-group-numbered-by-a-region-is-known-to-workspace-layout
  (ok (parse-text "(region main :workspace-count 4)
(workspace-layout \"3\" :scrolling)"
                  :known-workspaces '("1" "2"))
      "a group a region numbers is a name workspace-layout may set"))

(deftest check-config-accepts-a-region-tree
  (with-directory (directory)
    (let ((good (write-config directory
                              "(region main :layout :dwindle :groups (\"1\" \"2\"))
(region side :grouping :tags :layout :floating)
(split :row 0.7 main side)"
                              :name "regions-good.lisp"))
          (bad (write-config directory "(region main)
(region side)" :name "regions-bad.lisp")))
      (ok (= 0 (coppice:main (list "--check-config" (namestring good))))
          "a region tree checks clean")
      (ok (= 1 (coppice:main (list "--check-config" (namestring bad))))
          "a region no split places fails the check"))))

(deftest applying-a-region-tree-divides-the-output
  (with-compositor (compositor)
    (with-directory (directory)
      (let* ((path (write-config directory
                                 "(region left :grouping :desktops :groups (\"code\" \"web\")
        :layout :dwindle)
(region right :grouping :tags :groups (\"chat\") :layout :floating)
(split :row 0.5 left right)
(group left web :layout (master-stack :master-count 2))"))
             (config (coppice:parse-config path :known-workspaces '("1" "2" "3"))))
        (coppice:apply-config compositor config)
        (let ((regions (coppice:screens compositor)))
          (ok (= 2 (length regions)) "the screen is two regions")
          (let ((left (first regions))
                (right (second regions)))
            (ok (string= "left" (coppice:region-name left)))
            (ok (string= "right" (coppice:region-name right)))
            (ok (eq :desktops (coppice:region-grouping left)))
            (ok (eq :tags (coppice:region-grouping right)))
            (ok (equal '(0 0 400 600) (coppice:region-rect left))
                "the first side gets its half of the area")
            (ok (equal '(400 0 400 600) (coppice:region-rect right))
                "and a split of regions has no gap")
            (ok (eq :dwindle
                    (coppice:layout-name
                     (coppice:workspace-layout (coppice:region-group left "code"))))
                "the region's own layout is what its groups run")
            (ok (eq :floating (coppice:layout-name (coppice:region-layout right))))
            (ok (= 2 (coppice:master-count
                      (coppice:workspace-layout (coppice:region-group left "web"))))
                "a group section's layout is the most specific answer")
            (ok (string= "code" (coppice:workspace-name
                                 (coppice:current-workspace compositor)))
                "the first group is shown")
            (ok (= 2 (length (coppice:workspaces compositor)))
                "the old nine groups are gone")))))))

(deftest a-binding-may-cancel-a-drag
  (ok (parse-text "(bind \"Super+Escape\" (end-grab))")
      "end-grab is a command a configuration may bind"))

(deftest a-binding-may-maximize-and-minimize
  (ok (parse-text "(bind \"Super+m\" (toggle-maximized))")
      "maximize is a command with no argument and no option")
  (ok (parse-text "(bind \"Super+n\" (minimize))"))
  (ok (parse-text "(bind \"Super+Shift+n\" (unminimize))"))
  (let ((condition (check-fails "(bind \"Super+m\" (toggle-maximized :window))")))
    (ok (or (search "TOGGLE-MAXIMIZED"
                    (or (coppice:config-error-detail condition) "") :test #'char-equal)
            (search "TOGGLE-MAXIMIZED"
                    (or (coppice:config-error-hint condition) "") :test #'char-equal))
        "the refusal names the command whose option was wrong")))

(deftest a-binding-may-close-kill-and-use-the-scratchpad
  (ok (parse-text "(bind \"Super+Shift+q\" (close-window))"))
  (ok (parse-text "(bind \"Super+Shift+x\" (kill-window))"))
  (ok (parse-text "(bind \"Super+minus\" (scratchpad-toggle))"))
  (ok (parse-text "(bind \"Super+Shift+minus\" (move-to-scratchpad))")))

(deftest a-binding-may-show-the-overview
  (ok (parse-text "(bind \"Super+o\" (overview-toggle))")
      "the overview is a command with no argument and no option")
  (check-fails "(bind \"Super+o\" (overview-toggle :tile 1))")
  (let ((condition (check-fails "(bind \"Super+o\" (overview-toggle 1))")))
    (ok (search "OVERVIEW-TOGGLE" (or (coppice:config-error-detail condition) "")
                :test #'char-equal)
        "the wrong arity names the command that was called")))

;;; ---------------------------------------------------------------------------
;;; Commands that take keyword arguments
;;; ---------------------------------------------------------------------------

(deftest a-binding-action-can-name-keyword-arguments
  (ok (parse-text "(bind \"Super+r\" (rotate-frame :direction :next))")
      "rotate-frame takes a direction and nothing else")
  (ok (parse-text "(bind \"Super+s\" (split-region :direction :row :ratio 1/2))")
      "split-region takes a direction and a ratio")
  (ok (parse-text "(bind \"Super+f\" (focus-window :direction :previous))")
      "focus-window takes a direction")
  (ok (parse-text "(bind \"Super+1\" (switch-workspace \"1\"))")
      "a command with no keys still takes its positional argument"))

(deftest a-command-option-is-checked-with-its-type
  (check-fails "(bind \"Super+r\" (rotate-frame :direction :sideways))"
               :hint ":NEXT")
  (check-fails "(bind \"Super+s\" (split-region :direction :diagonal))"
               :hint ":ROW")
  (check-fails "(bind \"Super+s\" (split-region :ratio 2))"
               :hint "0.6")
  (check-fails "(bind \"Super+s\" (split-region :grouping :spaces))"
               :hint ":TAGS"))

(deftest a-command-names-the-options-it-does-not-take
  (let ((condition (check-fails "(bind \"Super+r\" (rotate-frame :directions :next))")))
    (ok (search "DIRECTION" (or (coppice:config-error-hint condition) "")
                :test #'char-equal)
        "the unknown key names the close one"))
  (check-fails "(bind \"Super+1\" (switch-workspace \"1\" :direction :next))"))

(deftest a-command-option-needs-a-value
  (check-fails "(bind \"Super+r\" (rotate-frame :direction))"))

(deftest a-binding-with-a-keyword-argument-runs-the-command
  (with-compositor (compositor)
    (with-directory (directory)
      (let* ((path (write-config directory
                                 "(bind \"Super+s\" (split-region :direction :row :ratio 1/2))"))
             (config (coppice:parse-config path :known-workspaces '("1" "2" "3"))))
        (coppice:apply-config compositor config)
        (ok (= 1 (length (coppice:screens compositor)))
            "the screen is one region before the key")
        (cf:inject-key compositor "Super_L" :pressed)
        (ok (eq t (cf:inject-key compositor "s" :pressed))
            "the binding consumed the key")
        (cf:inject-key compositor "s" :released)
        (cf:inject-key compositor "Super_L" :released)
        (let ((regions (coppice:screens compositor)))
          (ok (= 2 (length regions)) "the command split the screen")
          (ok (= 400 (coppice:region-width (first regions)))
              "at the ratio the binding named"))))))

(deftest a-binding-may-name-a-regions-group
  (let ((config (parse-text "(region left :groups (\"1\" \"2\"))
(region right :groups (\"1\" \"2\"))
(split :row 0.5 left right)
(bind \"Super+2\" (switch-workspace \"2\" :region :right))")))
    (ok (= 2 (length (coppice:config-regions config)))
        "the file declares the sides the binding names"))
  (ok (parse-text "(bind \"Super+2\" (switch-workspace \"2\" :region :right))"
                  :known-workspaces '("1" "2"))
      "with no region section there is nothing to check the name against")
  (check-fails "(region left :groups (\"1\"))
(region right :groups (\"1\"))
(split :row 0.5 left right)
(bind \"Super+2\" (switch-workspace \"1\" :region :rght))"
               :hint "right"))

(deftest a-binding-may-qualify-a-region-name-by-output
  (ok (parse-text
       "(output \"eDP-1\" (region main :groups (\"1\")))
(output \"HDMI-A-1\" (region main :groups (\"1\")))
(bind \"Super+2\" (switch-workspace \"2\" :region \"main\" :output \"HDMI-A-1\"))")
      "a region name and an output name are checked together")
  (ok (parse-text
       "(output \"eDP-1\" (region main :groups (\"1\")))
(bind \"Super+2\" (switch-workspace \"2\" :output \"eDP-1\"))")
      "an output alone needs no region name, because its primary one is meant")
  (ok (parse-text
       "(output \"eDP-1\" (region main :groups (\"1\")))
(output \"HDMI-A-1\" (region main :groups (\"1\")))
(rule :app-id \"video\" :region \"main\" :output \"HDMI-A-1\")")
      "a rule's region is checked against the output it names too")
  (let ((condition (check-fails
                    "(output \"eDP-1\" (region main :groups (\"1\")))
(output \"HDMI-A-1\" (region aux :groups (\"1\")))
(bind \"Super+2\" (switch-workspace \"2\" :region \"main\" :output \"HDMI-A-1\"))")))
    (ok (equal '("aux") (coppice:config-error-expected condition))
        "the region must be one of that output's, not one of another's"))
  (let ((condition (check-fails
                    "(output \"eDP-1\" (region main :groups (\"1\")))
(bind \"Super+2\" (switch-workspace \"2\" :region \"main\" :output \"DP-9\"))")))
    (ok (equal '("eDP-1") (coppice:config-error-expected condition))
        "an output the file does not describe cannot have a named region"))
  (let ((condition (check-fails
                    "(output \"eDP-1\" :mode \"1920x1080\")
(bind \"Super+2\" (switch-workspace \"2\" :region \"main\" :output \"eDP-1\"))")))
    (ok (search "name the region" (or (coppice:config-error-hint condition) "")
                :test #'char-equal)
        "and a settings-only block names no region to reach")))

(deftest a-delta-is-a-non-zero-number
  (ok (parse-text "(bind \"Super+h\" (adjust-master-ratio -0.05))"))
  (ok (parse-text "(bind \"Super+l\" (resize-column 40))"))
  (ok (parse-text "(bind \"Super+l\" (resize-column 40 :group \"2\"))")
      "a column resize may name the group")
  (check-fails "(bind \"Super+h\" (adjust-master-ratio 0))")
  (check-fails "(bind \"Super+l\" (resize-column \"wide\"))"))

(deftest a-floating-nudge-names-a-direction-and-a-step
  (ok (parse-text "(bind \"Super+Left\" (move-floating :left))")
      "a nudge needs only the direction")
  (ok (parse-text "(bind \"Super+Right\" (resize-floating :right :step 32 :snap nil))")
      "the step and whether it snaps are the two options")
  (ok (parse-text "(bind \"Super+Right\" (move-floating :right :grid 16))")
      "and a grid line the edge may land on")
  (ok (parse-text "(bind \"Super+Right\" (move-floating :right :grid nil))")
      "a grid of nil is how a file says the same thing as leaving it out")
  (check-fails "(bind \"Super+Left\" (move-floating :sideways))" :hint ":LEFT")
  (let ((condition (check-fails "(bind \"Super+Left\" (move-floating :left :step 0))")))
    (ok (search "pixels" (or (coppice:config-error-expected condition) "")
                :test #'char-equal)
        "a step of zero would be a key that does nothing"))
  (check-fails "(bind \"Super+Left\" (move-floating :left :step 2.5))")
  (check-fails "(bind \"Super+Left\" (move-floating :left :snap :sometimes))")
  (check-fails "(bind \"Super+Left\" (move-floating :left :grid 0))")
  (check-fails "(bind \"Super+Left\" (move-floating :left :grid -16))")
  (check-fails "(bind \"Super+Left\" (move-floating :left :grid 16.5))")
  (check-fails "(bind \"Super+Left\" (resize-floating :left :steps 8))" :hint "STEP"))

(deftest a-binding-switches-the-group-of-the-region-it-names
  (with-compositor (compositor)
    (with-directory (directory)
      (let* ((path (write-config directory
                                 "(region left :groups (\"1\" \"2\"))
(region right :groups (\"1\" \"2\"))
(split :row 0.5 left right)
(bind \"Super+2\" (switch-workspace \"2\" :region :right))"))
             (config (coppice:parse-config path :known-workspaces '("1" "2" "3"))))
        (coppice:apply-config compositor config)
        (let* ((regions (coppice:screens compositor))
               (left (find "left" regions :key #'coppice:region-name :test #'string=))
               (right (find "right" regions :key #'coppice:region-name :test #'string=)))
          (cf:inject-key compositor "Super_L" :pressed)
          (ok (eq t (cf:inject-key compositor "2" :pressed))
              "the binding consumed the key")
          (cf:inject-key compositor "2" :released)
          (cf:inject-key compositor "Super_L" :released)
          (ok (string= "2" (coppice:workspace-name (coppice:region-selection right)))
              "the named side switched to group 2")
          (ok (string= "1" (coppice:workspace-name (coppice:region-selection left)))
              "and the other side did not"))))))

;;; ---------------------------------------------------------------------------
;;; Window rules
;;; ---------------------------------------------------------------------------
;;
;; A rule is checked like any other section: a window to match, a place to send it,
;; and a suggestion for whatever was misspelled.  What a rule does when a window maps
;; belongs to tests/unit/coppice.lisp.

(deftest a-rule-names-a-window-and-where-it-goes
  (let ((config (parse-text "(rule :app-id \"firefox\" :workspace \"2\")
(rule :title \"Picture-in-Picture\" :workspace \"3\" :float t)")))
    (ok (= 2 (length (coppice:config-rules config)))
        "both rules are remembered in file order")
    (let ((rule (first (coppice:config-rules config))))
      (ok (equal "firefox" (getf rule :app-id)) "the first names an application")
      (ok (equal "2" (getf rule :workspace)) "and a group")
      (ok (null (getf rule :float)) "and does not float")
      (ok (null (getf rule :spec)) "and gives the group no layout"))
    (let ((rule (second (coppice:config-rules config))))
      (ok (equal "Picture-in-Picture" (getf rule :title)) "the second names a title")
      (ok (eq t (getf rule :float)) "and asks for a floating window"))))

(deftest a-rule-needs-a-window-to-match
  (let ((condition (check-fails "(rule :workspace \"2\")")))
    (ok (search "every launch" (coppice:config-error-hint condition))
        "the hint says what a rule with no matcher would do")))

(deftest a-rule-matches-on-a-non-empty-string
  (check-fails "(rule :app-id 42)")
  (check-fails "(rule :app-id \"\")")
  (check-fails "(rule :title nil)"))

(deftest a-rule-float-is-t-or-nil
  (ok (parse-text "(rule :app-id \"x\" :float nil)")
      "nil is an explicit way to ask for a tile")
  (let ((condition (check-fails "(rule :app-id \"x\" :float 1)")))
    (ok (equal "t or nil" (coppice:config-error-expected condition))
        "the error says what a boolean looks like")))

(deftest a-rule-may-give-a-floating-window-a-size
  (ok (parse-text "(rule :app-id \"player\" :float t :size \"320x200\")")
      "a size is a string the same way a mode is")
  (ok (parse-text "(rule :app-id \"player\" :float t :size (320 200))")
      "or a list of two numbers")
  (let ((condition (check-fails "(rule :app-id \"player\" :size \"320x200\")")))
    (ok (search "floating" (or (coppice:config-error-hint condition) "")
                :test #'char-equal)
        "a size without :float says a tiled window's size is the layout's"))
  (check-fails "(rule :app-id \"player\" :float t :size \"wide\")")
  (check-fails "(rule :app-id \"player\" :float t :size (320 0))"))

(deftest a-rule-names-a-workspace-that-exists
  (check-fails "(rule :app-id \"x\" :workspace \"9\")"
               :known-workspaces '("1" "2" "3")
               :hint "did you mean 1?")
  (ok (parse-text "(region main :groups (\"code\" \"web\"))
(rule :app-id \"x\" :region main :workspace \"web\")")
      "a group the file declares is a name a rule may use"))

(deftest a-rule-names-a-region-the-file-declares
  (check-fails "(region left)
(region right)
(split :row 1/2 left right)
(rule :app-id \"x\" :region lef)"
               :hint "did you mean left?"))

(deftest a-rule-layout-options-need-a-layout-type
  (check-fails "(rule :app-id \"x\" :gaps 4)" :hint "write :layout")
  (let ((rule (first (coppice:config-rules
                      (parse-text "(rule :app-id \"x\" :layout :master :master-count 2)")))))
    (ok (eq :master (getf (getf rule :spec) :type))
        "a rule's layout may be written as a type with options")
    (ok (= 2 (getf (getf rule :spec) :master-count))
        "and the options reach the spec"))
  (let ((rule (first (coppice:config-rules
                      (parse-text "(rule :app-id \"x\" :layout (:master :master-ratio 0.7))")))))
    (ok (= 0.7 (getf (getf rule :spec) :master-ratio))
        "the form spelling works too")))

(deftest the-same-rule-appears-once
  (check-fails "(rule :app-id \"x\" :workspace \"2\")
(rule :app-id \"x\" :workspace \"3\")"
               :hint "the first rule wins")
  (ok (parse-text "(rule :app-id \"x\" :title \"a\" :workspace \"2\")
(rule :app-id \"x\" :title \"b\" :workspace \"2\")")
      "two rules may share an app id when their titles differ"))

(deftest an-unknown-rule-key-suggests-the-right-one
  (check-fails "(rule :app-id \"x\" :workspac \"2\")" :hint "did you mean :workspace?")
  (check-fails "(rule :app-id \"x\" :title \"a\" :flot t)" :hint "did you mean :float?"))

(deftest a-rule-check-config-accepts
  (with-directory (directory)
    (let ((good (write-config directory
                              "(rule :app-id \"firefox\" :workspace \"2\" :layout :master)
(rule :title \"Picture-in-Picture\" :float t)"
                              :name "rules-good.lisp")))
      (ok (= 0 (coppice:main (list "--check-config" (namestring good))))
          "a file of rules checks clean"))))

(deftest applying-a-configuration-remembers-its-rules
  (with-compositor (compositor)
    (with-directory (directory)
      (let* ((path (write-config directory
                                 "(rule :app-id \"firefox\" :workspace \"2\")"))
             (config (coppice:parse-config path :known-workspaces '("1" "2" "3"))))
        (coppice:apply-config compositor config)
        (ok (= 1 (length (coppice:compositor-rules compositor)))
            "the rules are stored where placement reads them")
        (coppice:apply-config compositor nil)
        (ok (null (coppice:compositor-rules compositor))
            "and a nil configuration removes them")))))

;;; ---------------------------------------------------------------------------
;;; Layer rules
;;; ---------------------------------------------------------------------------
;;
;; A layer rule is the same idea as a window rule, for the surfaces that are not
;; windows: a namespace matches, and the layer the surface is drawn in follows.  The
;; rule is data; the stacking and the usable area are EFFECTIVE-LAYER's readers.

(deftest a-layer-rule-names-a-namespace-and-a-layer
  (let ((config (parse-text "(layer-rule :namespace \"waybar\" :layer :top)
(layer-rule :namespace \"swaybg\" :layer :background)")))
    (ok (= 2 (length (coppice:config-layer-rules config)))
        "both rules are remembered in file order")
    (let ((rule (first (coppice:config-layer-rules config))))
      (ok (equal "waybar" (getf rule :namespace)))
      (ok (eq :top (getf rule :layer))))
    (ok (eq :background (getf (second (coppice:config-layer-rules config)) :layer)))))

(deftest a-layer-rule-needs-both-a-namespace-and-a-layer
  (ok (search ":layer" (coppice:config-error-hint
                        (check-fails "(layer-rule :namespace \"waybar\")")))
      "the hint names the missing half")
  (check-fails "(layer-rule :layer :top)"))

(deftest a-layer-rule-names-a-real-layer
  (let ((condition (check-fails "(layer-rule :namespace \"x\" :layer :middle)")))
    (ok (search ":OVERLAY" (coppice:config-error-expected condition))
        "the error lists the four layers")))

(deftest the-same-layer-namespace-appears-once
  (check-fails "(layer-rule :namespace \"x\" :layer :top)
(layer-rule :namespace \"x\" :layer :bottom)"
               :hint "the first rule wins"))

(deftest applying-a-configuration-remembers-its-layer-rules
  (with-compositor (compositor)
    (with-directory (directory)
      (let* ((path (write-config directory
                                 "(layer-rule :namespace \"waybar\" :layer :bottom)"))
             (config (coppice:parse-config path)))
        (coppice:apply-config compositor config)
        (ok (eq :bottom (coppice:layer-rule-layer compositor "waybar"))
            "the rule is stored where the layer policy reads it")
        (ok (null (coppice:layer-rule-layer compositor "swaybg"))
            "a namespace no rule names keeps the client's layer")
        (coppice:apply-config compositor nil)
        (ok (null (coppice:compositor-layer-rules compositor))
            "and a nil configuration removes the rules")))))

;;; ---------------------------------------------------------------------------
;;; Per-output region trees
;;;
;;; An (output ...) block is the only section whose body is more sections, so it is
;;; checked in two places: its shape by the expander, and its regions, splits and groups
;;; together as that output's one tree.  A file describes either the whole screen or one
;;; tree per output, never both.

(deftest a-file-describes-each-output-with-a-block
  (let* ((config (parse-text "(output \"eDP-1\"
  (region main :groups (\"1\" \"2\"))
  (region aux :groups (\"1\"))
  (split :row 0.7 main aux))
(output \"HDMI-A-1\" (region main :groups (\"1\")))"))
         (blocks (coppice:config-outputs config))
         (laptop (first blocks)))
    (ok (= 2 (length blocks)) "one description per output")
    (ok (equal '("eDP-1" "HDMI-A-1")
               (mapcar (lambda (block) (getf block :name)) blocks))
        "in file order")
    (ok (null (coppice:config-region-tree config))
        "there is no one tree for every output")
    (ok (equal '("main" "aux")
               (mapcar (lambda (region) (getf region :name))
                       (getf (coppice:config-output config "eDP-1") :regions)))
        "each block has the regions it declares")
    (ok (eq :row (getf (getf laptop :tree) :direction))
        "and the split that places them")))

(deftest an-output-block-needs-a-name-a-body-and-one-section-per-output
  (check-fails "(output (region main))")
  (check-fails "(output \"eDP-1\")")
  (check-fails "(output \"eDP-1\" (region main)) (output \"eDP-1\" (region aux))"
               :hint "one (output ...) section per output"))

(deftest an-output-block-may-name-a-mode-and-a-scale
  (let* ((config (parse-text "(output \"eDP-1\" :mode \"1920x1080\" :scale 2
  (region main :groups (\"1\" \"2\")))"))
         (block (coppice:config-output config "eDP-1"))
         (options (getf block :options)))
    (ok (equal '(:width 1920 :height 1080) (getf options :mode))
        "a string names the size")
    (ok (= 2 (getf options :scale)))
    (ok (equal '("main") (mapcar (lambda (region) (getf region :name))
                                 (getf block :regions)))
        "and the block still describes its tree"))
  (let* ((config (parse-text "(output \"DP-1\" :mode (1280 720))"))
         (options (getf (coppice:config-output config "DP-1") :options)))
    (ok (equal '(:width 1280 :height 720) (getf options :mode))
        "a settings-only block needs no region, and a list names the size too")))

(deftest an-output-setting-must-have-its-type
  (check-fails "(output \"eDP-1\" :mode \"big\" (region main))")
  (check-fails "(output \"eDP-1\" :mode \"1920\" (region main))")
  (check-fails "(output \"eDP-1\" :scale 0 (region main))")
  (check-fails "(output \"eDP-1\" :bogus 1 (region main))"))

(deftest a-keyboard-section-is-checked-and-kept
  (let ((config (parse-text
                 "(keyboard :layout \"de\" :variant \"nodeadkeys\"
                           :options (\"compose:ralt\" \"caps:escape\")
                           :repeat-rate 40 :repeat-delay 250)")))
    (ok (equal "de" (getf (coppice:config-keyboard config) :layout)))
    (ok (equal "nodeadkeys" (getf (coppice:config-keyboard config) :variant)))
    (ok (equal "compose:ralt,caps:escape"
               (getf (coppice:config-keyboard config) :options))
        "a list of options becomes the comma-separated string XKB takes")
    (ok (= 40 (getf (coppice:config-keyboard config) :repeat-rate)))
    (ok (= 250 (getf (coppice:config-keyboard config) :repeat-delay))))
  (ok (equal "caps:escape"
             (getf (coppice:config-keyboard
                    (parse-text "(keyboard :options \"caps:escape\")"))
                   :options))
      "a string of options is kept as it is"))

(deftest a-keyboard-value-must-have-its-type
  (check-fails "(keyboard :layout 5)")
  (check-fails "(keyboard :model 5)")
  (check-fails "(keyboard :options 5)")
  (check-fails "(keyboard :repeat-rate 0)")
  (check-fails "(keyboard :bogus 1)"))

(deftest the-keyboard-section-appears-once
  (check-fails "(keyboard :layout \"us\") (keyboard :layout \"de\")"))

(deftest a-pointer-section-is-checked-and-kept
  (let ((config (parse-text
                 "(pointer :accel-speed 0.2 :accel-profile :adaptive
                           :natural-scroll t :focus-follows-mouse t :focus-delay 0.15)")))
    (ok (= 0.2 (getf (coppice:config-pointer config) :accel-speed))
        "a speed is kept as the number libinput takes")
    (ok (eq :adaptive (getf (coppice:config-pointer config) :accel-profile)))
    (ok (eq t (getf (coppice:config-pointer config) :natural-scroll)))
    (ok (eq t (getf (coppice:config-pointer config) :focus-follows-mouse)))
    (ok (= 0.15 (getf (coppice:config-pointer config) :focus-delay))))
  (let ((config (parse-text "(pointer :natural-scroll nil :accel-profile :flat)")))
    (ok (member :natural-scroll (coppice:config-pointer config))
        "an explicit NIL is a setting, not an absent key")
    (ok (null (getf (coppice:config-pointer config) :natural-scroll)))
    (ok (eq :flat (getf (coppice:config-pointer config) :accel-profile))))
  (ok (null (coppice:config-pointer (parse-text "(layout :default :master)")))
      "a file with no pointer section leaves the pointer alone"))

(deftest a-pointer-value-must-have-its-type
  (check-fails "(pointer :accel-speed 2)")
  (check-fails "(pointer :accel-speed \"fast\")")
  (check-fails "(pointer :accel-profile :turbo)")
  (check-fails "(pointer :natural-scroll 1)")
  (check-fails "(pointer :focus-follows-mouse :yes)")
  (check-fails "(pointer :focus-delay -1)")
  (check-fails "(pointer :bogus 1)"))

(deftest the-pointer-section-appears-once
  (check-fails "(pointer :accel-speed 0.1) (pointer :accel-speed 0.2)"))

(deftest a-cursor-section-is-checked-and-kept
  (let ((config (parse-text "(cursor :size 32 :theme \"Adwaita\")")))
    (ok (= 32 (getf (coppice:config-cursor config) :size))
        "the size is kept in pixels")
    (ok (equal "Adwaita" (getf (coppice:config-cursor config) :theme))
        "and the theme by name")
    (ok (= 1 (coppice:config-section-count config))))
  (let ((config (parse-text "(cursor :theme test)")))
    (ok (string-equal "test" (getf (coppice:config-cursor config) :theme))
        "a theme may be written as a symbol, like every other name"))
  (ok (null (coppice:config-cursor (parse-text "(layout :default :master)")))
      "a file with no cursor section leaves the pointer's picture alone"))

(deftest a-cursor-value-must-have-its-type
  (check-fails "(cursor :size 2)")
  (check-fails "(cursor :size \"big\")")
  (check-fails "(cursor :theme \"a/b\")")
  (check-fails "(cursor :theme 5)")
  (check-fails "(cursor :colour \"red\")")
  (check-fails "(cursor :size 24) (cursor :size 32)"))

(deftest a-drag-section-is-checked-and-kept
  (let ((config (parse-text "(drag :modifier :alt)")))
    (ok (eq :alt (getf (coppice:config-drag config) :modifier))
        "the section keeps the modifier it named"))
  (let ((config (parse-text "(drag :modifier ALT)")))
    (ok (eq :alt (getf (coppice:config-drag config) :modifier))
        "a name is case-folded like every other keyword"))
  (ok (null (coppice:config-drag (parse-text "(layout :default :master)")))
      "a file with no drag section leaves the gesture alone"))

(deftest an-env-section-is-checked-and-kept
  (let ((config (parse-text "(env \"MOZ_ENABLE_WAYLAND\" \"1\" \"GDK_BACKEND\" \"wayland\")")))
    (ok (equal '(("MOZ_ENABLE_WAYLAND" . "1") ("GDK_BACKEND" . "wayland"))
               (coppice:config-environment config))
        "the section keeps the pairs in the order the file wrote them"))
  (let ((config (parse-text "(env \"EMPTY\" \"\")")))
    (ok (equal '(("EMPTY" . "")) (coppice:config-environment config))
        "an empty value is a value"))
  (ok (null (coppice:config-environment (parse-text "(layout :default :master)")))
      "a file with no env section leaves the environment alone"))

(deftest an-env-section-must-be-name-value-pairs
  (check-fails "(env \"ONLY_A_NAME\")")
  (check-fails "(env \"1BAD\" \"x\")")
  (check-fails "(env \"HAS SPACE\" \"x\")")
  (check-fails "(env :KEYWORD \"x\")")
  (check-fails "(env \"NAME\" 1)")
  (check-fails "(env \"TWICE\" \"1\" \"TWICE\" \"2\")")
  (check-fails "(env \"A\" \"1\") (env \"B\" \"2\")"))

(deftest a-drag-modifier-must-be-one-of-the-three
  (check-fails "(drag :modifier :shift)")
  (check-fails "(drag :modifier 4)")
  (check-fails "(drag :modifier :alt) (drag :modifier :super)")
  (check-fails "(drag :colour \"red\")"))

(deftest an-output-block-holds-sections-and-not-session-options
  (check-fails "(output \"eDP-1\" (rule :app-id \"mpv\"))" :hint "session-wide")
  (check-fails "(output \"eDP-1\" (layout :default :master-count 2))" :hint "session-wide")
  (check-fails "(output \"eDP-1\" (bind \"Super+o\" (quit)))" :hint "session-wide")
  (check-fails "(output \"eDP-1\" (pointer :accel-speed 0.1))" :hint "session-wide")
  (check-fails "(output \"eDP-1\" (output \"HDMI-A-1\" (region main)))"))

(deftest a-file-describes-outputs-either-way-not-both
  (let ((condition (check-fails "(region main) (output \"eDP-1\" (region main))")))
    (ok (search "not both" (coppice:config-error-detail condition) :test #'char-equal)
        "the file is told it has said two things")))

(deftest a-split-inside-a-block-places-that-output-s-regions
  (ok (parse-text "(output \"eDP-1\" (region main) (region aux) (split :row 1/2 main aux))"))
  (let ((condition (check-fails "(output \"eDP-1\" (region main) (region aux) (split :row 1/2 main other))")))
    (ok (member "aux" (coppice:config-error-expected condition) :test #'string=)
        "the split may only name the regions its own block declares")))

(deftest a-rule-may-name-an-output
  (let ((config (parse-text "(rule :app-id \"mpv\" :output \"HDMI-A-1\")")))
    (ok (string= "HDMI-A-1" (getf (first (coppice:config-rules config)) :output))
        "an output name travels with the rule"))
  (check-fails "(rule :app-id \"mpv\" :output)"))

;;; ---------------------------------------------------------------------------
;;; Decorations
;;;
;;; A colour is a value the schema checks, not an integer a user derives: the tests
;;; write what a person writes and read the premultiplied number the renderer stores.

(deftest a-colour-is-written-in-css-order
  (ok (= #xFF4A90D9 (coppice:parse-colour "#4a90d9"))
      "six digits are an opaque colour")
  (ok (= #xFF4A90D9 (coppice:parse-colour "#4A90D9"))
      "and the digits are case-insensitive")
  (ok (= #x80800000 (coppice:parse-colour "#ff000080"))
      "eight digits put the alpha last and premultiply the colour")
  (ok (zerop (coppice:parse-colour "#00000000"))
      "a fully transparent colour is zero")
  (ok (null (coppice:parse-colour "blue")) "a name is not a colour")
  (ok (null (coppice:parse-colour "#12345")) "five digits are not a colour")
  (ok (null (coppice:parse-colour "#gggggg")) "nor is a non-hex digit"))

(deftest a-decoration-section-is-checked-and-kept
  (let* ((config (parse-text "(decoration :border-width 3 :border-active \"#ff0000\"
                                   :radius 0 :bar :never :bar-position :bottom)"))
         (plist (coppice:config-decoration config)))
    (ok (= 3 (getf plist :border-width)) "the width is kept")
    (ok (= #xFFFF0000 (getf plist :border-active))
        "a colour is stored premultiplied")
    (ok (eq :never (getf plist :bar)) "the bar mode is kept")
    (ok (eq :bottom (getf plist :bar-position)) "and the bar's side")
    (ok (= 1 (coppice:config-section-count config)) "the section is counted")))

(deftest a-decoration-value-must-have-its-type
  (check-fails "(decoration :border-active \"blue\")")
  (check-fails "(decoration :bar :sometimes)" :hint ":AUTO")
  (check-fails "(decoration :border-widht 2)" :hint ":BORDER-WIDTH")
  (check-fails "(decoration :radius -1)"))

(deftest a-decoration-section-may-expect-client-side-decorations
  (let ((config (parse-text "(decoration :bar :auto :client-side t)")))
    (ok (eq t (coppice:config-client-side-decorations config))
        "the session says it expects its clients to decorate themselves")
    (ok (eq :auto (getf (coppice:config-decoration config) :bar))
        "which is a policy about the negotiation, not a drawing key")
    (ok (not (member :client-side (coppice:config-decoration config)))
        "so it is not one of the values a frame draws with"))
  (ok (null (coppice:config-client-side-decorations
             (parse-text "(decoration :bar :never)")))
      "a section that says nothing expects the compositor's chrome")
  (check-fails "(decoration :client-side :yes)")
  (let ((condition (check-fails "(rule :app-id \"mpv\" :client-side t)")))
    (ok (not (member :client-side (coppice:config-error-expected condition)))
        "a rule may not change the session's decoration expectation")))

(deftest a-gaps-section-is-checked-and-kept
  (let ((config (parse-text "(gaps :width 8 :margin 12)")))
    (ok (= 8 (getf (coppice:config-gaps config) :width))
        "the space between neighbours")
    (ok (= 12 (getf (coppice:config-gaps config) :margin))
        "and the space at a region's edge")
    (ok (= 1 (coppice:config-section-count config))))
  (ok (equal '(:width 4 :margin 0)
             (coppice:config-gaps (parse-text "(gaps :width 4 :margin 0)")))
      "an explicit zero margin is kept, because it is a statement about the file"))

(deftest a-gaps-value-must-have-its-type
  (check-fails "(gaps :width -1)")
  (check-fails "(gaps :margin 2.5)")
  (let ((condition (check-fails "(gaps :gap 8)")))
    (ok (equal '(:width :margin) (coppice:config-error-expected condition))
        "the error lists the two keys a gaps section has"))
  (check-fails "(gaps :width 1) (gaps :width 2)"))

(deftest the-decoration-section-appears-once
  (check-fails "(decoration :border-width 1)
(decoration :border-width 2)"))

(deftest a-rule-may-override-the-decoration
  (let* ((config (parse-text "(rule :app-id \"firefox\" :border-width 0 :radius 0)"))
         (rule (first (coppice:config-rules config))))
    (ok (equal '(:border-width 0 :radius 0) (getf rule :decoration))
        "a rule carries only the decoration keys it names")))

(deftest applying-a-configuration-sets-the-frame-decoration
  (with-compositor (compositor)
    (with-directory (directory)
      (let* ((path (write-config directory
                                 "(decoration :border-width 4 :radius 0 :bar :never)"))
             (config (coppice:parse-config path :known-workspaces '("1" "2" "3"))))
        (ok (zerop (coppice:decoration-border-width
                    (coppice:compositor-decoration compositor)))
            "a session with no configuration draws no chrome")
        (coppice:apply-config compositor config)
        (ok (= 4 (coppice:decoration-border-width
                  (coppice:compositor-decoration compositor)))
            "the section's width becomes the compositor's")
        (ok (= #xFF4A90D9 (coppice:decoration-border-active
                           (coppice:compositor-decoration compositor)))
            "and a colour it did not name keeps the built-in default")
        (coppice:apply-config compositor nil)
        (ok (zerop (coppice:decoration-border-width
                    (coppice:compositor-decoration compositor)))
            "applying no configuration goes back to no chrome")))))

;;; ---------------------------------------------------------------------------
;;; The idle section
;;; ---------------------------------------------------------------------------

(deftest an-idle-section-is-checked-and-kept
  (let* ((config (parse-text "(idle :timeout 300 :blank 600
                                   :lock-command (\"swaylock\" \"-f\" \"-c\" \"000000\"))"))
         (plist (coppice:config-idle config)))
    (ok (= 300d0 (getf plist :timeout)) "the lock timeout is kept in seconds")
    (ok (= 600d0 (getf plist :blank)) "and the blank delay")
    (ok (equal '("swaylock" "-f" "-c" "000000") (getf plist :lock-command))
        "the lock program is kept as the words it was written with")
    (ok (= 1 (coppice:config-section-count config)) "the section is counted")))

(deftest an-idle-value-must-have-its-type
  (check-fails "(idle :timeout 0)" :hint "seconds from the last input")
  (check-fails "(idle :blank -5)")
  (check-fails "(idle :timeout \"soon\")")
  (check-fails "(idle :lock-command ())" :hint "one string per word")
  (check-fails "(idle :lock-command \"swaylock -f\")" :hint "one string per word")
  (check-fails "(idle :lock-command (\"swaylock\" 42))" :hint "one string per word")
  (check-fails "(idle :lock-comand (\"swaylock\"))" :hint ":LOCK-COMMAND"))

(deftest the-idle-section-appears-once
  (check-fails "(idle :timeout 10)
(idle :timeout 20)"))

(deftest the-lock-command-is-a-configuration-command
  (with-compositor (compositor)
    (with-directory (directory)
      (let* ((path (write-config directory
                                 "(idle :lock-command (\"swaylock\"))
(bind \"l\" (lock))"))
             (config (coppice:parse-config path :known-workspaces '("1" "2" "3")))
             (launched '()))
        (coppice:apply-config compositor config)
        (ok (string-equal "l" (coppice:config-binding-key
                               (first (coppice:config-bindings config))))
            "a key may lock the session")
        (setf (coppice:compositor-lock-launcher compositor)
              (lambda (compositor command)
                (declare (ignore compositor))
                (push command launched)
                :fake-process))
        (cf:inject-key compositor "l" :pressed)
        (ok (equal '(("swaylock")) launched)
            "pressing it starts the configured lock command")))))

(deftest applying-an-idle-section-installs-the-policy
  (with-compositor (compositor)
    (with-directory (directory)
      (let* ((path (write-config directory
                                 "(idle :timeout 30 :blank 60 :lock-command (\"swaylock\"))"))
             (config (coppice:parse-config path :known-workspaces '("1" "2" "3"))))
        (ok (null (cf:compositor-idle-timeout compositor))
            "a session with no configuration has no idle policy")
        (coppice:apply-config compositor config)
        (ok (= 30d0 (cf:compositor-idle-timeout compositor))
            "the timeout becomes the compositor's")
        (ok (= 60d0 (cf:compositor-idle-blank-timeout compositor))
            "and the blank delay")
        (ok (equal '("swaylock") (coppice:compositor-lock-command compositor))
            "and the program that will lock it")
        (coppice:apply-config compositor nil)
        (ok (null (cf:compositor-idle-timeout compositor))
            "applying no configuration turns the idle policy off")
        (ok (null (coppice:compositor-lock-command compositor)))))))

(deftest a-layer-rule-may-name-an-output-and-decide-its-zone
  (let* ((config (parse-text "(layer-rule :namespace \"waybar\" :layer :top
                                          :output \"DP-1\" :exclusive nil :hide t)"))
         (rule (first (coppice:config-layer-rules config))))
    (ok (string= "DP-1" (getf rule :output)))
    (ok (eq :ignore (getf rule :exclusive))
        "an explicit NIL ignores the client's zone")
    (ok (getf rule :hide) "and the bar hides for a fullscreen window"))
  (let* ((config (parse-text "(layer-rule :namespace \"waybar\" :layer :top)"))
         (rule (first (coppice:config-layer-rules config))))
    (ok (null (getf rule :output)) "a rule with no output is for every output")
    (ok (eq :client (getf rule :exclusive))
        "and honours the zone the client asked for")
    (ok (null (getf rule :hide)))))
