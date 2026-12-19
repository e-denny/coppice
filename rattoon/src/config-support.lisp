;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The small pieces the configuration setters share.
;;;;
;;;; A configuration is Lisp loaded into the running image: each setter changes the
;;;; compositor directly, and nothing here describes a schema.  What is left is the
;;;; vocabulary several setters happen to use -- how a name becomes a string, how a
;;;; size string becomes two numbers, how a key specification becomes a modifier mask --
;;;; plus the condition a load reports when a form signals.

(in-package #:cl-user)

(in-package #:rattoon)

;;; ---------------------------------------------------------------------------
;;; Conditions
;;; ---------------------------------------------------------------------------

(define-condition config-error (error)
  ((file :initarg :file :initform nil :reader config-error-file)
   (detail :initarg :detail :initform "invalid configuration"
           :reader config-error-detail))
  (:report (lambda (condition stream)
             (format stream "~A: ~A"
                     (or (config-error-file condition) "config")
                     (config-error-detail condition))))
  (:documentation
   "A configuration file that could not be loaded.

FILE is where it came from and DETAIL is the sentence the report prints.  A configuration
is Lisp, so the error is whatever the form that failed actually signalled, reported with
the file it was read from."))

;;; ---------------------------------------------------------------------------
;;; Names and values
;;; ---------------------------------------------------------------------------

(defun config-name-string (value &key downcase)
  "VALUE as a name string, optionally downcased.

Strings keep their spelling, symbols lose their case, and anything else is printed.  A
configuration may write a name as a string or as a symbol where the value is evaluated:
the two mean the same name."
  (let ((name (typecase value
                (string value)
                (symbol (symbol-name value))
                (t (princ-to-string value)))))
    (if downcase (string-downcase name) name)))

(defun config-group-name (value)
  "VALUE as a group name: a string keeps its spelling, a symbol is downcased."
  (if (stringp value) value (config-name-string value :downcase t)))

(defun config-keyword (value)
  "VALUE as a keyword: the spelling a keyword-valued option uses."
  (if (keywordp value)
      value
      (intern (string-upcase (config-name-string value)) :keyword)))

(defun config-proper-list-p (thing)
  "True when THING is a proper list."
  (and (listp thing)
       (loop for tail = thing then (cdr tail)
             while (consp tail)
             finally (return (null tail)))))

(defun plist-without-keys (plist keys)
  "PLIST without the pairs whose key is in KEYS, in order."
  (loop for (key value) on plist by #'cddr
        unless (member key keys)
          append (list key value)))

(defun plist-merged (base override)
  "BASE with OVERRIDE's keys replacing its own, in OVERRIDE's order first."
  (append override
          (loop for (key value) on base by #'cddr
                unless (member key (loop for (k v) on override by #'cddr collect k))
                  append (list key value))))

(defun parse-size-value (value)
  "VALUE as (WIDTH HEIGHT) from a string such as \"800x600\" or a two-element list, or NIL."
  (let ((size (cond
                ((stringp value)
                 (let* ((text (string-trim " " value))
                        (at (position #\x text)))
                   (and at
                        (list (parse-integer text :end at :junk-allowed t)
                              (parse-integer text :start (1+ at) :junk-allowed t)))))
                ((and (config-proper-list-p value) (= 2 (length value)))
                 (copy-list value)))))
    (and size
         (every (lambda (dimension) (and (integerp dimension) (plusp dimension))) size)
         size)))

(defun parse-scale-value (value)
  "VALUE as a positive scale, or NIL when it is not one.

A scale is device pixels per layout coordinate and may be fractional: 2, 3/2, 1.5
and \"1.5\" all mean something, and a float is turned into the simplest exact ratio
it names (1.5 is 3/2) so that one value has one representation in a session and in
the state the model compares.  Zero, a negative number and anything that is not a
number answer NIL, which the setter reports rather than storing."
  (let* ((raw (if (stringp value)
                  (ignore-errors (read-from-string (string-trim " " value)))
                  value))
         (scale (cond ((integerp raw) raw)
                      ((rationalp raw) raw)
                      ((floatp raw) (rationalize raw))
                      (t nil))))
    (and scale (plusp scale) scale)))

(defun config-layout-spec (type options)
  "The layout spec TYPE and OPTIONS describe, or NIL when neither is given.

TYPE is a layout name, or a list whose first element is the name and whose rest is the
options; OPTIONS are the extra keys written beside it and win over the list's own.  A
spec is a plist with :TYPE, the form LAYOUT-FROM-SPEC reads."
  (let* ((list-options (cond
                         ((null type) nil)
                         ((consp type) (rest type))
                         (t nil)))
         (name (cond
                 ((null type) nil)
                 ((consp type) (first type))
                 (t type)))
         (options (plist-merged list-options options)))
    (cond
      ((and (null name) options)
       (error "layout options need a layout name: pass :layout :master, or a type first"))
      ((null name) nil)
      (t (list* :type (config-keyword name) options)))))

(defun config-compositor ()
  "The compositor a configuration setter changes, or an error outside a load."
  (or *compositor*
      (error "a configuration setter was called outside a session")))

;;; ---------------------------------------------------------------------------
;;; Keys
;;; ---------------------------------------------------------------------------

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
  "Modifier names a key specification may use, and the mask each sets.

Matching in the compositor is exact on the modifier mask, so the order names appear in
does not matter; the last name in a key specification is the key itself.")

(defun parse-key-spec (spec)
  "Parse SPEC, a key specification such as \"Super+Shift+1\".

Returns two values, the modifier mask and the key name.  Signals an error for a name
that is not a string, an unknown modifier, a repeated modifier or an empty key."
  (unless (and (stringp spec) (plusp (length spec)))
    (error "a key binding needs a non-empty string such as \"Super+Return\""))
  (let* ((parts (uiop:split-string spec :separator "+"))
         (key (string-trim " " (first (last parts))))
         (modifiers (butlast parts))
         (mask 0)
         (seen '()))
    (when (zerop (length key))
      (error "the key in ~S is empty" spec))
    (dolist (name modifiers)
      (let* ((name (string-upcase (string-trim " " name)))
             (entry (assoc name *modifier-names* :test #'string=)))
        (unless entry
          (error "unknown modifier ~S in ~S" name spec))
        (when (member name seen :test #'string=)
          (error "the modifier ~S appears twice in ~S" name spec))
        (push name seen)
        (setf mask (logior mask (cdr entry)))))
    (values mask key)))
