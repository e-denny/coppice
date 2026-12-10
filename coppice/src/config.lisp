;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The configuration file: reading it as data, checking it, and applying it.
;;;;
;;;; The file is a sequence of s-expressions in a small declarative dialect:
;;;;
;;;;   (layout :default :master :master-count 1 :master-ratio 0.6 :gaps 8)
;;;;   (workspace-layout "3" :master :master-count 2)
;;;;   (region left :grouping :desktops :layout :dwindle)
;;;;   (region right :grouping :tags :groups ("code" "web"))
;;;;   (split :row 1/2 left right)
;;;;   (group left code :layout (:master :master-count 2))
;;;;   (bind "Super+Return" (quit))
;;;;
;;;; Reading is deliberately not evaluation.  *READ-EVAL* is NIL, the readtable has no
;;;; # dispatch macros at all, the symbols land in COPPICE.CONFIG, the file is capped
;;;; in size and nesting depth, and every form is checked against a schema with named
;;;; keys and types before anything is applied.  A binding's action is a command form
;;;; naming an exported function, not Lisp to run: a config file pasted from a stranger
;;;; cannot execute code.
;;;;
;;;; Checking never has side effects.  Parsing produces a CONFIG describing what the
;;;; file asks for; APPLY-CONFIG is the only function that touches the compositor, and
;;;; it runs once the whole file has been validated.

(in-package #:cl-user)

(in-package #:coppice)

;;; ---------------------------------------------------------------------------
;;; Conditions
;;; ---------------------------------------------------------------------------

(define-condition config-error (error)
  ((file :initarg :file :initform nil :reader config-error-file)
   (line :initarg :line :initform nil :reader config-error-line)
   (form :initarg :form :initform nil :reader config-error-form)
   (expected :initarg :expected :initform nil :reader config-error-expected)
   (got :initarg :got :initform nil :reader config-error-got)
   (hint :initarg :hint :initform nil :reader config-error-hint)
   (detail :initarg :detail :initform "invalid configuration"
           :reader config-error-detail))
  (:report (lambda (condition stream)
             (format stream "~A~@[~D~]: ~A"
                     (or (config-error-file condition) "config")
                     (config-error-line condition)
                     (config-error-detail condition))
             (when (config-error-hint condition)
               (format stream " (~A)" (config-error-hint condition)))))
  (:documentation
   "A configuration file that cannot be used.

FILE and LINE say where; FORM is the offending form; EXPECTED and GOT are the schema's
answer and the file's; HINT is a suggestion a person can act on; DETAIL is the sentence
the report prints."))

(defun config-fail (detail &key file line form expected got hint)
  "Signal a CONFIG-ERROR with the given context."
  (error 'config-error :file file :line line :form form
                       :expected expected :got got :hint hint :detail detail))

;;; ---------------------------------------------------------------------------
;;; The readtable and the reader
;;; ---------------------------------------------------------------------------
;;
;; The reader runs in a readtable with every # dispatch macro removed.  That covers
;; #. (reader evaluation) and also #', #x, #\ and the rest: a configuration file is
;; data, and there is no data a config needs that # spells.

(in-package #:coppice.config)

(defun fail (detail &rest arguments)
  "Signal a COPPICE:CONFIG-ERROR with DETAIL and the given initargs."
  (apply #'error 'coppice:config-error :detail detail arguments))

(defparameter +max-file-size+ (* 512 1024)
  "Largest configuration file that is read, in octets.")

(defparameter +max-form-depth+ 32
  "Deepest nesting a configuration form may have.")

(defparameter +max-form-count+ 4096
  "Largest number of top-level forms a configuration file may hold.")

(defun forbidden-reader-macro (stream sub-character argument)
  "Refuse the # dispatch macro named by SUB-CHARACTER."
  (declare (ignore stream argument))
  (error 'coppice:config-error
         :detail (format nil "the #~C reader macro is not allowed in a configuration file"
                         sub-character)))

(defun make-config-readtable ()
  "A readtable in which every # dispatch macro signals a CONFIG-ERROR.

Returns the readtable.  The standard syntax for lists, symbols, strings and numbers is
kept, because a configuration file is made of those."
  (let ((readtable (copy-readtable nil)))
    (loop for code from 0 below 256
          for character = (code-char code)
          when (and character (get-dispatch-macro-character #\# character readtable))
            do (set-dispatch-macro-character #\# character
                                             #'forbidden-reader-macro readtable))
    readtable))

(defparameter *config-readtable* (make-config-readtable)
  "The readtable READ-CONFIG-FILE binds.")

(defun form-depth (form)
  "How deeply FORM nests, a list of atoms being depth 1.

A dotted form is refused by the caller, so every FORM here is a proper list."
  (if (consp form)
      (1+ (loop for item in form maximize (form-depth item)))
      0))

(defun proper-list-p (thing)
  "True when THING is a proper list."
  (and (listp thing)
       (loop for tail = thing then (cdr tail)
             while (consp tail)
             finally (return (null tail)))))

(defun skip-space-and-comments (stream)
  "Advance STREAM past whitespace and ; comments, and return nothing.

This is what lets READ-CONFIG-FILE report the line a form *starts* on: the position
after this call is the form's first character, not the tail of the previous line."
  (loop for character = (peek-char nil stream nil nil)
        while character
        do (cond
             ((member character '(#\Space #\Tab #\Newline #\Return #\Page))
              (read-char stream))
             ((char= character #\;)
              (read-line stream nil nil))
             (t (return)))))

(defun line-number (source position)
  "The one-based line number of POSITION in SOURCE."
  (1+ (count #\Newline source :end (min position (length source)))))

(defun read-config-file (path)
  "Read PATH as configuration data and return its forms and their line numbers.

PATH is a pathname or a string.  *READ-EVAL* is NIL, every # dispatch macro is refused,
the symbols are read into COPPICE.CONFIG, and a file larger than +MAX-FILE-SIZE+ or a
form deeper than +MAX-FORM-DEPTH+ or a file with more than +MAX-FORM-COUNT+ forms is a
CONFIG-ERROR.  Returns two values, the forms and the one-based line each starts on.
Signals CONFIG-ERROR for a missing file and for any reader error."
  (let ((path (pathname path)))
    (when (> (or (ignore-errors
                   (with-open-file (stream path :direction :input
                                                :element-type '(unsigned-byte 8)
                                                :if-does-not-exist nil)
                     (and stream (file-length stream))))
                 0)
             +max-file-size+)
      (fail (format nil "the file is larger than ~D octets" +max-file-size+)
                   :file (namestring path)))
    (handler-case
        (let ((source (uiop:read-file-string path)))
          (with-input-from-string (stream source)
            (let ((*read-eval* nil)
                  (*package* (find-package "COPPICE.CONFIG"))
                  (*readtable* *config-readtable*)
                  (forms '())
                  (lines '()))
              (loop for count from 0
                    do (skip-space-and-comments stream)
                       (let ((start (file-position stream)))
                         (when (eq (peek-char nil stream nil :eof) :eof)
                           (return))
                         (let ((form (read stream nil :eof)))
                           (when (eq form :eof) (return))
                           (when (>= count +max-form-count+)
                             (fail
                              (format nil "the file has more than ~D forms" +max-form-count+)
                              :file (namestring path)
                              :line (line-number source start)))
                           (unless (proper-list-p form)
                             (fail "a configuration form must be a proper list"
                                   :file (namestring path)
                                   :line (line-number source start)
                                   :form form))
                           (when (> (form-depth form) +max-form-depth+)
                             (fail
                              (format nil "the form nests deeper than ~D levels"
                                      +max-form-depth+)
                              :file (namestring path)
                              :line (line-number source start)
                              :form form))
                           (push form forms)
                           (push (line-number source start) lines))))
              (values (nreverse forms) (nreverse lines)))))
      (coppice:config-error (condition) (error condition))
      (error (condition)
        (fail (format nil "~A" condition)
                     :file (namestring path))))))

(in-package #:coppice)

;;; ---------------------------------------------------------------------------
;;; The schema
;;; ---------------------------------------------------------------------------

(defun layout-type-p (value)
  "True when VALUE names a layout this image has registered.

The registry is the answer rather than a list in this file: each policy registers itself
when its source loads (LAYOUT.lisp and src/layouts/), and a policy a user defines with
DEFINE-LAYOUT is therefore nameable in a configuration with no change here."
  (and (keywordp value) (member value (layout-types)) t))

(defparameter *layout-keys*
  '((:master-count . positive-integer)
    (:master-ratio . ratio)
    (:gaps . non-negative-integer)
    (:margin . non-negative-integer)
    (:column-width . positive-integer)
    (:extent-presets . extent-presets)
    (:default-extent . extent)
    (:step . non-negative-integer))
  "The options a layout section accepts, and the type each value must have.

The list is shared by every policy, and a policy reads the keys it knows: :MASTER-COUNT
and :MASTER-RATIO for master and stack, :COLUMN-WIDTH for scrolling, :STEP for stacking,
:GAPS and :MARGIN for all of them.  A key a policy does not read is accepted and
forgotten, because a schema that grew a key per policy would refuse a file that names a
key its chosen layout does not use -- and a user switching between two policies would
have to edit the file rather than the type.")

(defparameter *decoration-keys*
  '((:border-width . non-negative-integer)
    (:border-active . colour)
    (:border-inactive . colour)
    (:radius . non-negative-integer)
    (:background-active . colour)
    (:background-inactive . colour)
    (:bar . bar-mode)
    (:bar-height . non-negative-integer)
    (:bar-font . font-description)
    (:title-colour-active . colour)
    (:title-colour-inactive . colour)
    (:tab-max-width . positive-integer)
    (:tab-gap . non-negative-integer)
    (:bar-position . bar-position))
  "The options a decoration accepts, and the type each value must have.

The list is shared by (rule ...) and, with :CLIENT-SIDE added, by the (decoration ...)
section: a rule that overrides a frame's chrome says the same keys a section does.  A
colour is written in CSS order (#RRGGBB or #RRGGBBAA) and checked into the premultiplied
value the renderer stores, so a user never derives an integer or reorders the channels.")

(defparameter *decoration-section-keys*
  (append *decoration-keys* '((:client-side . boolean)))
  "What a (decoration ...) section accepts: the drawing keys, and the session's expectation.

:CLIENT-SIDE says the session expects its clients to draw their own decorations.  It is a
section key and not a rule key, because it is a statement about the protocol negotiation
with every client rather than about one window's chrome: a rule that changed it would
promise a client a mode the compositor had already answered.")

(defparameter *idle-keys*
  '((:timeout . duration)
    (:blank . duration)
    (:lock-command . command-line))
  "The options an (idle ...) section accepts, and the type each value must have.

:TIMEOUT is how long the session may go untouched before a lock is asked for, and
:BLANK how long before the screen goes black; both are seconds, and both are absolute
from the last input.  :LOCK-COMMAND is the program that holds the session, as a list of
words and arguments, because the compositor cannot lock itself: under ext-session-lock
the lock is a client's.  A section with no :TIMEOUT never locks and one with no :BLANK
never blanks, so the built-in default -- no section -- leaves the session awake.")

(defparameter *schema*
  `((:layout
     :positional ((:name . layout-name) (:type . layout-type))
     :keys ,*layout-keys*)
    (:workspace-layout
     :positional ((:workspace . workspace-name) (:type . layout-type))
     :keys ,*layout-keys*)
    (:region
     :positional ((:name . region-name))
     :keys ((:grouping . grouping)
            (:lifecycle . lifecycle)
            (:minimum . positive-integer)
            (:groups . group-name-list)
            (:workspace-count . positive-integer)
            (:layout . layout-form)
            ,@*layout-keys*))
    (:split
     :positional ((:direction . split-direction)
                  (:ratio . ratio)
                  (:first . region-operand)
                  (:second . region-operand))
     :keys ())
    (:group
     :positional ((:region . region-name) (:name . group-name))
     :keys ((:layout . layout-form) ,@*layout-keys*))
    (:output
     :positional ((:name . output-name))
     :keys ((:mode . output-mode)
            (:scale . positive-integer)))
    (:decoration
     :positional ()
     :keys ,*decoration-section-keys*)
    (:gaps
     :positional ()
     :keys ((:width . non-negative-integer)
            (:margin . non-negative-integer)))
    (:idle
     :positional ()
     :keys ,*idle-keys*)
    (:keyboard
     :positional ()
     :keys ((:rules . xkb-name)
            (:model . xkb-name)
            (:layout . xkb-name)
            (:variant . xkb-name)
            (:options . xkb-options)
            (:repeat-rate . positive-integer)
            (:repeat-delay . non-negative-integer)))
    (:cursor
     :positional ()
     :keys ((:size . cursor-size)
            (:theme . cursor-theme)))
    (:drag
     :positional ()
     :keys ((:modifier . drag-modifier)))
    ;; (env ...) is a list of NAME VALUE pairs rather than positional arguments, so its
    ;; body is read by CHECK-ENV-PAIRS and the schema only claims the name.
    (:env
     :positional ()
     :keys ())
    (:pointer
     :positional ()
     :keys ((:accel-speed . accel-speed)
            (:accel-profile . accel-profile)
            (:natural-scroll . boolean)
            (:focus-follows-mouse . boolean)
            (:focus-delay . focus-delay)))
    (:rule
     :positional ()
     :keys ((:app-id . app-id)
            (:title . title-string)
            (:output . output-name)
            (:region . region-name)
            (:workspace . group-name)
            (:float . boolean)
            (:size . window-size)
            (:reapply . boolean)
            (:layout . layout-form)
            ,@*layout-keys*
            ,@*decoration-keys*))
    (:layer-rule
     :positional ()
     :keys ((:namespace . namespace)
            (:layer . layer-name)
            (:output . output-name)
            (:exclusive . boolean)
            (:hide . boolean)))
    (:bind
     :positional ((:key . key-spec) (:action . command-form))
     :keys ()))
  "The configuration dialect: every section, its positional arguments and its keys.

A section is a proper list whose head names it, followed by exactly the positional
arguments its entry lists, followed by a keyword/value plist whose keys are all in its
:KEYS.  An unknown section, an unknown key or a wrong type is an error naming what was
expected and, where possible, what was probably meant.  A (region ...) section describes
a leaf of the screen, a (split ...) joins two regions into a tree, a (group ...) names a
group of a region and may give it its own layout, and a (rule ...) names a window by its
application id or title and says where it goes; a region and a group take the same
layout options a (layout ...) section does, because they end in the same object.

An (output ...) section is the one whose body is more sections rather than keys: its one
argument is the output's name and the rest of the form is a list of region, split and
group sections, which are checked together as that output's tree.  The entry here says so
-- one positional argument, no keys -- and PARSE-CONFIG is what reads the body, because a
schema of positional arguments and keys cannot describe a section that contains sections
(D162).")

(defparameter *modifier-names*
  `(("ALT" . ,input:+modifier-mod1+)
    ("META" . ,input:+modifier-mod1+)
    ("MOD1" . ,input:+modifier-mod1+)
    ("SUPER" . ,input:+modifier-mod4+)
    ("LOGO" . ,input:+modifier-mod4+)
    ("MOD4" . ,input:+modifier-mod4+)
    ("CTRL" . ,input:+modifier-control+)
    ("CONTROL" . ,input:+modifier-control+)
    ("SHIFT" . ,input:+modifier-shift+))
  "Modifier names a binding key may use, and the mask each sets.

Matching in the compositor is exact on the modifier mask, so the order names appear in
does not matter; the last name in a key specification is the key itself.")

(defparameter *command-schema*
  '(("QUIT" :function coppice:quit :arguments () :keys ())
    ("SWITCH-WORKSPACE" :function coppice:switch-workspace
     :arguments (workspace) :keys ((:region . region-name) (:output . output-name)))
    ("FOCUS-NEXT-WINDOW" :function coppice:focus-next-window :arguments () :keys ())
    ("FOCUS-PREVIOUS-WINDOW" :function coppice:focus-previous-window :arguments () :keys ())
    ("FOCUS-WINDOW" :function coppice:focus-window
     :arguments () :keys ((:direction . focus-direction)))
    ("MOVE-WINDOW" :function coppice:move-window
     :arguments () :keys ((:direction . move-direction)))
    ("MOVE-WINDOW-TO-WORKSPACE" :function coppice:move-window-to-workspace
     :arguments (workspace) :keys ((:follow . boolean)))
    ("CREATE-WORKSPACE" :function coppice:create-workspace
     :arguments () :keys ((:name . group-name) (:select . boolean)))
    ("DELETE-WORKSPACE" :function coppice:delete-workspace
     :arguments () :keys ((:workspace . group-name)))
    ("SET-LAYOUT" :function coppice:set-layout
     :arguments (layout-type) :keys ((:group . group-name)))
    ("CYCLE-LAYOUT" :function coppice:cycle-layout
     :arguments () :keys ((:group . group-name)))
    ("ROTATE-FRAME" :function coppice:rotate-frame
     :arguments () :keys ((:direction . step-direction)))
    ("SPLIT-REGION" :function coppice:split-region
     :arguments ()
     :keys ((:region . region-name) (:output . output-name)
            (:direction . split-direction) (:ratio . ratio) (:grouping . grouping)))
    ("RESIZE-COLUMN" :function coppice:resize-column
     :arguments (delta) :keys ((:group . group-name)))
    ("ADJUST-MASTER-RATIO" :function coppice:adjust-master-ratio
     :arguments (delta) :keys ((:group . group-name)))
    ("CYCLE-EXTENT" :function coppice:cycle-extent
     :arguments () :keys ((:direction . step-direction) (:group . group-name)))
    ("SET-EXTENT" :function coppice:set-extent
     :arguments (extent) :keys ((:group . group-name)))
    ("CONSUME-FRAME" :function coppice:consume-frame
     :arguments () :keys ((:group . group-name)))
    ("EXPEL-FRAME" :function coppice:expel-frame
     :arguments () :keys ((:group . group-name)))
    ("END-GRAB" :function coppice:end-grab :arguments () :keys ())
    ("MOVE-FLOATING" :function coppice:move-floating
     :arguments (move-direction)
     :keys ((:step . pixels) (:snap . boolean) (:grid . grid)))
    ("RESIZE-FLOATING" :function coppice:resize-floating
     :arguments (move-direction)
     :keys ((:step . pixels) (:snap . boolean) (:grid . grid)))
    ("OVERVIEW-TOGGLE" :function coppice:overview-toggle :arguments () :keys ())
    ("LOCK" :function coppice:lock-now :arguments () :keys ())
    ("TOGGLE-MAXIMIZED" :function coppice:toggle-maximized-window
     :arguments () :keys ())
    ("MINIMIZE" :function coppice:minimize-focused-window :arguments () :keys ())
    ("UNMINIMIZE" :function coppice:unminimize-window :arguments () :keys ())
    ("SPAWN" :function coppice:spawn-command :arguments (command-line) :keys ())
    ("CLOSE-WINDOW" :function coppice:close-window :arguments () :keys ())
    ("KILL-WINDOW" :function coppice:kill-window :arguments () :keys ())
    ("MOVE-TO-SCRATCHPAD" :function coppice:move-window-to-scratchpad
     :arguments () :keys ())
    ("SCRATCHPAD-TOGGLE" :function coppice:scratchpad-toggle
     :arguments () :keys ()))
  "The commands a binding action may call.

An action is `(COMMAND ARGUMENT... :KEY VALUE ...)`: the positional arguments are what
the command needs to be told, and the keyword arguments are what it may also be told --
(DIRECTION :NEXT), (RATIO 1/2).  The command must be one of these with the argument
count its :ARGUMENTS lists and only the keys its :KEYS lists, each checked against the
same types a section's values are.  A command form is data until APPLY-CONFIG turns it
into a closure, which is what keeps a config file from being code; an argument that
names a group is checked against the group names the session and the file declare.")

(defparameter *user-commands* '()
  "Commands a configuration defined, as entries shaped like *COMMAND-SCHEMA*'s.

A user command is an ordinary function plus a registry entry, because only names the
image did not have at build time need a registry: the built-ins are functions the schema
happens to know.  Entries carry :OPTIONAL (positional arguments that may be left out),
:REST (a command that takes any number of arguments) and :DOC; a user argument's type is
ANY, because the function's own code is the only thing that knows what it wants.")

(defun command-entry (name)
  "The command entry called NAME, built-in or defined by a configuration, or NIL."
  (or (assoc name *command-schema* :test #'string=)
      (assoc name *user-commands* :test #'string=)))

(defun parse-command-lambda-list (lambda-list)
  "LAMBDA-LIST as four values: required count, optional count, keys and rest-p.

Only what the checker needs is read: a required positional argument is a symbol, an
optional one is a symbol or (symbol default), a keyword argument is a symbol or
(symbol default) and becomes a :KEYWORD option.  Signals an error for a lambda-list
keyword a command cannot use, because a binding's check must not silently ignore it."
  (let ((required 0) (optional 0) (keys '()) (rest-p nil) (mode :required))
    (dolist (item lambda-list)
      (cond
        ((eq item '&optional) (setf mode :optional))
        ((eq item '&key) (setf mode :key))
        ((eq item '&rest) (setf mode :rest))
        ((eq item '&allow-other-keys) nil)
        ((member item '(&aux &body &whole &environment))
         (error "DEFINE-COMMAND: ~S is not supported in a command's lambda list" item))
        (t
         (ecase mode
           (:required
            (unless (symbolp item)
              (error "DEFINE-COMMAND: ~S is not a position argument" item))
            (incf required))
           (:optional
            (incf optional))
           (:key
            (let ((key (if (consp item) (first item) item)))
              (unless (symbolp key)
                (error "DEFINE-COMMAND: ~S is not a keyword argument" item))
              (push (cons (intern (symbol-name key) :keyword) 'any) keys)))
           (:rest (setf rest-p t))))))
    (values required optional (nreverse keys) rest-p)))

(defun register-command (name lambda-list doc)
  "Register NAME, a function defined by DEFINE-COMMAND, as a binding's command.

LAMBDA-LIST is read for the arity the checker must enforce: a binding may pass the
required arguments and any of the optional ones, and a &REST command any number.  A
definition with the same name replaces the previous one, which is what a reload means."
  (multiple-value-bind (required optional keys rest-p)
      (parse-command-lambda-list lambda-list)
    (let ((entry (list (string-upcase (symbol-name name))
                       :function name
                       :arguments (make-list required :initial-element 'any)
                       :optional (make-list optional :initial-element 'any)
                       :keys keys
                       :rest rest-p
                       :doc (or doc "")
                       :user t)))
      (setf *user-commands*
            (cons entry (remove (string-upcase (symbol-name name)) *user-commands*
                                :key #'first :test #'string=)))
      name)))

(defmacro define-command (name lambda-list &body body)
  "Define NAME as an ordinary function and register it as a command a binding may call.

NAME is a symbol, LAMBDA-LIST an ordinary lambda list (required, optional, keyword and
rest arguments, as the documentation shows) and BODY the function's body, optionally
starting with a docstring.  The function is defined where the form is written -- in a
configuration that is COPPICE-USER -- so a binding, the eval channel, a REPL and another
command call the same function.  The registry entry is what lets BIND check the name and
the argument count before anything runs, and what (COMMANDS) lists."
  (let ((doc (and body (stringp (first body)) (first body))))
    `(progn
       (defun ,name ,lambda-list ,@body)
       (register-command ',name ',lambda-list ,doc)
       ',name)))

(defun command-documentation (entry)
  "The docstring of command ENTRY: its own, or the function's when it says nothing.

A built-in command is an ordinary function that already documents itself, so the registry
does not repeat the words: a schema entry carries no :DOC and (COMMANDS) answers the
function's docstring.  An explicit :DOC wins, which is where a command's wording for a
binding may differ from the function's."
  (or (getf (rest entry) :doc)
      (let ((function (getf (rest entry) :function)))
        (and (symbolp function) (documentation function 'function)))
      ""))

(defun commands ()
  "Every command a binding may name, built-in and defined by a configuration.

Each answer is a plist of :NAME, :FUNCTION, :DOC, :ARGUMENTS (the required positional
type names), :KEYS (the option keys) and :USER (true for a configuration's own).  This
is the list a person reads to find out what (bind ...) accepts."
  (loop for entry in (append *command-schema* *user-commands*)
        collect (list :name (first entry)
                      :function (getf (rest entry) :function)
                      :doc (command-documentation entry)
                      :arguments (getf (rest entry) :arguments)
                      :keys (mapcar #'car (getf (rest entry) :keys))
                      :user (and (getf (rest entry) :user) t))))

;;; ---------------------------------------------------------------------------
;;; Suggestions and small checks
;;; ---------------------------------------------------------------------------

(defun levenshtein (a b)
  "The edit distance between strings A and B."
  (let* ((la (length a))
         (lb (length b))
         (previous (make-array (1+ lb) :initial-contents (loop for j to lb collect j)))
         (current (make-array (1+ lb))))
    (loop for i from 1 to la
          do (setf (aref current 0) i)
             (loop for j from 1 to lb
                   for cost = (if (char-equal (char a (1- i)) (char b (1- j))) 0 1)
                   do (setf (aref current j)
                            (min (1+ (aref current (1- j)))
                                 (1+ (aref previous j))
                                 (+ cost (aref previous (1- j))))))
             (rotatef previous current))
    (aref previous lb)))

(defun closest-name (name candidates)
  "The candidate closest to NAME, or NIL when none is close enough.

NAMES and CANDIDATES are compared case-insensitively.  A candidate wins when the edit
distance is at most 2 or when it starts with NAME, which covers both a typo
(:master-cont) and a truncation (:master)."
  (let* ((name (string-upcase name))
         (best nil)
         (best-distance 3))
    (dolist (candidate candidates)
      (let* ((candidate (string-upcase candidate))
             (distance (levenshtein name candidate)))
        (when (or (<= distance 2)
                  (and (<= (length name) (length candidate))
                       (string= name candidate :end2 (length name))))
          (when (< distance best-distance)
            (setf best candidate best-distance distance)))))
    best))

(defun name-string (value)
  "VALUE as a name when it is a string, a symbol or a keyword, else NIL.

A file may write a name as a keyword (:left), an unquoted symbol (left) or a string
(\"left\"); the three mean the same name, so the checker turns them into one spelling
before anything is looked up in them."
  (typecase value
    (string value)
    (symbol (string value))
    (t nil)))

(defun closest-from (value candidates)
  "The hint that suggests the closest of CANDIDATES to VALUE, or NIL."
  (let ((name (name-string value)))
    (and name
         (let ((close (closest-name name candidates)))
           (and close (format nil "did you mean ~A?" close))))))

(defun enumeration-hint (value candidates)
  "A hint for VALUE, which should be one of CANDIDATES: the closest, or the list."
  (or (closest-from value candidates)
      (format nil "one of ~{~A~^, ~}" candidates)))

(defun check-key-spec (spec file line)
  "Parse SPEC, a key specification such as \"Super+Shift+1\".

Returns two values, the modifier mask and the key name.  A name that is not a string,
an unknown modifier, a repeated modifier and an empty key name are CONFIG-ERRORS."
  (unless (and (stringp spec) (plusp (length spec)))
    (config-fail "a binding key must be a non-empty string"
                 :file file :line line :expected "a key such as \"Super+Return\"" :got spec))
  (let* ((parts (uiop:split-string spec :separator "+"))
         (key (string-trim " " (first (last parts))))
         (modifiers (butlast parts))
         (mask 0)
         (seen '()))
    (when (zerop (length key))
      (config-fail "a binding key cannot be empty" :file file :line line :got spec))
    (dolist (name modifiers)
      (let* ((name (string-upcase (string-trim " " name)))
             (entry (assoc name *modifier-names* :test #'string=)))
        (unless entry
          (config-fail (format nil "unknown modifier ~S in ~S" name spec)
                       :file file :line line :expected "a modifier name" :got name
                       :hint (let ((close (closest-name name (mapcar #'car *modifier-names*))))
                               (and close (format nil "did you mean ~A?" close)))))
        (when (member name seen :test #'string=)
          (config-fail (format nil "the modifier ~S appears twice in ~S" name spec)
                       :file file :line line :got spec))
        (push name seen)
        (setf mask (logior mask (cdr entry)))))
    (values mask key)))

(defun parse-size-value (value)
  "VALUE as (WIDTH HEIGHT) from a string such as \"800x600\" or a two-element list.

Both numbers must be positive integers, so a size of zero or a fraction is not a size.
Returns NIL when VALUE is neither form, which is what lets a checker report its own
message for the section it is reading."
  (let ((size (if (stringp value)
                  (let* ((text (string-trim " " value))
                         (at (position #\x text)))
                    (and at
                         (list (parse-integer text :end at :junk-allowed t)
                               (parse-integer text :start (1+ at) :junk-allowed t))))
                  (and (config:proper-list-p value) (= 2 (length value))
                       (copy-list value)))))
    (and size
         (every (lambda (dimension) (and (integerp dimension) (plusp dimension)))
                size)
         size)))

(defvar *environment-name-characters*
  "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_"
  "The characters an environment variable name may contain besides its first.")

(defun check-env-name (value file line)
  "VALUE as an environment variable name, or a CONFIG-ERROR.

A name is a string of letters, digits and underscores that does not start with a digit:
the shape a shell may pass and `env' accepts.  Case is kept, because the kernel keeps it."
  (unless (and (stringp value) (plusp (length value))
               (not (find (char value 0) "0123456789"))
               (every (lambda (character)
                        (find character *environment-name-characters*))
                      value))
    (config-fail (format nil "~S is not an environment variable name" value)
                 :file file :line line
                 :expected "a name such as \"MOZ_ENABLE_WAYLAND\""
                 :got value
                 :hint "letters, digits and underscores, not starting with a digit"))
  value)

(defun check-env-pairs (arguments file line)
  "ARGUMENTS as an alist of (NAME . VALUE) environment pairs.

ARGUMENTS is the rest of an (env ...) form: alternating names and values, so an odd count
is one word without its partner.  A name appears once, because two values for one variable
is a file disagreeing with itself rather than a last-one-wins overlay; the value may be
any string, including an empty one, which unsets nothing but sets nothing either."
  (unless (evenp (length arguments))
    (config-fail "an (env ...) section takes NAME VALUE pairs"
                 :file file :line line
                 :expected "an even number of strings, such as \"MOZ_ENABLE_WAYLAND\" \"1\""
                 :got (length arguments)
                 :hint "the last name has no value"))
  (let ((pairs '()))
    (loop for (name value) on arguments by #'cddr
          do (let ((name (check-env-name name file line)))
               (unless (stringp value)
                 (config-fail (format nil "the value of ~A must be a string" name)
                              :file file :line line
                              :expected "a string, such as \"1\" or \"wayland;xcb\""
                              :got value))
               (when (assoc name pairs :test #'string=)
                 (config-fail (format nil "the variable ~A is set twice" name)
                              :file file :line line
                              :expected "one value per name"
                              :got name
                              :hint "delete the earlier pair"))
               (push (cons name value) pairs)))
    (nreverse pairs)))

(defun check-value (type value section key file line)
  "Check VALUE against TYPE and return it, or signal a CONFIG-ERROR.

TYPE is one of the type names the schema uses.  SECTION and KEY name where the value
was found, and FILE and LINE locate it for the report."
  (flet ((wrong (expected)
           (config-fail (format nil "~A ~A must be ~A, not ~S" key section expected value)
                        :file file :line line :expected expected :got value)))
    (ecase type
      (layout-name
       (unless (eq value :default)
         (config-fail "only the layout named :default can be configured"
                      :file file :line line :expected :default :got value
                      :hint "write (layout :default :master ...)"))
       value)
      (layout-type
       (unless (layout-type-p value)
         (config-fail (format nil "unknown layout type ~S" value)
                      :file file :line line
                      :expected (format nil "one of ~{~S~^, ~}" (layout-types))
                      :got value
                      :hint (let ((close (closest-name (string value)
                                                       (mapcar #'string (layout-types)))))
                              (and close (format nil "did you mean :~A?"
                                                 (string-downcase close))))))
       value)
      (workspace-name
       (unless (and (stringp value) (plusp (length value)))
         (wrong "a non-empty workspace name"))
       value)
      (positive-integer
       (unless (and (integerp value) (plusp value)) (wrong "a positive integer"))
       value)
      (non-negative-integer
       (unless (and (integerp value) (not (minusp value)))
         (wrong "a non-negative integer"))
       value)
      (extent
       (unless (and (realp value) (< 0 value 1.001))
         (config-fail (format nil "~A ~A must be a fraction of the region's width, not ~S"
                              key section value)
                      :file file :line line
                      :expected "a fraction greater than 0 and at most 1" :got value
                      :hint "1/3, 0.5 or 1 are the presets; 1 is the whole region"))
       (coerce (min 1 value) 'single-float))
      (extent-presets
       (unless (and (config:proper-list-p value) value
                    (every (lambda (extent) (and (realp extent) (< 0 extent 1.001)))
                           value))
         (config-fail (format nil "~A ~A must be a list of fractions, not ~S"
                              key section value)
                      :file file :line line
                      :expected "a list such as (1/3 1/2 2/3 1)" :got value
                      :hint "each one greater than 0 and at most 1, in the order a key steps"))
       (loop for extent in value collect (coerce (min 1 extent) 'single-float)))
      (ratio
       (unless (and (realp value) (<= 0.1 value 0.9))
         (config-fail (format nil "~A ~A must be a number from 0.1 to 0.9, not ~S"
                              key section value)
                      :file file :line line
                      :expected "a share from 0.1 to 0.9" :got value
                      :hint "a share such as 0.6 or 1/2"))
       (coerce value 'single-float))
      (grouping
       (let ((keyword (and (name-string value)
                           (intern (string-upcase (name-string value)) :keyword))))
         (unless (member keyword '(:desktops :tags))
           (config-fail (format nil "~A ~A must be :DESKTOPS or :TAGS, not ~S"
                                key section value)
                        :file file :line line
                        :expected "one of :DESKTOPS, :TAGS" :got value
                        :hint (enumeration-hint value '(":DESKTOPS" ":TAGS"))))
         keyword))
      (lifecycle
       (let ((keyword (and (name-string value)
                           (intern (string-upcase (name-string value)) :keyword))))
         (unless (member keyword '(:fixed :dynamic))
           (config-fail (format nil "~A ~A must be :FIXED or :DYNAMIC, not ~S"
                                key section value)
                        :file file :line line
                        :expected "one of :FIXED, :DYNAMIC" :got value
                        :hint (enumeration-hint value '(":FIXED" ":DYNAMIC"))))
         keyword))
      (region-name
       (let ((name (name-string value)))
         (unless (and name (plusp (length name)))
           (wrong "a region name such as :left"))
         (string-downcase name)))
      (output-mode
       (let ((size (parse-size-value value)))
         (unless size
           (config-fail (format nil "~A ~A must be a size such as \"1920x1080\" or (1920 1080), not ~S"
                                key section value)
                        :file file :line line
                        :expected "a size such as \"1920x1080\"" :got value))
         (list :width (first size) :height (second size))))
      (window-size
       (let ((size (parse-size-value value)))
         (unless size
           (config-fail (format nil "~A ~A must be a size such as \"800x600\" or (800 600), not ~S"
                                key section value)
                        :file file :line line
                        :expected "a size such as \"800x600\" or (800 600)" :got value
                        :hint "both numbers are layout pixels, and a floating window takes them"))
         size))
      (xkb-name
       (let ((name (name-string value)))
         (unless name
           (wrong "a keyboard name such as \"us\" or \"pc105\""))
         (string-trim " " name)))
      (xkb-options
       (cond
         ((stringp value)
          (string-trim " " value))
         ((and (config:proper-list-p value)
               (every (lambda (item) (and (stringp item) (plusp (length item)))) value))
          (format nil "~{~A~^,~}" value))
         (t
          (wrong "a string such as \"compose:ralt,caps:escape\" or a list of options"))))
      (cursor-size
       (unless (and (integerp value) (<= 8 value 256))
         (config-fail (format nil "~A ~A must be a whole number of pixels from 8 to 256, not ~S"
                              key section value)
                      :file file :line line
                      :expected "a size in pixels, such as 24" :got value
                      :hint "the built-in picture is 16 pixels; a 2x screen is why 24 and 32 exist"))
       value)
      (cursor-theme
       (let ((name (name-string value)))
         (unless (and name (plusp (length name))
                      (not (find #\/ name)) (not (find #\\ name)))
           (config-fail (format nil "~A ~A must be a theme name, not ~S"
                                key section value)
                        :file file :line line
                        :expected "a name such as \"Adwaita\"" :got value
                        :hint "a directory under ~/.icons or /usr/share/icons, with no path in it"))
         (string-trim " " name)))
      (drag-modifier
       (let ((keyword (and (name-string value)
                           (intern (string-upcase (name-string value)) :keyword))))
         (unless (member keyword '(:super :alt :ctrl))
           (config-fail (format nil "~A ~A must be :SUPER, :ALT or :CTRL, not ~S"
                                key section value)
                        :file file :line line
                        :expected "one of :SUPER, :ALT, :CTRL" :got value
                        :hint (enumeration-hint value '(":SUPER" ":ALT" ":CTRL"))))
         keyword))
      (accel-speed
       (unless (and (realp value) (<= -1 value 1))
         (config-fail (format nil "~A ~A must be a number from -1 to 1, not ~S"
                              key section value)
                      :file file :line line
                      :expected "a speed from -1 to 1, with 0 the device's own" :got value
                      :hint "0.2 is faster, -0.2 slower, 0 leaves the device's speed"))
       (coerce value 'single-float))
      (accel-profile
       (let ((keyword (and (name-string value)
                           (intern (string-upcase (name-string value)) :keyword))))
         (unless (member keyword '(:flat :adaptive))
           (config-fail (format nil "~A ~A must be :FLAT or :ADAPTIVE, not ~S"
                                key section value)
                        :file file :line line
                        :expected "one of :FLAT, :ADAPTIVE" :got value
                        :hint (enumeration-hint value '(":FLAT" ":ADAPTIVE"))))
         keyword))
      (focus-delay
       (unless (and (realp value) (not (minusp value)))
         (config-fail (format nil "~A ~A must be a number of seconds, not ~S"
                              key section value)
                      :file file :line line
                      :expected "a non-negative number of seconds" :got value
                      :hint "0.15 rests the pointer for 150 ms; 0 follows it at once"))
       (coerce value 'single-float))
      (output-name
       (let ((name (name-string value)))
         (unless (and name (plusp (length name)))
           (config-fail (format nil "~A ~A must name an output, and ~S is not a name"
                                key section value)
                        :file file :line line
                        :expected "an output name such as \"eDP-1\"" :got value))
         ;; Kept as written: a connector name is a label, and the comparison that
         ;; matters is case-insensitive, so downcasing here would only lose the
         ;; spelling the person sees on the monitor.
         (string-trim " " name)))
      (app-id
       (unless (and (stringp value) (plusp (length value)))
         (wrong "an application id such as \"firefox\""))
       value)
      (namespace
       (let ((name (name-string value)))
         (unless (and name (plusp (length name)))
           (wrong "a namespace such as \"waybar\""))
         name))
      (layer-name
       (let ((keyword (and (name-string value)
                           (intern (string-upcase (name-string value)) :keyword))))
         (unless (member keyword '(:background :bottom :top :overlay))
           (config-fail (format nil "~A ~A must be a layer, not ~S" key section value)
                        :file file :line line
                        :expected "one of :BACKGROUND, :BOTTOM, :TOP, :OVERLAY"
                        :got value
                        :hint (enumeration-hint value
                                                '(":BACKGROUND" ":BOTTOM"
                                                  ":TOP" ":OVERLAY"))))
         keyword))
      (title-string
       (unless (and (stringp value) (plusp (length value)))
         (wrong "a title such as \"Picture-in-Picture\""))
       value)
      (colour
       (or (parse-colour value)
           (config-fail (format nil "~A ~A must be a colour such as \"#4a90d9\", not ~S"
                                key section value)
                        :file file :line line
                        :expected "a colour as \"#RRGGBB\" or \"#RRGGBBAA\""
                        :got value
                        :hint "six or eight hexadecimal digits after a #, with alpha last")))
      (bar-mode
       (let ((keyword (and (name-string value)
                           (intern (string-upcase (name-string value)) :keyword))))
         (unless (member keyword '(:auto :always :never))
           (config-fail (format nil "~A ~A must be :AUTO, :ALWAYS or :NEVER, not ~S"
                                key section value)
                        :file file :line line
                        :expected "one of :AUTO, :ALWAYS, :NEVER" :got value
                        :hint (enumeration-hint value '(":AUTO" ":ALWAYS" ":NEVER"))))
         keyword))
      (bar-position
       (let ((keyword (and (name-string value)
                           (intern (string-upcase (name-string value)) :keyword))))
         (unless (member keyword '(:top :bottom))
           (config-fail (format nil "~A ~A must be :TOP or :BOTTOM, not ~S"
                                key section value)
                        :file file :line line
                        :expected "one of :TOP, :BOTTOM" :got value
                        :hint (enumeration-hint value '(":TOP" ":BOTTOM"))))
         keyword))
      (duration
       (unless (and (realp value) (plusp value))
         (config-fail (format nil "~A ~A must be a number of seconds greater than zero, not ~S"
                              key section value)
                      :file file :line line
                      :expected "a positive number of seconds" :got value
                      :hint "seconds from the last input, such as 300 or 5.5"))
       (coerce value 'double-float))
      (command-line
       (unless (and (config:proper-list-p value) value
                    (every (lambda (word) (and (stringp word) (plusp (length word))))
                           value))
         (config-fail (format nil "~A ~A must be a program and its arguments, such as (\"swaylock\" \"-f\"), not ~S"
                              key section value)
                      :file file :line line
                      :expected "a non-empty list of words"
                      :got value
                      :hint "one string per word, starting with the program"))
       (copy-list value))
      (font-description
       (unless (and (stringp value)
                    (plusp (length (string-trim " " value)))
                    (not (find #\Newline value)))
         (wrong "a font description such as \"Inter 10\""))
       value)
      (any value)
      (boolean
       (unless (or (eq value t) (null value))
         (wrong "t or nil"))
       value)
      (group-name
       (let ((name (name-string value)))
         (unless (and name (plusp (length name)))
           (wrong "a non-empty group name"))
         (if (stringp value) name (string-downcase name))))
      (group-name-list
       (unless (and (config:proper-list-p value) value)
         (wrong "a list of group names such as (\"code\" \"web\")"))
       (let ((names (loop for item in value
                          collect (check-value 'group-name item section key file line))))
         (loop for (name . rest) on names
               when (member name rest :test #'string-equal)
                 do (config-fail (format nil "the group ~S appears twice in ~A" name key)
                                 :file file :line line
                                 :expected "distinct group names" :got value))
         names))
      (delta
       (unless (and (realp value) (not (zerop value)) (<= -4096 value 4096))
         (config-fail (format nil "~A ~A must be a non-zero number, not ~S"
                              key section value)
                      :file file :line line
                      :expected "a step such as 0.05 or 40" :got value))
       value)
      (step-direction
       (let ((keyword (and (name-string value)
                           (intern (string-upcase (name-string value)) :keyword))))
         (unless (member keyword '(:next :previous))
           (config-fail (format nil "~A ~A must be :NEXT or :PREVIOUS, not ~S"
                                key section value)
                        :file file :line line
                        :expected "one of :NEXT, :PREVIOUS" :got value
                        :hint (enumeration-hint value '(":NEXT" ":PREVIOUS"))))
         keyword))
      (focus-direction
       (let ((keyword (and (name-string value)
                           (intern (string-upcase (name-string value)) :keyword))))
         (unless (member keyword '(:next :previous :left :right :up :down))
           (config-fail (format nil "~A ~A must be a direction, not ~S" key section value)
                        :file file :line line
                        :expected "one of :NEXT, :PREVIOUS, :LEFT, :RIGHT, :UP, :DOWN"
                        :got value
                        :hint (enumeration-hint value '(":NEXT" ":PREVIOUS" ":LEFT"
                                                        ":RIGHT" ":UP" ":DOWN"))))
         keyword))
      (move-direction
       (let ((keyword (and (name-string value)
                           (intern (string-upcase (name-string value)) :keyword))))
         (unless (member keyword '(:left :right :up :down))
           (config-fail (format nil "~A ~A must be :LEFT, :RIGHT, :UP or :DOWN, not ~S"
                                key section value)
                        :file file :line line
                        :expected "one of :LEFT, :RIGHT, :UP, :DOWN" :got value
                        :hint (enumeration-hint value '(":LEFT" ":RIGHT" ":UP" ":DOWN"))))
         keyword))
      (pixels
       (unless (and (integerp value) (not (zerop value)) (<= -4096 value 4096))
         (config-fail (format nil "~A ~A must be a non-zero whole number of pixels, not ~S"
                              key section value)
                      :file file :line line
                      :expected "a step in pixels, such as 8 or -8" :got value))
       value)
      (grid
       (unless (or (null value)
                   (and (integerp value) (plusp value) (<= value 4096)))
         (config-fail (format nil "~A ~A must be a whole number of pixels from 1 to 4096, or nil, not ~S"
                              key section value)
                      :file file :line line
                      :expected "a grid step in pixels, such as 16, or nil for no grid"
                      :got value))
       value)
      (split-direction
       (let ((keyword (and (name-string value)
                           (intern (string-upcase (name-string value)) :keyword))))
         (unless (member keyword '(:row :column))
           (config-fail (format nil "split ~A must be :ROW or :COLUMN, not ~S"
                                key value)
                        :file file :line line
                        :expected "one of :ROW, :COLUMN" :got value
                        :hint (enumeration-hint value '(":ROW" ":COLUMN"))))
         keyword))
      (region-operand
       (if (and (config:proper-list-p value) (consp value) (symbolp (first value))
                (string-equal (symbol-name (first value)) "SPLIT"))
           (check-split-form value file line)
           (list :kind :region
                 :name (check-value 'region-name value section key file line))))
      (layout-form
       (cond
         ((keywordp value)
          (list :type (check-value 'layout-type value section key file line)))
         ((and (config:proper-list-p value) (consp value) (symbolp (first value)))
          (check-layout-form value file line))
         (t (wrong "a layout type such as :dwindle, or a form (:dwindle :gaps 8)"))))
      (key-spec (progn (check-key-spec value file line) value))
      (command-form value))))

(defun check-command-options (options allowed name file line)
  "Check OPTIONS, the keyword arguments of a command form, against ALLOWED.

ALLOWED is the alist of keys and types the command declares in *COMMAND-SCHEMA*.  An odd
list, a non-keyword and an unknown key are CONFIG-ERRORS, and an unknown key names the
closest known one.  Returns the checked plist, in the order the file wrote it."
  (unless (evenp (length options))
    (config-fail (format nil "~A has a key with no value" name)
                 :file file :line line :form options
                 :expected "keyword/value pairs" :got options))
  (let ((checked '()))
    (loop for (key value) on options by #'cddr
          do (unless (keywordp key)
               (config-fail (format nil "~A's options are keywords, and ~S is not one"
                                    name key)
                            :file file :line line :expected "a keyword" :got key))
             (let ((type (cdr (assoc key allowed))))
               (unless type
                 (config-fail (format nil "~A takes no option ~S" name key)
                              :file file :line line
                              :expected (mapcar #'car allowed) :got key
                              :hint (let ((close (closest-name
                                                  (symbol-name key)
                                                  (mapcar (lambda (pair)
                                                            (symbol-name (car pair)))
                                                          allowed))))
                                      (and close (format nil "did you mean :~A?"
                                                         (string-downcase close))))))
               (push key checked)
               (push (check-value type value name key file line) checked)))
    (nreverse checked)))

(defun check-workspace-argument (argument known-workspaces name file line)
  "Check ARGUMENT, a group a command names, against the group names that exist.

KNOWN-WORKSPACES, when non-NIL, is what the session and the file declare, so a command
that names a group nobody has is refused with the list of names it could have meant.  A
number is an index into the focused region's groups, and :NEXT or :PREVIOUS is the step a
command takes from the group being shown.  NAME is the command, for the report."
  (cond
    ((member argument '(:next :previous)) argument)
    ((stringp argument)
     (when (and known-workspaces
                (not (member argument known-workspaces :test #'string=)))
       (config-fail (format nil "there is no workspace named ~S" argument)
                    :file file :line line
                    :expected (format nil "one of ~{~S~^, ~}" known-workspaces)
                    :got argument))
     argument)
    ((integerp argument)
     (when (and known-workspaces
                (not (<= 0 argument (1- (length known-workspaces)))))
       (config-fail (format nil "there is no workspace at index ~D" argument)
                    :file file :line line
                    :expected (format nil "an index from 0 to ~D"
                                      (1- (length known-workspaces)))
                    :got argument))
     argument)
    (t (config-fail (format nil "~A takes a group name or an index" name)
                    :file file :line line
                    :expected "a string or an integer" :got argument))))

(defun check-command (form known-workspaces file line)
  "Check that FORM is an allowed command form and return its function and arguments.

KNOWN-WORKSPACES, when non-NIL, is the list of workspace names that exist, so that a
:SWITCH-WORKSPACE argument can be checked against them.  The form is the command, its
positional arguments and then its keyword arguments -- (ROTATE-FRAME :DIRECTION :NEXT) --
each checked against what the command declares.  Returns three values, the function
designator, the positional argument list and the checked keyword plist."
  (unless (and (config:proper-list-p form) (consp form) (symbolp (first form)))
    (config-fail "a binding action must be a command form such as (quit)"
                 :file file :line line :expected "a command form" :got form))
  (let* ((name (symbol-name (first form)))
         (entry (command-entry name)))
    (unless entry
      (config-fail (format nil "unknown command ~S" (first form))
                   :file file :line line
                   :expected "a command from the configuration dialect"
                   :got (first form)
                   :hint (let ((close (closest-name name (mapcar #'first (append
                                                                          *command-schema*
                                                                          *user-commands*)))))
                           (and close (format nil "did you mean ~A?" close)))))
    (let* ((given (rest form))
           (required (getf (rest entry) :arguments))
           (optional (getf (rest entry) :optional))
           (declared (getf (rest entry) :keys))
           (minimum (length required))
           (maximum (and (not (getf (rest entry) :rest))
                         (+ minimum (length optional))))
           ;; Position arguments may themselves be keywords -- (move-floating :left)
           ;; is a direction -- so where the options begin is decided rather than
           ;; guessed: after the required arguments, a keyword starts the options when
           ;; no optional position is left to fill, or when it is a declared option.
           (split
             (loop for index from minimum below (length given)
                   for item = (nth index given)
                   when (and (keywordp item)
                             (or (>= (- index minimum) (length optional))
                                 (assoc item declared)))
                     return index))
           (positionals (subseq given 0 (or split (length given))))
           (options (if split (subseq given split) '())))
      (when (< (length positionals) minimum)
        (config-fail (format nil "~A takes ~D argument~:P, not ~D"
                             name minimum (length positionals))
                     :file file :line line :expected required :got given))
      (when (and maximum (> (length positionals) maximum))
        (config-fail (if (= minimum maximum)
                         (format nil "~A takes ~D argument~:P, not ~D"
                                 name minimum (length positionals))
                         (format nil "~A takes between ~D and ~D arguments, not ~D"
                                 name minimum maximum (length positionals)))
                     :file file :line line :expected required :got given))
      (loop for argument in positionals
            for validator in (append required optional)
            do (if (eq validator 'workspace)
                   (check-workspace-argument argument known-workspaces name file line)
                   (check-value validator argument name validator file line)))
      (values (getf (rest entry) :function)
              positionals
              (check-command-options options (getf (rest entry) :keys)
                                     name file line)))))

;;; ---------------------------------------------------------------------------
;;; Parsing
;;; ---------------------------------------------------------------------------

(defun find-section (name)
  "The schema entry whose section name is NAME, compared case-insensitively."
  (find (string-upcase (string name)) *schema*
        :key (lambda (entry) (string-upcase (string (first entry))))
        :test #'string=))

(defun section-keys (entry)
  "The option keys ENTRY allows, as keywords."
  (mapcar #'car (getf (rest entry) :keys)))

(defun decoration-options (options)
  "The decoration keys present in OPTIONS, as a plist in the schema's own order.

OPTIONS is a section's checked keyword/value list.  A (rule ...) may carry any of the
decoration keys among its own, so this is what separates the chrome a rule overrides
from the placement it asks for.  Returns the plist, empty when the rule overrides
nothing."
  (loop for (key . type) in *decoration-keys*
        when (member key options)
          append (list key (getf options key))))

(defun check-options (options entry file line section-name)
  "Check OPTIONS, a keyword/value list, against ENTRY's allowed keys and types.

Returns the plist of checked options, not the one the file wrote, so a section builder
reads the value that was checked -- a :groups list of names, a :layout spec -- rather
than the raw form.  An odd list, a non-keyword key, an unknown key and a repeated key
are CONFIG-ERRORS; an unknown key names the closest known one."
  (unless (evenp (length options))
    (config-fail (format nil "~A has a key with no value" section-name)
                 :file file :line line :form options
                 :expected "keyword/value pairs" :got options))
  (let ((checked '()))
    (loop for (key value) on options by #'cddr
          do (unless (keywordp key)
               (config-fail (format nil "~A's options are keywords, and ~S is not one"
                                    section-name key)
                            :file file :line line :expected "a keyword" :got key))
             (let ((type (cdr (assoc key (getf (rest entry) :keys)))))
               (unless type
                 (config-fail (format nil "unknown option ~S for ~A" key section-name)
                              :file file :line line
                              :expected (section-keys entry) :got key
                              :hint (let ((close (closest-name (symbol-name key)
                                                               (mapcar #'symbol-name
                                                                       (section-keys entry)))))
                                      (and close (format nil "did you mean :~A?"
                                                         (string-downcase close))))))
               (push key checked)
               (push (check-value type value section-name key file line) checked)))
    (nreverse checked)))

(defun check-layout-form (form file line)
  "Check FORM, a layout written (TYPE :KEY VALUE ...), and return its spec plist.

This is the layout a (region ...) and a (group ...) section name with :LAYOUT: the same
type and option checking the (layout ...) section does, with the type inside the form
instead of in a positional that also says which layout is being set.  The options are
checked against the shared layout keys, so a user-written policy's name is as legal here
as in a (layout ...) section and its options are the same six."
  (unless (and (config:proper-list-p form) (consp form))
    (config-fail "a layout form is (TYPE :KEY VALUE ...)"
                 :file file :line line :expected "a layout form" :got form))
  (let ((head (first form)))
    (unless (or (keywordp head) (symbolp head))
      (config-fail "a layout form starts with its type"
                   :file file :line line :expected "a layout type" :got head))
    (let ((type (check-value 'layout-type
                             (if (keywordp head)
                                 head
                                 (intern (string-upcase (symbol-name head)) :keyword))
                             "the layout" :type file line))
          (options (check-options (rest form) (find-section "layout")
                                  file line "the layout")))
      (list* :type type options))))

(defun layout-spec (type options)
  "The plist a layout section describes: its TYPE and the options the file gave.

Nothing is added here, and in particular no :GAPS or :MARGIN: a section that names
neither describes a layout that inherits the session's spacing, and a zero recorded here
would be a region saying \"no gaps\" when it said nothing at all.  LAYOUT-FROM-SPEC is
where silence becomes a number."
  (list* :type type options))

(defun merged-layout-spec (form options section-name file line)
  "The layout spec SECTION-NAME describes with its :LAYOUT FORM and its option keys.

FORM is the checked layout form, or NIL when the section named no layout.  A layout
option written directly on the section -- (region left :layout :dwindle :gaps 8) -- wins
over the same key inside the form, so the short spelling is never the surprising one.
Keys that are not layout options are ignored here; the schema has already checked them.
A layout option with no :layout is refused rather than guessed at, because the type
would otherwise be whichever default the session happened to have."
  (let* ((layout-keys (mapcar #'car *layout-keys*))
         (direct (loop for (key value) on options by #'cddr
                       when (member key layout-keys)
                         append (list key value))))
    (cond
      ((and form direct)
       (append (plist-without form direct) direct))
      (form form)
      (direct
       (config-fail
        (format nil "~A has layout options (~{~S~^, ~}) but no :layout type"
                section-name (loop for (key value) on direct by #'cddr collect key))
        :file file :line line
        :expected "a :layout naming the type these options belong to"
        :hint "write :layout :dwindle, or :layout (:dwindle :gaps 8)"))
      (t nil))))

(defun split-description (direction ratio first second line)
  "A split description: DIRECTION and RATIO, its two operands, and the line it is on."
  (list :kind :split :line line :direction direction :ratio ratio
        :first first :second second))

(defun check-split-form (form file line)
  "Check FORM, a nested (split DIRECTION RATIO FIRST SECOND), and return its description.

A top-level (split ...) is checked by the schema; this is the same shape one level in,
where an operand may itself be a split, which is how three regions become one tree.  LINE
is the line the whole top-level form started on, which is what the reader reports."
  (unless (and (config:proper-list-p form) (= 5 (length form)))
    (config-fail "a split takes a direction, a ratio and two regions"
                 :file file :line line
                 :expected "a form such as (split :row 1/2 left right)" :got form))
  (split-description
   (check-value 'split-direction (second form) "split" :direction file line)
   (check-value 'ratio (third form) "split" :ratio file line)
   (check-value 'region-operand (fourth form) "split" :first file line)
   (check-value 'region-operand (fifth form) "split" :second file line)
   line))

(defun validate-form (form line file known-workspaces)
  "Check one configuration FORM and return the section it describes.

The result is a plist whose :KIND is :LAYOUT, :WORKSPACE-LAYOUT, :REGION, :SPLIT,
:GROUP, :DECORATION, :RULE or :BIND, with the validated values under keys of their own.  A :SPLIT
describes a tree whose leaves are region names, so the sections may appear in any order
and the references are resolved once the whole file has been read.  Signals CONFIG-ERROR
for anything the schema does not allow."
  (unless (and (config:proper-list-p form) (consp form) (symbolp (first form)))
    (config-fail "a configuration form must start with a section name"
                 :file file :line line :form form))
  (let* ((section-name (string-downcase (symbol-name (first form))))
         (entry (find-section section-name)))
    (unless entry
      (config-fail (format nil "unknown configuration section ~S" (first form))
                   :file file :line line :form form
                   :expected (mapcar #'first *schema*)
                   :hint (let ((close (closest-name (symbol-name (first form))
                                                    (mapcar (lambda (e)
                                                              (symbol-name (first e)))
                                                            *schema*))))
                           (and close (format nil "did you mean (~A ...)?" close)))))
    (when (string-equal section-name "env")
      (return-from validate-form
        (list :kind :env :line line
              :pairs (check-env-pairs (rest form) file line))))
    (when (string-equal section-name "output")
      (config-fail
       "an (output ...) block belongs at the top level, not inside another section"
       :file file :line line :form form
       :hint "its body is a list of regions, splits and groups, and only a top-level block has one"))
    (let* ((positionals (getf (rest entry) :positional))
           (given (rest form)))
      (when (< (length given) (length positionals))
        (config-fail (format nil "~A needs ~D argument~:P" section-name (length positionals))
                     :file file :line line :form form))
      (let* ((arguments (subseq given 0 (length positionals)))
             (options (nthcdr (length positionals) given))
             (argument-values (loop for argument in arguments
                                    for (name . type) in positionals
                                    collect (check-value type argument section-name name file line)))
             (options (check-options options entry file line section-name)))
        (ecase (intern (string-upcase section-name) :keyword)
          (:layout
           (list :kind :layout :line line
                 :spec (layout-spec (second argument-values) options)))
          (:workspace-layout
           (let ((workspace (first argument-values)))
             (when (and known-workspaces
                        (not (member workspace known-workspaces :test #'string=)))
               (config-fail (format nil "there is no workspace named ~S" workspace)
                            :file file :line line
                            :expected (format nil "one of ~{~S~^, ~}" known-workspaces)
                            :got workspace))
             (list :kind :workspace-layout :line line
                 :workspace workspace
                 :spec (layout-spec (second argument-values) options))))
          (:region
           (let* ((groups (getf options :groups))
                  (count (getf options :workspace-count))
                  (minimum (or (getf options :minimum) 1))
                  (names (or (copy-list groups)
                             (loop for index below (or count 1)
                                   collect (format nil "~D" (1+ index))))))
             (when (and groups count)
               (config-fail "a region takes :groups or :workspace-count, not both"
                            :file file :line line :form form
                            :expected "one of :groups, :workspace-count"
                            :got (list :groups groups :workspace-count count)))
             (when (> minimum (length names))
               (config-fail
                (format nil "the minimum is ~D groups but the region has ~D"
                        minimum (length names))
                :file file :line line :form form
                :expected (format nil "a :minimum from 1 to ~D" (length names))
                :got minimum))
             (list :kind :region :line line
                   :name (first argument-values)
                   :grouping (or (getf options :grouping) :desktops)
                   :lifecycle (or (getf options :lifecycle) :fixed)
                   :minimum minimum
                   :group-names names
                   :spec (merged-layout-spec (getf options :layout) options
                                             section-name file line))))
          (:split
           (split-description (first argument-values) (second argument-values)
                              (third argument-values) (fourth argument-values) line))
          (:group
           (list :kind :group :line line
                 :region (first argument-values)
                 :name (second argument-values)
                 :spec (merged-layout-spec (getf options :layout) options
                                           section-name file line)))
          (:decoration
           (list :kind :decoration :line line
                 :decoration (decoration-options options)
                 :client-side (and (getf options :client-side) t)))
          (:gaps
           (list :kind :gaps :line line :gaps options))
          (:idle
           (list :kind :idle :line line :idle options))
          (:keyboard
           (list :kind :keyboard :line line :keys options))
          (:pointer
           (list :kind :pointer :line line :keys options))
          (:cursor
           (list :kind :cursor :line line :cursor options))
          (:drag
           (list :kind :drag :line line :drag options))
          (:rule
           (let ((app-id (getf options :app-id))
                 (title (getf options :title))
                 (workspace (getf options :workspace))
                 (size (getf options :size)))
             (unless (or app-id title)
               (config-fail "a rule needs :app-id or :title to say which window it means"
                            :file file :line line :form form
                            :expected "at least one of :app-id, :title"
                            :got (list :app-id app-id :title title)
                            :hint "a rule that names no window would take every launch"))
             (when (and size (not (getf options :float)))
               (config-fail "a rule with :size needs :float t"
                            :file file :line line :form form
                            :expected "both :size and :float t"
                            :got (list :size size :float (getf options :float))
                            :hint "a tiled window's size is the layout's; :size is for a floating window"))
             (when (and workspace known-workspaces
                        (not (member workspace known-workspaces :test #'string=)))
               (config-fail (format nil "there is no workspace named ~S" workspace)
                            :file file :line line
                            :expected (format nil "one of ~{~S~^, ~}" known-workspaces)
                            :got workspace
                            :hint (closest-from workspace known-workspaces)))
             (list :kind :rule :line line
                   :app-id app-id :title title
                   :output (getf options :output)
                   :region (getf options :region)
                   :workspace workspace
                   :float (getf options :float)
                   :size size
                   :reapply (and (getf options :reapply) t)
                   :decoration (decoration-options options)
                   :spec (merged-layout-spec (getf options :layout) options
                                             section-name file line))))
          (:layer-rule
           (let ((namespace (getf options :namespace))
                 (layer (getf options :layer)))
             (unless (and namespace layer)
               (config-fail "a layer rule needs :namespace and :layer"
                            :file file :line line :form form
                            :expected "both :namespace and :layer"
                            :got (list :namespace namespace :layer layer)
                            :hint ":namespace is the name the client asked for and :layer is where it goes"))
             (list :kind :layer-rule :line line
                   :namespace namespace :layer layer
                   :output (getf options :output)
                   ;; :CLIENT when the rule says nothing or says true; :IGNORE when it
                   ;; says the zone does not count.  A key that is absent and one that
                   ;; is NIL would otherwise read the same, and they do not mean the
                   ;; same thing.
                   :exclusive (if (and (member :exclusive options)
                                       (not (getf options :exclusive)))
                                  :ignore
                                  :client)
                   :hide (and (getf options :hide) t))))
          (:bind
           (multiple-value-bind (modifiers key-name)
               (check-key-spec (first argument-values) file line)
             (multiple-value-bind (function arguments keys)
                 (check-command (second argument-values) known-workspaces file line)
               (list :kind :bind :line line
                     :key key-name :modifiers modifiers
                     :function function :arguments arguments :keys keys
                     :description (string-downcase
                                   (symbol-name (first (second argument-values)))))))))))))

;;; ---------------------------------------------------------------------------
;;; The region tree, checked as a whole
;;; ---------------------------------------------------------------------------
;;
;; A region section describes a leaf and a split section joins two operands into a tree,
;; so the sections are only checkable together: a split names a region that may be
;; declared below it, and a region is only placed once a split names it.  The two passes
;; are what make the file order-independent, which is what a person writing a
;; configuration expects of sections that refer to each other.

(defun declared-group-names (forms)
  "The group names FORMS declare, read before the forms themselves are validated.

This exists so a (workspace-layout \"code\" ...) or a binding that names a group a region
declares is not refused for naming something the session does not make by number.  It
reads only what it needs and swallows what it does not understand, because the
validation that follows is what reports a malformed form."
  (let ((names '()))
    (dolist (form forms)
      (when (and (config:proper-list-p form) (consp form) (symbolp (first form)))
        (let ((section (string-downcase (symbol-name (first form)))))
          (cond
            ((string= section "region")
             (let ((options (cddr form)))
               (ignore-errors
                 (let ((groups (getf options :groups))
                       (count (getf options :workspace-count)))
                   (if groups
                       (dolist (group groups)
                         (let ((name (name-string group)))
                           (when name (push name names))))
                       (loop for index below (or count 1)
                             do (push (format nil "~D" (1+ index)) names)))))))
            ((string= section "group")
             (ignore-errors
               (let ((name (and (>= (length form) 3) (name-string (third form)))))
                 (when name (push (string-downcase name) names)))))))))
    (nreverse names)))

(defun region-description (regions name)
  "The description in REGIONS called NAME, or NIL.

REGIONS is the file's region descriptions in file order.  Names are matched
case-insensitively, because a keyword, a symbol and a string are the same name to the
person who wrote it."
  (and name
       (find name regions :key (lambda (description) (getf description :name))
             :test #'string-equal)))

(defun region-names (regions)
  "The names the region descriptions REGIONS give, in file order."
  (mapcar (lambda (description) (getf description :name)) regions))

(defun placed-region-names (tree)
  "The region names the split tree TREE places, in layout order."
  (ecase (getf tree :kind)
    (:region (list (getf tree :name)))
    (:split (append (placed-region-names (getf tree :first))
                    (placed-region-names (getf tree :second))))))

(defun check-region-forms (regions splits group-sections file &optional output)
  "Check the region, split and group sections together and return the tree they describe.

REGIONS is the file's region descriptions, SPLITS its top-level split descriptions and
GROUP-SECTIONS its group descriptions.  A group section also adds its group to the
region it names, so a file may declare a region's groups with :groups or one (group ...)
at a time.  The split sections must form exactly one tree that places every declared
region exactly once, because a region that nothing places has no rectangle and a region
placed twice would be two regions with one name.

OUTPUT, when given, is the name of the output these sections describe; it is part of the
group-layout key, so (group main \"1\" :layout ...) means the group of MAIN on that output
and does not collide with a region of the same name on another one.  Returns two values:
the tree description, or NIL when the file describes no regions, and an alist from an
(output name . region name) key to ((group name . layout spec) ...) for the groups that
named a layout."
  (let ((group-layouts '())
        (tree nil))
    (when (and group-sections (null regions))
      (config-fail "a (group ...) section needs the (region ...) it names, and this file declares no region"
                   :file file :line (getf (first group-sections) :line)
                   :expected "a (region ...) section"
                   :got (getf (first group-sections) :region)))
    (let ((seen '()))
      (dolist (section group-sections)
        (let ((key (cons (getf section :region) (getf section :name))))
          (when (member key seen :test #'equal)
            (config-fail
             (format nil "the group ~S of region ~S is configured twice"
                     (getf section :name) (getf section :region))
             :file file :line (getf section :line)))
          (push key seen))))
    (dolist (section group-sections)
      (let* ((region-key (getf section :region))
             (description (region-description regions region-key)))
        (unless description
          (config-fail (format nil "there is no region named ~S" region-key)
                       :file file :line (getf section :line)
                       :expected (region-names regions)
                       :hint (closest-from region-key (region-names regions))))
        (let* ((name (getf section :name))
               (key (cons output region-key))
               (entry (assoc key group-layouts :test #'equal)))
          (unless (member name (getf description :group-names) :test #'string-equal)
            (setf (getf description :group-names)
                  (append (getf description :group-names) (list name))))
          (unless entry
            (setf entry (list key)
                  group-layouts (append group-layouts (list entry))))
          (when (getf section :spec)
            (setf (cdr entry) (append (cdr entry)
                                      (list (cons name (getf section :spec)))))))))
    (cond
      ((null splits)
       (cond
         ((null regions) (setf tree nil))
         ((null (rest regions))
          (setf tree (list :kind :region :name (getf (first regions) :name))))
         (t
          (config-fail
           (format nil "region ~S is not placed" (getf (second regions) :name))
           :file file :line (getf (second regions) :line)
           :expected "one region, or a (split ...) that joins them"
           :hint (format nil "write (split :row 1/2 ~A ~A)"
                         (getf (first regions) :name) (getf (second regions) :name))))))
      ((null regions)
       (config-fail "a (split ...) section names regions this file does not declare"
                    :file file :line (getf (first splits) :line)
                    :expected "a (region ...) section"))
      (t
       (when (rest splits)
         (config-fail "the (split ...) sections do not form one tree"
                      :file file :line (getf (second splits) :line)
                      :expected "one top-level split"
                      :hint "nest them: (split :row 1/2 left (split :column 1/2 a b))"))
       (setf tree (first splits))
       (let ((placed (placed-region-names tree))
             (line (getf tree :line)))
         (dolist (name placed)
           (unless (region-description regions name)
             (config-fail
              (format nil "the split names a region ~S this file does not declare" name)
              :file file :line line
              :expected (region-names regions)
              :hint (closest-from name (region-names regions)))))
         (loop for rest on placed
               when (member (first rest) (rest rest) :test #'string-equal)
                 do (config-fail (format nil "the region ~S is placed twice" (first rest))
                                 :file file :line line
                                 :expected "each region placed once"))
         (dolist (description regions)
           (unless (member (getf description :name) placed :test #'string-equal)
             (config-fail
              (format nil "the region ~S is declared but not placed"
                      (getf description :name))
              :file file :line (getf description :line)
              :hint "name it in a (split ...)"))))))
    (values tree group-layouts)))

(defclass config ()
  ((path :initarg :path :reader config-path)
   (default-layout :initarg :default-layout :initform nil :reader config-default-layout)
   (workspace-layouts :initarg :workspace-layouts :initform nil
                      :reader config-workspace-layouts)
   (regions :initarg :regions :initform nil :reader config-regions)
   (region-tree :initarg :region-tree :initform nil :reader config-region-tree)
   ;; One entry per (output ...) block, in file order: the output's name, the region
   ;; descriptions that block declares, the tree that places them and the group layouts
   ;; it gives.  A file with no (output ...) blocks leaves this NIL and uses REGIONS and
   ;; REGION-TREE for every output (D162).
   (outputs :initarg :outputs :initform nil :reader config-outputs)
   (group-layouts :initarg :group-layouts :initform nil :reader config-group-layouts)
   (rules :initarg :rules :initform nil :reader config-rules)
   (layer-rules :initarg :layer-rules :initform nil :reader config-layer-rules)
   (decoration :initarg :decoration :initform nil :reader config-decoration)
   ;; The (decoration ...) section's :CLIENT-SIDE, and the (gaps ...) section's spacing.
   (client-side-decorations :initarg :client-side-decorations :initform nil
                            :reader config-client-side-decorations)
   (gaps :initarg :gaps :initform nil :reader config-gaps)
   (idle :initarg :idle :initform nil :reader config-idle)
   ;; The (keyboard ...) section's checked plist, or NIL: the XKB names to compile the
   ;; session's keymap from, and the repeat settings.
   (keyboard :initarg :keyboard :initform nil :reader config-keyboard)
   ;; The (pointer ...) section's checked plist, or NIL: how the mice accelerate, whether
   ;; they scroll naturally, and whether the keyboard follows the pointer.
   (pointer :initarg :pointer :initform nil :reader config-pointer)
   ;; The (cursor ...) section's checked plist, or NIL: the cursor's size in layout pixels
   ;; and the X cursor theme it is drawn from.
   (cursor :initarg :cursor :initform nil :reader config-cursor)
   ;; The (drag ...) section's checked plist, or NIL: which modifier turns a press into a
   ;; drag of a window or a region boundary (:MODIFIER, one of :SUPER, :ALT, :CTRL).
   (drag :initarg :drag :initform nil :reader config-drag)
   ;; The (env ...) section's checked pairs, as an alist of (NAME . VALUE), or NIL: the
   ;; variables every program this session starts is given (D212).
   (environment :initarg :environment :initform nil :reader config-environment)
   (bindings :initarg :bindings :initform nil :reader config-bindings)
   (section-count :initarg :section-count :initform 0 :reader config-section-count))
  (:documentation
   "A configuration file that has been read and checked.

PATH is where it came from.  DEFAULT-LAYOUT is a layout specification plist, or NIL
for the built-in default.  WORKSPACE-LAYOUTS is an alist from workspace name to a
layout specification.  REGIONS is the list of region descriptions in file order, each a
plist of :NAME, :GROUPING, :LIFECYCLE, :MINIMUM, :GROUP-NAMES and :SPEC; REGION-TREE is
the split tree that places them, whose leaves name the regions by :NAME; GROUP-LAYOUTS is
an alist from an (output name . region name) key to ((group name . layout spec) ...).
OUTPUTS is the same three things per (output ...) block, each a plist of :NAME, :LINE,
:REGIONS, :TREE and :GROUP-LAYOUTS: a file describes every output with one tree, or each
output with its own, never both.  RULES is the list of
window rules in file order, each a plist of :APP-ID, :TITLE, :REGION, :WORKSPACE,
:FLOAT, :REAPPLY, :DECORATION and :SPEC, where :APP-ID and :TITLE are what the rule
matches, :SPEC is the layout it gives the destination group, :DECORATION is the chrome
it overrides and :REAPPLY says whether applying the file moves a window that already
exists.  LAYER-RULES is the list of layer rules in file order, each a plist of
:NAMESPACE, :LAYER, :OUTPUT, :EXCLUSIVE and :HIDE: a layer surface whose namespace (and
output, when the rule names one) matches is drawn in that layer, its exclusive zone is
honoured or ignored, and it is hidden while a fullscreen window is on its output when
:HIDE says so.
KEYBOARD is the (keyboard ...) section's checked plist, or NIL for the session's own
layout: :RULES, :MODEL, :LAYOUT, :VARIANT and :OPTIONS are XKB names, and
:REPEAT-RATE and :REPEAT-DELAY are the keyboard's repeat settings.
CURSOR is the (cursor ...) section's checked plist, or NIL for the built-in pointer
picture: :SIZE is its side in layout pixels and :THEME an X cursor theme name.
ENVIRONMENT is the (env ...) section's checked alist of (NAME . VALUE), or NIL for none:
the variables every program this session starts is given.
DRAG is the (drag ...) section's checked plist, or NIL for the built-in gesture:
:MODIFIER is the one -- :SUPER, :ALT or :CTRL -- that turns a press into a drag of a
window or a region boundary.
POINTER is the (pointer ...) section's checked plist, or NIL for the built-in pointer
behaviour: :ACCEL-SPEED and :ACCEL-PROFILE are libinput's acceleration, :NATURAL-SCROLL is
whether every pointer scrolls with the content, and :FOCUS-FOLLOWS-MOUSE and :FOCUS-DELAY
are the keyboard's policy towards the pointer.
DECORATION is the (decoration ...) section's checked plist, or NIL for the
built-in plain default, and CLIENT-SIDE-DECORATIONS is that section's :CLIENT-SIDE: true
when the session expects its clients to draw their own chrome.
GAPS is the (gaps ...) section's checked plist, or NIL for none: the space between
neighbours and the space at a region's edge, for every layout that does not name its own.
BINDINGS is a list of checked binding objects, in file order.  Nothing here has touched a compositor: APPLY-CONFIG is the step that does."))

(defstruct (config-binding (:constructor make-config-binding
                              (key modifiers function description source)))
  "One checked binding: KEY with MODIFIERS runs FUNCTION, described by DESCRIPTION.

SOURCE is the action form as the file wrote it.  It exists so a reload can tell an
unchanged binding from a changed one: the function is a fresh closure every load, which
is never EQ to the last one, while the form is data and compares."
  key modifiers function description source)

;; A DEFSTRUCT has no per-slot documentation, so the accessors' docstrings are attached here.
(setf (documentation 'config-binding-key 'function)
      "The key a binding matches, as the file wrote it: \"Super+Shift+1\"."
      (documentation 'config-binding-modifiers 'function)
      "The modifier mask the key is matched with."
      (documentation 'config-binding-function 'function)
      "The closure the binding runs."
      (documentation 'config-binding-description 'function)
      "What the binding does, for a keybinding list or a bar."
      (documentation 'config-binding-source 'function)
      "The action form the file wrote, kept so a reload can tell a changed binding from an unchanged one.")

(defun workspace-names (count)
  "The default names of COUNT workspaces, as strings: \"1\" through \"N\"."
  (loop for index below count collect (format nil "~D" (1+ index))))

(defun output-block-p (form)
  "True when FORM is an (output ...) section."
  (and (config:proper-list-p form) (consp form) (symbolp (first form))
       (string-equal (symbol-name (first form)) "OUTPUT")))

(defun expand-outputs (forms lines file)
  "The file's section forms, each with the output it belongs to, and the blocks there are.

Returns two values: a list of (FORM LINE OUTPUT-NAME) for every form the file has, and
the (output ...) blocks as (:NAME NAME :LINE LINE) plists in file order.  A top-level form
has a NIL output name -- the tree that describes every output -- and a form inside an
(output ...) block carries that block's name.

The block's shape is checked here rather than in the schema, because it is the one section
whose body is more sections: one name, and a body of region, split and group forms.  A
layout, workspace-layout, rule, bind, keyboard or pointer section inside a block is
refused, because those are session-wide and one filed under an output would read as if
it were not.  An inner
form is reported at the line its block starts on, since the reader records a line for the
forms the file has at the top level and not for the ones inside them."
  (let ((sections '())
        (blocks '()))
    (loop for form in forms
          for line in lines
          do (if (not (output-block-p form))
                 (push (list form line nil) sections)
                 (let ((name (and (rest form) (name-string (second form)))))
                   (unless (and name (plusp (length name)))
                     (config-fail
                      "an (output ...) section needs the name of the output it describes"
                      :file file :line line :form form
                      :expected "an output name, such as (output \"eDP-1\" ...)"
                      :got (rest form)))
                   (when (find name blocks :key (lambda (block) (getf block :name))
                               :test #'string-equal)
                     (config-fail (format nil "the output ~S is described twice" name)
                                  :file file :line line :form form
                                  :hint "one (output ...) section per output"))
                   (let* ((tail (cddr form))
                          (settings '())
                          (body tail))
                     ;; The block's own settings are the keyword/value pairs before the
                     ;; sections: a mode and a scale for the screen, and then its tree.
                     (loop while (and body (keywordp (first body)))
                           do (unless (rest body)
                                (config-fail
                                 (format nil "the (output ~S ...) block has a key with no value" name)
                                 :file file :line line :form form
                                 :expected "keyword/value pairs such as :mode \"1920x1080\""))
                              (push (first body) settings)
                              (push (second body) settings)
                              (setf body (cddr body)))
                     (let ((options (check-options (nreverse settings)
                                                   (find-section "output")
                                                   file line
                                                   (format nil "the (output ~S ...) block" name))))
                       (unless (or body options)
                         (config-fail (format nil "the (output ~S ...) block describes nothing" name)
                                      :file file :line line :form form
                                      :expected "region, split and group sections, or a setting"))
                       (dolist (inner body)
                       (when (output-block-p inner)
                         (config-fail "(output ...) blocks do not nest"
                                      :file file :line line :form inner
                                      :expected "one block per output"))
                       (when (and (config:proper-list-p inner) (consp inner)
                                  (symbolp (first inner))
                                  (member (string-downcase (symbol-name (first inner)))
                                          '("layout" "workspace-layout" "rule" "bind"
                                            "keyboard" "pointer")
                                          :test #'string=))
                         (config-fail
                          (format nil "a (~A ...) section does not belong inside an (output ...) block"
                                  (string-downcase (symbol-name (first inner))))
                          :file file :line line :form inner
                          :expected "region, split and group sections"
                          :hint "it is session-wide, so write it at the top level"))
                         (push (list inner line name) sections))
                       (push (list :name name :line line :options options
                                   :body-p (and body t)) blocks))))))
    (values (nreverse sections) (nreverse blocks))))

(defun add-section (alist output section)
  "ALIST with SECTION appended to the list OUTPUT holds, in file order."
  (let ((entry (assoc output alist :test #'equal)))
    (if entry
        (progn (setf (cdr entry) (append (cdr entry) (list section))) alist)
        (append alist (list (list output section))))))

(defun sections-of (alist output)
  "The sections ALIST holds for OUTPUT, in file order."
  (copy-list (cdr (assoc output alist :test #'equal))))

(defun section-form-p (form)
  "Whether FORM is a section the schema knows, as a proper list with a section's head."
  (and (config:proper-list-p form) (consp form) (symbolp (first form))
       (find-section (symbol-name (first form)))))

(defun define-command-form (form)
  "FORM as (NAME LAMBDA-LIST DOC) when it is a DEFINE-COMMAND form, else NIL.

The check path registers the declaration it can see so a binding later in the file may
name the command, without evaluating the body: the arity is what a binding is checked
against, and the body is code --check-config does not run."
  (when (and (config:proper-list-p form) (consp form)
             (symbolp (first form))
             (string-equal (symbol-name (first form)) "DEFINE-COMMAND"))
    (let ((name (second form))
          (lambda-list (third form))
          (body (nthcdr 3 form)))
      (unless (and (symbolp name) (config:proper-list-p lambda-list))
        (config-fail "DEFINE-COMMAND needs a name and a lambda list"
                     :form form :expected "(define-command name (arguments...) ...)"))
      (list name lambda-list (and body (stringp (first body)) (first body))))))

(defun define-layout-name-form (form)
  "FORM's layout name when it is a DEFINE-LAYOUT form, else NIL.

The check path cannot run a file, but it can read the name a DEFINE-LAYOUT form
registers, so a `(layout :default :centred ...)` in the same file is checked against a
name the file itself declared, exactly as DEFINE-COMMAND-FORM lets a binding name a
command below it.  Only the name is taken: the class and the method are code, and the
constructor is never called by a check."
  (when (and (config:proper-list-p form) (consp form)
             (symbolp (first form))
             (string-equal (symbol-name (first form)) "DEFINE-LAYOUT"))
    (let ((name (second form))
          (options (third form)))
      (unless (and (symbolp name) (config:proper-list-p options))
        (config-fail "DEFINE-LAYOUT needs a name and an option list"
                     :form form :expected "(define-layout name (options) ...)"))
      (intern (string-upcase (string name)) :keyword))))

(defun parse-config (path &key known-workspaces allow-code)
  "Read and check the configuration at PATH as data and return a CONFIG and a count.

KNOWN-WORKSPACES, when non-NIL, is the list of group names that will exist before the
file is applied; a group named by the file must be one of them, or one the file declares
in a region or group section.  Nothing is applied.  Signals CONFIG-ERROR for a missing
file or any invalid form, including a region tree that does not place every region
exactly once.

ALLOW-CODE makes the check a Lisp configuration's check: a top-level form whose head is
not a section is code, which this path cannot run or validate, so it is skipped and
counted instead of refused; a DEFINE-COMMAND or DEFINE-LAYOUT it sees is registered for
the length of the check so a binding or a layout section below may name it.  The second
value is how many forms were skipped.
Without ALLOW-CODE every form must be a section, which is what a data file promises.

This is the safe path -- the reader, the schema and no evaluation -- and
COPPICE.INIT:CHECK-CONFIG-FILE is what --check-config calls.  A session's own
configuration goes through COPPICE.INIT:LOAD-CONFIG, which evaluates the file and hands
the forms it recorded to CHECK-CONFIG-FORMS, below."
  (multiple-value-bind (forms lines) (config:read-config-file path)
    (let ((*user-commands* (copy-list *user-commands*))
          ;; A file's own layout names are registered for the length of the check, so a
          ;; section below may name one; the copy keeps the image's registry untouched.
          (*layouts* (copy-layout-registry))
          (sections '())
          (section-lines '())
          (skipped 0))
      (loop for form in forms
            for line in lines
            do (if (or (not allow-code) (section-form-p form))
                   (progn (push form sections) (push line section-lines))
                   (progn
                     ;; A head that is one or two edits from a section name is a
                     ;; mistyped section, not code; refusing it keeps --check-config
                     ;; useful for a data file while still allowing Lisp.
                     (let ((close (closest-name (symbol-name (first form))
                                                (mapcar #'first *schema*))))
                       (when close
                         (config-fail
                          (format nil "unknown configuration section ~S" (first form))
                          :file (namestring (pathname path)) :line line :form form
                          :expected (mapcar #'first *schema*)
                          :hint (format nil "did you mean ~A?"
                                        (string-downcase close)))))
                     (let ((declaration (define-command-form form)))
                       (when declaration
                         (destructuring-bind (name lambda-list doc) declaration
                           (register-command name lambda-list doc))))
                     (let ((layout (define-layout-name-form form)))
                       (when layout
                         (register-layout
                          layout
                          (lambda (options) (declare (ignore options)) nil))))
                     (incf skipped))))
      (values (check-config-forms (nreverse sections) (nreverse section-lines)
                                  (namestring (pathname path))
                                  :known-workspaces known-workspaces)
              skipped))))

(defun check-config-forms (forms lines file &key known-workspaces)
  "Check FORMS -- a configuration's sections -- and return a CONFIG.

LINES is one line number (or NIL) per form, which is what a data file's reader records and
what an evaluated file's loader cannot: an evaluated form is reported with its file and
itself rather than with a line.  FILE is the namestring for the report.  KNOWN-WORKSPACES
is as PARSE-CONFIG's.

Both config dialects end here: SAFE-PARSE-CONFIG reads a file as data first, and
COPPICE.INIT:LOAD-CONFIG evaluates one and collects the forms it recorded.  The schema
and the referential checks are therefore the same code in both cases."
  (setf lines (or lines (make-list (length forms) :initial-element nil)))
  (let* ((file file)
           (known-workspaces (and known-workspaces
                                  (union known-workspaces
                                         (declared-group-names forms)
                                         :test #'string=)))
           (default-layout nil)
           (workspace-layouts '())
           (regions '())
           (splits '())
           (group-sections '())
           (rules '())
           (layer-rules '())
           (decoration nil)
           (decoration-seen nil)
           (client-side-decorations nil)
           (gaps nil)
           (gaps-seen nil)
           (idle nil)
           (idle-seen nil)
           (keyboard nil)
           (keyboard-seen nil)
           (pointer nil)
           (pointer-seen nil)
           (cursor nil)
           (cursor-seen nil)
           (drag nil)
           (drag-seen nil)
           (environment nil)
           (environment-seen nil)
           (region-references '())
           (bindings '())
           (count 0))
      (multiple-value-bind (sections blocks) (expand-outputs forms lines file)
        (loop for (form line output) in sections
              for section = (validate-form form line file known-workspaces)
              do (incf count)
                 (ecase (getf section :kind)
                   (:layout
                    (when default-layout
                      (config-fail "the default layout is configured more than once"
                                   :file file :line line :form form))
                    (setf default-layout (getf section :spec)))
                   (:workspace-layout
                    (let ((workspace (getf section :workspace)))
                      (when (assoc workspace workspace-layouts :test #'string=)
                        (config-fail (format nil "workspace ~S has two layouts" workspace)
                                     :file file :line line :form form))
                      (push (cons workspace (getf section :spec)) workspace-layouts)))
                   (:region
                    (when (region-description (sections-of regions output)
                                              (getf section :name))
                      (config-fail
                       (format nil "region ~S is declared twice~@[ on output ~S~]"
                               (getf section :name) output)
                       :file file :line line :form form))
                    (setf regions (add-section regions output section)))
                   (:split
                    (setf splits (add-section splits output section)))
                   (:group
                    (setf group-sections (add-section group-sections output section)))
                   (:decoration
                    (when decoration-seen
                      (config-fail "the decoration is configured more than once"
                                   :file file :line line :form form))
                    (setf decoration-seen t
                          decoration (getf section :decoration)
                          client-side-decorations (getf section :client-side)))
                   (:gaps
                    (when gaps-seen
                      (config-fail "the gaps are configured more than once"
                                   :file file :line line :form form))
                    (setf gaps-seen t
                          gaps (getf section :gaps)))
                   (:idle
                    (when idle-seen
                      (config-fail "the idle policy is configured more than once"
                                   :file file :line line :form form))
                    (setf idle-seen t
                          idle (getf section :idle)))
                   (:keyboard
                    (when keyboard-seen
                      (config-fail "the keyboard is configured more than once"
                                   :file file :line line :form form))
                    (setf keyboard-seen t
                          keyboard (getf section :keys)))
                   (:pointer
                    (when pointer-seen
                      (config-fail "the pointer is configured more than once"
                                   :file file :line line :form form))
                    (setf pointer-seen t
                          pointer (getf section :keys)))
                   (:cursor
                    (when cursor-seen
                      (config-fail "the cursor is configured more than once"
                                   :file file :line line :form form))
                    (setf cursor-seen t
                          cursor (getf section :cursor)))
                   (:drag
                    (when drag-seen
                      (config-fail "the drag modifier is configured more than once"
                                   :file file :line line :form form))
                    (setf drag-seen t
                          drag (getf section :drag)))
                   (:env
                    (when environment-seen
                      (config-fail "the environment is configured more than once"
                                   :file file :line line :form form))
                    (setf environment-seen t
                          environment (getf section :pairs)))
                   (:layer-rule
                    (when (find-if (lambda (rule)
                                     (equal (getf section :namespace)
                                            (getf rule :namespace)))
                                   layer-rules)
                      (config-fail
                       (format nil "a layer rule for namespace ~S appears twice"
                               (getf section :namespace))
                       :file file :line line :form form
                       :hint "the first rule wins, so the second one would never apply"))
                    (setf layer-rules (append layer-rules (list section))))
                   (:rule
                    (when (getf section :region)
                      (push (list (getf section :region) (getf section :output) line)
                            region-references))
                    (when (find-if (lambda (rule)
                                     (and (equal (getf section :app-id) (getf rule :app-id))
                                          (equal (getf section :title) (getf rule :title))))
                                   rules)
                      (config-fail
                       (format nil "a rule for ~:[~;app-id ~S ~]~:[~;title ~S ~]appears twice"
                               (getf section :app-id) (getf section :app-id)
                               (getf section :title) (getf section :title))
                       :file file :line line :form form
                       :hint "the first rule wins, so the second one would never apply"))
                    (setf rules (append rules (list section))))
                   (:bind
                    (let ((named (getf (getf section :keys) :region)))
                      (when named
                        (push (list named (getf (getf section :keys) :output) line)
                              region-references)))
                    (let ((key (getf section :key))
                          (modifiers (getf section :modifiers)))
                      (when (find-if (lambda (binding)
                                       (and (string-equal key (config-binding-key binding))
                                            (= modifiers (config-binding-modifiers binding))))
                                     bindings)
                        (config-fail (format nil "~S is bound more than once" key)
                                     :file file :line line :form form))
                      (let ((function (getf section :function))
                            (arguments (copy-list (getf section :arguments)))
                            (keys (copy-list (getf section :keys))))
                        (push (make-config-binding
                               key modifiers
                               (lambda () (apply function (append arguments keys)))
                               (getf section :description)
                               (list (getf section :key) (getf section :modifiers)
                                     (third form)))
                              bindings))))))
        ;; An output is described one way: the whole file's one tree, or a block of its
        ;; own.  A file that did both would leave the top-level tree describing outputs
        ;; that have blocks, which is a sentence with two meanings.
        (let ((global (or (first (sections-of regions nil))
                          (first (sections-of splits nil))
                          (first (sections-of group-sections nil)))))
          (when (and global (find-if (lambda (block) (getf block :body-p)) blocks))
            (config-fail
             "a file describes every output with region sections, or each output with (output ...) blocks, not both"
             :file file :line (getf global :line)
             :expected "one description for all outputs, or one block per output"
             :hint (format nil "move the top-level sections inside an (output ~S ...) block"
                           (getf (find-if (lambda (block) (getf block :body-p)) blocks) :name)))))
        (let ((output-descriptions
                (loop for block in blocks
                      for name = (getf block :name)
                      collect (multiple-value-bind (tree layouts)
                                  (check-region-forms (sections-of regions name)
                                                      (sections-of splits name)
                                                      (sections-of group-sections name)
                                                      file name)
                                (unless (or tree (getf block :options))
                                  (config-fail
                                   (format nil "the (output ~S ...) block describes no region" name)
                                   :file file :line (getf block :line)
                                   :expected "a (region ...) section"))
                                (list :name name :line (getf block :line)
                                      :regions (sections-of regions name)
                                      :tree tree
                                      :options (getf block :options)
                                      :group-layouts layouts)))))
          (multiple-value-bind (tree group-layouts)
              (check-region-forms (sections-of regions nil) (sections-of splits nil)
                                  (sections-of group-sections nil) file nil)
            ;; A binding or a rule may name a region because a region tree is configuration
            ;; (D143), so the names it may use are the ones the file declares, on whichever
            ;; output it declares them; with no region section there is nothing to check and
            ;; a name resolves when it runs.  An :OUTPUT beside the name is checked the same
            ;; way, against that output's own block, because two screens may both call a
            ;; side "main" and the pair is what a binding means.
            (let ((declared (append (sections-of regions nil)
                                    (loop for description in output-descriptions
                                          append (getf description :regions)))))
              (dolist (reference region-references)
                (destructuring-bind (name output line) reference
                  (let ((block (and output
                                    (find output output-descriptions
                                          :key (lambda (description)
                                                 (getf description :name))
                                          :test #'string-equal))))
                    (cond
                      ((and output output-descriptions (null block))
                       (config-fail
                        (format nil "there is no output ~S described by this file" output)
                        :file file :line line
                        :expected (mapcar (lambda (description)
                                            (getf description :name))
                                          output-descriptions)
                        :got output
                        :hint "an output with no (output ...) block keeps one unnamed region"))
                      ((and block
                            (not (region-description (getf block :regions) name)))
                       (config-fail
                        (format nil "there is no region named ~S on output ~S" name output)
                        :file file :line line
                        :expected (region-names (getf block :regions))
                        :hint (or (closest-from name (region-names (getf block :regions)))
                                  "name the region in that output's block")))
                      ((and (null block) declared
                            (not (region-description declared name)))
                       (config-fail (format nil "there is no region named ~S" name)
                                    :file file :line line
                                    :expected (region-names declared)
                                    :hint (closest-from name (region-names declared)))))))))
            (make-instance 'config
                           :path (pathname file)
                           :default-layout default-layout
                           :workspace-layouts (nreverse workspace-layouts)
                           :regions (sections-of regions nil)
                           :region-tree tree
                           :outputs output-descriptions
                           :group-layouts group-layouts
                           :rules rules
                           :layer-rules layer-rules
                           :decoration decoration
                           :client-side-decorations client-side-decorations
                           :gaps gaps
                           :idle idle
                           :keyboard keyboard
                           :pointer pointer
                           :cursor cursor
                           :drag drag
                           :environment environment
                           :bindings (nreverse bindings)
                           :section-count count))))))

(defun default-config-file (&key (config-home (uiop:getenv "XDG_CONFIG_HOME")))
  "The configuration file to use when none is named.

CONFIG-HOME defaults to $XDG_CONFIG_HOME and falls back to ~/.config, as the XDG base
directory specification says.  Returns a pathname, whether or not it exists."
  (merge-pathnames
   "coppice/init.lisp"
   (uiop:ensure-directory-pathname
    (or (and config-home (plusp (length config-home)) config-home)
        (merge-pathnames ".config/" (user-homedir-pathname))))))

(defparameter *system-config-file* nil
  "The system-wide configuration to fall back on, or NIL to search for one.

NIL means the search SYSTEM-CONFIG-FILE performs: the first coppice/init.lisp under
$XDG_DATA_DIRS, then this tree's own config/init.lisp, which is what a checkout has
before anything is installed.  A packaged build may set this to the file it installed.")

(defun system-config-file (&key (data-dirs (uiop:getenv "XDG_DATA_DIRS")))
  "The system-wide default configuration, or NIL when the tree has none.

DATA-DIRS defaults to $XDG_DATA_DIRS, and to the specification's default when that is
unset.  A directory that has coppice/init.lisp wins in order; with none, the file shipped
in this checkout answers, so a session started from the source tree has the same starting
point an installed one would."
  (or *system-config-file*
      (loop for directory in (uiop:split-string (or data-dirs "/usr/local/share:/usr/share")
                                                :separator ":")
            for path = (and (plusp (length directory))
                            (merge-pathnames "coppice/init.lisp"
                                             (uiop:ensure-directory-pathname directory)))
            when (and path (probe-file path))
              return path)
      (ignore-errors (asdf:system-relative-pathname "coppice" "config/init.lisp"))))

(defun config-file-for-start (&key (config-home (uiop:getenv "XDG_CONFIG_HOME")))
  "The file a session with no --config reads: the user's, else the system one.

Returns NIL only when neither exists -- a tree with no home configuration and no shipped
default -- which means the built-in defaults.  This is the difference between the
*bare* built-in behaviour and the *typical* configuration coppice ships: a fresh user gets
keybindings, layouts, a decoration and an idle policy without writing a file first."
  (let ((user (default-config-file :config-home config-home)))
    (or (and (probe-file user) user)
        (let ((system (system-config-file)))
          (and system (probe-file system) system)))))

;;; ---------------------------------------------------------------------------
;;; Applying
;;; ---------------------------------------------------------------------------

(defun config-region (config name)
  "The region description CONFIG declares for NAME in its one-tree form, or NIL."
  (and config name (region-description (config-regions config) name)))

(defun config-output (config name)
  "CONFIG's (output ...) description of the output called NAME, or NIL.

NAMES are compared case-insensitively, because an output name comes from a backend -- a
connector label -- and a configuration should not have to match its capitalisation."
  (and config name
       (find name (config-outputs config)
             :key (lambda (description) (getf description :name))
             :test #'string-equal)))

(defun config-output-region (config output name)
  "The region description CONFIG declares for NAME on OUTPUT, or NIL.

OUTPUT is an output object, and NAME a region's name.  A file that describes every output
with one tree answers from that tree; a file with (output ...) blocks answers from the
block for OUTPUT's name, so two outputs may each have a region called \"main\" and mean
different things by it."
  (let ((description (and config (config-output config (output-name output)))))
    (if description
        (and name (region-description (getf description :regions) name))
        (config-region config name))))

(defun config-workspace-layout-spec (config group)
  "The layout a (workspace-layout ...) section of CONFIG gives a group called GROUP's name.

A (workspace-layout ...) names a group, not a region, because a group is still a
WORKSPACE in the model: the section is how a name that exists on both sides of a split
gets the same rule on both sides."
  (and config
       (cdr (assoc (workspace-name group) (config-workspace-layouts config)
                   :test #'string=))))

(defun config-group-layout-spec (config output region group)
  "The layout a (group ...) section of CONFIG gives GROUP of REGION on OUTPUT, or NIL.

The key is the output and the region together: a file with an (output ...) block per
output may name a region \"main\" in both, and a (group main \"1\" :layout ...) inside one
block is about that output's main, not the other's.  A file with one tree for every
output keys its group layouts with a NIL output, which is what the second lookup looks
for."
  (let ((entry
          (and config (region-name region)
               (or (assoc (cons (output-name output) (region-name region))
                          (config-group-layouts config) :test #'equal)
                   (assoc (cons nil (region-name region))
                          (config-group-layouts config) :test #'equal)))))
    (and entry
         (cdr (assoc (workspace-name group) (cdr entry) :test #'string-equal)))))

(defun make-region-tree (description regions x y width height &key compositor)
  "The region tree DESCRIPTION describes, laid out inside X, Y, WIDTH, HEIGHT.

REGIONS is the file's region descriptions, which the tree's leaves name.  A leaf is made
with its grouping, its lifecycle, its group names and its own layout; a split divides
the rectangle between its two sides by direction and ratio, with no gap, because a gap
between frames is a layout's business (D143).  COMPOSITOR, when given, is what a leaf's
layout asks for the session's spacing: a region that names no gaps of its own gets the
ones the file's (gaps ...) section sets.  Returns the region or split at the top."
  (ecase (getf description :kind)
    (:region
     (let* ((name (getf description :name))
            (leaf (region-description regions name)))
       (unless leaf
         (error "the region tree names ~S, which the configuration does not describe"
                name))
       (make-region :name name
                    :x x :y y :width width :height height
                    :grouping (getf leaf :grouping)
                    :lifecycle (getf leaf :lifecycle)
                    :minimum (getf leaf :minimum)
                    :layout (let ((spec (getf leaf :spec)))
                              (and spec (layout-from-spec spec :compositor compositor)))
                    :group-names (copy-list (getf leaf :group-names)))))
    (:split
     (let* ((first (make-region-tree (getf description :first) regions
                                     x y width height :compositor compositor))
            (second (make-region-tree (getf description :second) regions
                                      x y width height :compositor compositor))
            (split (make-region-split first second
                                      :direction (getf description :direction)
                                      :ratio (getf description :ratio))))
       (region-resize split x y width height)))))

(defun region-tree-clients (node)
  "Every client of every group of NODE, as (CLIENT REGION-NAME GROUP-NAME)."
  (loop for leaf in (region-leaves node)
        append (loop for group across (region-groups leaf)
                     append (loop for client in (workspace-windows group)
                                  collect (list client (region-name leaf)
                                                (workspace-name group))))))

(defun default-region-tree (output)
  "One region covering OUTPUT, holding the groups OUTPUT's primary region has now.

This is the tree an output gets when a file describes other outputs with (output ...)
blocks and not this one: the same one-region screen a session with no configuration file
starts on, with the groups and the group lifecycle the output already had.  A reload
therefore keeps the group names and the count rather than resetting a screen because it was
not in the file, which is what makes a per-output file safe to write for one machine and
carry to another."
  (let* ((old (output-primary-region output))
         (names (and old (map 'list #'workspace-name (region-groups old)))))
    (make-region :name nil
                 :x 0 :y 0
                 :width (output-width output) :height (output-height output)
                 :grouping (and old (region-grouping old))
                 :lifecycle (and old (region-lifecycle old))
                 :minimum (and old (region-minimum old))
                 :group-names (copy-list names))))

(defun output-region-tree (config output)
  "The tree CONFIG gives OUTPUT, as a tree description and the regions that name its leaves.

Three answers, in order: the output's own (output ...) block; the file's one tree, when it
describes every output; and NIL NIL, which INSTALL-REGION-TREE fills with the default
one-region tree, for an output the file does not name."
  (let ((description (and config (config-output config (output-name output)))))
    (cond
      ((and description (getf description :tree))
       (values (getf description :tree) (getf description :regions)))
      ((and config (config-region-tree config))
       (values (config-region-tree config) (config-regions config)))
      (t (values nil nil)))))

(defun install-output-region-tree (compositor config output)
  "Give OUTPUT the tree CONFIG describes for it, and return the new tree.

This is the per-output half of INSTALL-REGION-TREE, and it is also what a screen appears
with when it is plugged in: an output the file names in an (output ...) block gets that
block's tree, an output the same file describes with one top-level tree gets that tree,
and an output the file says nothing about keeps a one-region screen with the groups it
already had (DEFAULT-REGION-TREE).  A client that was in the old tree moves to the group
of the same name in the region of the same name, or to the primary region's selected
group when there is no such group; nothing is closed.  Returns the tree, which the
caller may resize once the output's exclusive zones are known."
  (let* ((old (first (output-regions output)))
         (clients (and old (region-tree-clients old))))
    ;; The old tree's frames are about to be dropped; their decoration nodes go with
    ;; them rather than staying in the scene as invisible leftovers.
    (when old
      (dolist (leaf (region-leaves old))
        (dolist (group (coerce (region-groups leaf) 'list))
          (dolist (frame (append (container-frames (workspace-frames group))
                                 (workspace-floating-frames group)))
            (remove-frame-decoration frame)))))
    (multiple-value-bind (description regions) (output-region-tree config output)
      (let ((tree (if description
                      (make-region-tree description regions
                                        0 0 (output-width output)
                                        (output-height output)
                                        :compositor compositor)
                      (default-region-tree output))))
        (setf (output-regions output) (list tree))
        (dolist (leaf (region-leaves tree))
          (setf (region-output leaf) output))
        (dolist (move clients)
          (destructuring-bind (client region-name group-name) move
            (let* ((leaf (or (and region-name
                                  (find region-name (region-leaves tree)
                                        :key #'region-name :test #'string-equal))
                             (output-primary-region output)))
                   (group (or (and leaf (region-group leaf group-name))
                              (and leaf (region-selection leaf)))))
              (when group
                (assign-client :client client :region leaf :group group
                               :focus nil :compositor compositor)))))
        tree))))

(defun install-region-tree (compositor config)
  "Divide COMPOSITOR's outputs the way CONFIG describes, and return the new trees.

Each output gets its own region objects, sized to that output, because a region belongs to
one output and a region tree is the configuration of a screen's area, not of the session.
A file with an (output ...) block per output gives each the tree that block describes; a
file with one tree gives it to every output; and an output the file does not name keeps a
one-region screen with the groups it has (DEFAULT-REGION-TREE), so a configuration written
for a docked machine still starts on a laptop.

A configuration applied at startup meets an empty tree, so this is the reload case made
safe rather than a step a launch depends on; a screen plugged in later is one output's
case of the same question, INSTALL-OUTPUT-REGION-TREE."
  (let ((trees '()))
    (dolist (output (compositor-outputs compositor))
      (push (install-output-region-tree compositor config output) trees))
    (nreverse trees)))

(defun make-decoration-from-config (plist)
  "The DECORATION a configuration's checked decoration PLIST asks for.

A (decoration ...) section gives the frame defaults and its own keys replace them; a
configuration with no such section, or NIL for no configuration at all, answers the
plain decoration -- no border and no bar -- so that a session which has not asked for
chrome behaves as it did before there was any.  Returns a DECORATION."
  (if plist
      (apply #'make-decoration plist)
      +plain-decoration+))

(defun config-binding-signatures (config)
  "CONFIG's bindings as the forms that made them, for an unchanged-file comparison."
  (and config (mapcar #'config-binding-source (config-bindings config))))

(defun config-output-settings (config)
  "CONFIG's per-output settings, as an alist of (name . options), for a reload comparison.

Only blocks that name a mode or a scale appear: a block that only describes a tree has no
settings to apply, and a reload that edited its regions does not re-program the screen."
  (and config
       (loop for description in (config-outputs config)
             for options = (getf description :options)
             when options
               collect (cons (getf description :name) options))))

(defun apply-output-settings (compositor config)
  "Give each output the mode and scale CONFIG names for it; return true when one changed.

A block names its output the way the connector does, and only an output this session has
is touched: a configuration written for a docked machine names ports a laptop does not
have, and that is a wish rather than a mistake.  :MODE is the output's size in layout
coordinates and :SCALE is how many device pixels each of them is, so a 4K panel at scale 2
asks for the 1920x1080 layout on the panel's own 3840x2160 mode.  A VT screen is
programmed through its connector; a headless or nested output is simply resized.  A mode
the card does not offer is logged and left alone.  The caller lays out again when this
answers true, because a screen that changed size has regions to re-fit."
  (let ((changed nil))
    (dolist (description (and config (config-outputs config)))
      (let* ((name (getf description :name))
             (options (getf description :options))
             (output (and name (output-named name compositor))))
        (when (and output options)
          (let ((scale (getf options :scale))
                (mode (getf options :mode)))
            (when (and scale (/= scale (output-scale output)))
              (set-output-scale output scale)
              (setf changed t))
            (when (and mode
                       (not (set-output-mode output (getf mode :width)
                                             (getf mode :height))))
              (srv:log-message
               :warn "config: ~A offers no ~Dx~D mode; the screen keeps the one it has"
               (output-name output) (getf mode :width) (getf mode :height)))
            (when mode
              (setf changed t))))))
    (when changed
      (sync-output-size compositor)
      (relayout-outputs compositor))
    changed))

(defun apply-keyboard (compositor config)
  "Give COMPOSITOR the keyboard CONFIG names, and return true when it did.

A (keyboard ...) section names the XKB rules, model, layout, variant and options the
session's keymap is compiled from, and the repeat settings the seat announces.  The same
keymap is what a key is named by and what a client is handed, so a German layout is one
setting rather than two.  A section that is absent leaves the session's own keymap -- the
one XKB_DEFAULT_* names -- in force.  A layout the library refuses is logged and leaves
the previous keymap working, because a typo in a layout should not cost the keyboard.
Returns true when a keymap was installed."
  (let ((options (and config (config-keyboard config))))
    (if (null options)
        nil
        (handler-case
            (let ((keymap (input:compile-keymap
                           :rules (getf options :rules)
                           :model (getf options :model)
                           :layout (getf options :layout)
                           :variant (getf options :variant)
                           :options (getf options :options))))
              (cf:install-keymap compositor keymap
                                 :repeat-rate (getf options :repeat-rate)
                                 :repeat-delay (getf options :repeat-delay))
              t)
          (input:keymap-error (condition)
            (srv:log-message :warn "config: the keyboard was not installed: ~A" condition)
            nil)))))

(defun apply-pointer (compositor config)
  "Give COMPOSITOR the pointer settings CONFIG names, and return true when it did.

A (pointer ...) section says how the mice accelerate (:ACCEL-SPEED and :ACCEL-PROFILE,
libinput's own vocabulary), whether every pointer that can scrolls with the content
(:NATURAL-SCROLL), and whether the keyboard follows the pointer (:FOCUS-FOLLOWS-MOUSE,
with :FOCUS-DELAY as how long the pointer must rest first).  The device side goes to
CF:SET-POINTER-SETTINGS, which writes it to the mice open now and to the ones plugged in
later; the focus policy goes to SET-FOCUS-FOLLOWS-MOUSE, which arms or cancels the delay.
Naming either focus key is what states the policy, so a section that gives only a delay
turns following off and remembers the delay for when it is turned on.  A section that is
absent leaves both alone, which is the keyboard's rule too: a configuration is not a way
to ask for the default of a setting it does not mention.  Returns true when a section was
applied."
  (let ((options (and config (config-pointer config))))
    (when options
      (cf:set-pointer-settings
       compositor
       (loop for (key value) on options by #'cddr
             when (member key '(:accel-speed :accel-profile :natural-scroll))
               append (list key value)))
      (when (or (member :focus-follows-mouse options)
                (member :focus-delay options))
        (set-focus-follows-mouse compositor
                                 (getf options :focus-follows-mouse)
                                 :delay (getf options :focus-delay)))
      t)))

(defun apply-drag (compositor config)
  "Give COMPOSITOR the drag modifier CONFIG names, and return true when it did.

A (drag ...) section says which modifier turns a press into a drag of a floating window
or a region boundary (:MODIFIER, one of :SUPER, :ALT and :CTRL).  It is one mask on the
compositor, which DRAG-MODIFIER-P reads for the press, the floating grab, the boundary
grab and the gesture cursor shape alike, so changing the file changes the whole gesture.
A section that is absent leaves the modifier alone, which is the rule every session-wide
section follows.  Returns true when a section was applied."
  (let ((options (and config (config-drag config))))
    (when options
      (let ((mask (drag-modifier-mask (or (getf options :modifier) :super))))
        ;; The checker refuses a name the table does not carry; a NIL here would turn the
        ;; gesture off for the whole session, which is worse than the default.
        (when mask
          (setf (compositor-drag-modifier compositor) mask)))
      t)))

(defun apply-environment (compositor config)
  "Give COMPOSITOR the variables CONFIG's (env ...) section names, and return true.

The variables are the session's, not the process's: SPAWN and the lock launcher put them
in the environment of every program they start, so a toolkit that would rather speak X11
is told to speak Wayland without this image's own environment being rewritten under it.  A
section that is absent leaves the list alone, which is the rule every session-wide section
follows.  Returns true when a section was applied."
  (let ((pairs (and config (config-environment config))))
    (when pairs
      (setf (compositor-environment compositor) (copy-tree pairs))
      t)))

(defun apply-cursor (compositor config)
  "Give COMPOSITOR the cursor CONFIG names, and return true when it did.

A (cursor ...) section says how big the pointer is (:SIZE, in layout pixels) and which X
cursor theme its pictures come from (:THEME).  Both are the session's, so the picture is
built again: the compositor's own gesture shape and the named shape a client asked for are
both re-drawn at the new size, and a theme that has no file for a shape falls back to the
built-in table without failing the configuration.  A section that is absent leaves the
cursor alone, which is the rule every session-wide section follows.  Returns true when a
section was applied."
  (let ((options (and config (config-cursor config))))
    (when options
      (setf (compositor-cursor-size compositor) (or (getf options :size) +cursor-size+)
            (compositor-cursor-theme compositor) (getf options :theme))
      (refresh-cursor compositor)
      t)))

(defun config-tree-signature (config)
  "CONFIG's region-tree inputs: the regions, the tree and each output's block."
  (and config (list (config-regions config) (config-region-tree config)
                    (config-outputs config))))

(defun config-layout-signature (config)
  "CONFIG's layout inputs: every section a group's layout can come from.

The (gaps ...) section is one of them even though it names no layout: a group's spacing
comes from it whenever the layout that group runs names none, so a file that edits only
the gaps has to build the layouts again."
  (and config (list (config-default-layout config)
                    (config-workspace-layouts config)
                    (config-group-layouts config)
                    (config-outputs config)
                    (config-regions config)
                    (config-gaps config))))

(defun reapply-window-rules (compositor)
  "Move existing windows where a (rule ... :reapply t) says they belong.

A rule is about where a new window goes, which is why applying a configuration does not
move the windows already on screen; :REAPPLY is the exception the file asks for, and it
is the same placement a launch gets (region, group, layout and float), so a reload that
tightens a rule can pull the window it is about into place.  Minimized and hidden
windows are not in a group's window list and are left where they are.  Returns how many
windows were moved."
  (let ((moved 0)
        (windows '()))
    (dolist (output (compositor-outputs compositor))
      (dolist (leaf (region-leaves (first (output-regions output))))
        (dolist (group (coerce (region-groups leaf) 'list))
          (dolist (window (workspace-windows group))
            (pushnew window windows :test #'eq)))))
    (dolist (window windows)
      (let ((rule (matching-rule window compositor)))
        (when (and rule (getf rule :reapply))
          (multiple-value-bind (region group) (rule-destination compositor rule)
            (when (and region group)
              (let ((spec (getf rule :spec)))
                (when spec
                  (setf (workspace-layout group)
                        (layout-from-spec spec :compositor compositor))))
              (assign-client :client window :region region :group group
                             :float (getf rule :float) :focus nil
                             :compositor compositor)
              (when (getf rule :size)
                (size-floating-window window (getf rule :size) compositor))
              (incf moved))))))
    moved))

(defun apply-config (compositor config &key previous)
  "Apply CONFIG to COMPOSITOR and return COMPOSITOR; PREVIOUS is what was in force.

The compositor's default bindings are reinstalled first, then the configuration's
bindings are added on top, so removing a configuration binding restores the default it
overrode.  A file that describes a region tree divides the outputs the way it says: one
tree for every output, or an (output ...) block per output, with a one-region screen for
any output the file does not name (INSTALL-REGION-TREE).  Every group then gets the layout the most specific section names:
a (group ...) for that group, else a (workspace-layout ...) for its name, else the
:layout of the (region ...) it belongs to, else the configured default, else the built-in
one.  The windows are laid out again and a frame is requested.  The configuration's
window rules are stored on the compositor, where ON-NEW-TOPLEVEL reads them: a rule is
about where a new window goes, so applying a configuration does not move the windows
already on screen unless the rule says :REAPPLY T (REAPPLY-WINDOW-RULES).

A reload passes the configuration that was in force as PREVIOUS, and a section that did
not change is not reapplied: bindings are compared by their forms, the tree by its
sections, the layouts by theirs, the layer rules and the idle policy by value.  That is
what keeps a reload that edits one binding from rebuilding the region tree, restarting
the idle clock or re-flowing a window, and it is why the bindings remember the form that
made them.  CONFIG may be NIL, which
restores the default bindings and layouts; it does not take a region tree away, because
the tree is structure and structure belongs to the file (D143) -- going back to one
region means applying a file that says so.  The bindings this function installed are
remembered on the compositor, which is what lets a later application remove exactly
them."
  (let ((bindings-changed
          (not (and config previous
                    (equal (config-binding-signatures config)
                           (config-binding-signatures previous)))))
        (tree-changed
          (not (and config previous
                    (equal (config-tree-signature config)
                           (config-tree-signature previous)))))
        (layouts-changed
          (not (and config previous
                    (equal (config-layout-signature config)
                           (config-layout-signature previous)))))
        (layers-changed
          (not (and config previous
                    (equal (config-layer-rules config)
                           (config-layer-rules previous)))))
        (idle-changed
          (not (and config previous
                    (equal (config-idle config) (config-idle previous)))))
        (outputs-changed
          (not (and config previous
                    (equal (config-output-settings config)
                           (config-output-settings previous)))))
        (keyboard-changed
          (not (and config previous
                    (equal (config-keyboard config) (config-keyboard previous)))))
        (pointer-changed
          (not (and config previous
                    (equal (config-pointer config) (config-pointer previous)))))
        (decorations-changed
          (not (and config previous
                    (equal (config-client-side-decorations config)
                           (config-client-side-decorations previous)))))
        (cursor-changed
          (not (and config previous
                    (equal (config-cursor config) (config-cursor previous)))))
        (drag-changed
          (not (and config previous
                    (equal (config-drag config) (config-drag previous)))))
        (environment-changed
          (not (and config previous
                    (equal (config-environment config)
                           (config-environment previous))))))
    ;; A decoration's font may have changed, and the shaped-text cache is keyed by
    ;; font, so this is memory rather than correctness: the old font's rasters are
    ;; no longer reachable by any title.
    (text:clear-cache)
    ;; The session's spacing and its decoration expectation are set before anything
    ;; builds a layout from a spec or answers a client: a layout that names no gaps
    ;; inherits these, and a window already on screen is answered from them.
    (setf (compositor-gaps compositor)
          (or (and config (getf (config-gaps config) :width)) 0)
          (compositor-margin compositor)
          (or (and config (getf (config-gaps config) :margin)) 0)
          (compositor-client-side-decorations compositor)
          (and config (config-client-side-decorations config)))
    (when (or (null previous) decorations-changed)
      (answer-decoration-modes compositor))
    ;; Outputs, the keyboard and the pointer first: a screen that changes size, a layout
    ;; that changes names and a mouse that changes speed are what the tree, the bindings
    ;; and the rules are then read against.
    (when (and config outputs-changed)
      (apply-output-settings compositor config))
    (when (or (null previous) keyboard-changed)
      (apply-keyboard compositor config))
    (when (or (null previous) pointer-changed)
      (apply-pointer compositor config))
    (when (or (null previous) cursor-changed)
      (apply-cursor compositor config))
    (when (or (null previous) drag-changed)
      (apply-drag compositor config))
    ;; Before the startup hook's programs are spawned: a toolkit variable is worth
    ;; nothing to a program that has already started.
    (when (or (null previous) environment-changed)
      (apply-environment compositor config))
    (when bindings-changed
      (dolist (binding (compositor-config-bindings compositor))
        (cf:remove-keybinding compositor (car binding) :modifiers (cdr binding)))
      (setf (compositor-config-bindings compositor) nil)
      (install-keybindings compositor)
      (when config
        (dolist (binding (config-bindings config))
          (cf:add-keybinding compositor (config-binding-key binding)
                             (config-binding-function binding)
                             :modifiers (config-binding-modifiers binding)
                             :description (config-binding-description binding))
          (push (cons (config-binding-key binding) (config-binding-modifiers binding))
                (compositor-config-bindings compositor)))))
    (when (and config tree-changed)
      (when (or (config-region-tree config) (config-outputs config))
        (install-region-tree compositor config)))
    (when (or (not previous) layouts-changed)
      (let ((default (and config (config-default-layout config))))
        (dolist (output (compositor-outputs compositor))
          (dolist (region (region-leaves (first (output-regions output))))
            (let ((description (and config (config-output-region config output
                                                                 (region-name region)))))
              (dolist (group (coerce (region-groups region) 'list))
                (setf (workspace-layout group)
                      (layout-from-spec
                       (or (and config (config-group-layout-spec config output region group))
                           (and config (config-workspace-layout-spec config group))
                           (and description (getf description :spec))
                           default
                           (list :type :master))
                       :compositor compositor))))))))
    (setf (compositor-config compositor) config
          (compositor-rules compositor) (and config (config-rules config))
          (compositor-layer-rules compositor) (and config (config-layer-rules config))
          (compositor-decoration compositor)
          (make-decoration-from-config (and config (config-decoration config))))
    ;; The idle policy is the one section whose effect is a timer rather than a value:
    ;; installing it restarts the idle clock, and a configuration without an (idle ...)
    ;; section stops the timer, because a session that did not ask to lock must not.
    (when idle-changed
      (let ((idle (and config (config-idle config))))
        (cf:set-idle-policy compositor
                            :timeout (getf idle :timeout)
                            :blank (getf idle :blank))
        (setf (compositor-lock-command compositor) (getf idle :lock-command))))
    ;; A layer rule can move an existing surface between layers, which changes both the
    ;; stacking and the area the exclusive zones reserve, so the layers are arranged
    ;; again before the layout reads the area.
    (when (or (not previous) layers-changed tree-changed)
      (cf:arrange-layer-surfaces compositor))
    (sync-usable-area compositor)
    (reapply-window-rules compositor)
    (apply-layout compositor)
    compositor))

;;; ---------------------------------------------------------------------------
;;; Queries and the command line's check
;;; ---------------------------------------------------------------------------

(defun current-config (&optional (compositor *compositor*))
  "The configuration COMPOSITOR is running, or NIL for the built-in defaults.

COMPOSITOR defaults to *COMPOSITOR*, so (CURRENT-CONFIG) answers for the running
session.  The result is a CONFIG, whose PATH and slot readers describe what was
applied."
  (and compositor (compositor-config compositor)))

(defun config-schema ()
  "The configuration dialect, as data.

Returns the schema every section is checked against: each entry names the section, its
positional arguments and their types, and the keys it accepts and their types.  The
list is the source of truth for the documentation and for the checker."
  *schema*)

(defun check-config (path &key known-workspaces)
  "Check the configuration at PATH without applying it.

Returns three values: true, the CONFIG and how many top-level forms were code and so
were not checked; or NIL, the CONFIG-ERROR and zero.  KNOWN-WORKSPACES has the same
meaning as in PARSE-CONFIG.  A file that is all sections has nothing skipped, so the
third value is 0 for a data configuration; a Lisp configuration reports the declarations
and expressions it could not check without running."
  (handler-case
      (multiple-value-bind (config skipped)
          (parse-config path :known-workspaces known-workspaces :allow-code t)
        (values t config skipped))
    (config-error (condition)
      (values nil condition 0))))

(defun report-config-check (path)
  "Check PATH and write the verdict, returning 0 for valid and 1 for invalid.

A missing default file is not a failure: it means the built-in defaults apply.  An
explicitly named file that is missing is a failure, because a misspelled path should
not read as a valid empty configuration."
  (let* ((default-p (null path))
         (path (or path (config-file-for-start))))
    (if (and default-p (or (null path) (not (probe-file path))))
        (progn
          (format t "config: no file at ~A; the built-in defaults apply~%"
                  (or path (default-config-file)))
          0)
        (multiple-value-bind (valid result skipped) (check-config path)
          (if valid
              (progn
                (when (and skipped (plusp skipped))
                  (format t "config: ~D top-level form~:P ~:[were~;was~] code and not checked~%"
                          skipped (= skipped 1)))
                (format t "config: ~A: ~D section~:P~%" path
                        (config-section-count result))
                0)
              (progn
                (format *error-output* "~A~%" result)
                1))))))
