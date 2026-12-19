;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The one command that runs the whole suite, and says so when it runs nothing.
;;;;
;;;; Rove can find a system's suites on its own -- (rove:run :cl-wayland-tests) --
;;;; by mapping every fasl back to the source file it came from and asking which
;;;; package was current there.  That mapping only holds when the fasl lives in
;;;; ASDF's user cache: build with a different output translation (a cold-cache
;;;; check, a packager's build) and every suite silently disappears while the run
;;;; still reports success.  A suite that runs zero tests and exits 0 is worse
;;;; than no suite, so the packages are named here, and a missing or empty one is
;;;; a failure.
;;;;
;;;; Naming them means adding a test file is a two-line change: the .asd component
;;;; and +SUITES+.

(in-package #:cl-user)

(defpackage #:wayland.test.runner
  (:use #:cl)
  (:import-from #:rove/core/suite/package #:suite-tests)
  (:import-from #:rove/core/stats #:*stats* #:stats)
  (:documentation
   "Runs every test suite in cl-wayland-tests and reports one verdict.")
  (:export #:run-all
           #:select-suites
           #:list-suites
           #:main
           #:+suites+))

(in-package #:wayland.test.runner)

(defparameter +suites+
  '(wayland.test.wire
    wayland.test.io
    wayland.test.object
    wayland.test.reactor
    wayland.test.schema
    wayland.test.codegen
    wayland.test.input
    wayland.test.client
    wayland.test.server
    wayland.test.scene
    wayland.test.render
    wayland.test.dmabuf
    wayland.test.drm
    wayland.test.drm-modeset
    wayland.test.drm-frame
    wayland.test.session
    wayland.test.libinput
    wayland.test.switcher
    wayland.test.text
    wayland.test.data-device
    wayland.test.layer-shell
    wayland.test.idle-inhibit
    wayland.test.idle
    wayland.test.dbus
    wayland.test.logind
    wayland.test.presentation-time
    wayland.test.cursor-shape
    wayland.test.xcursor
    wayland.test.output-protocols
    wayland.test.color-management
    wayland.test.tearing-control
    wayland.test.pointer-constraints
    wayland.test.pointer-gestures
    wayland.test.text-input
    wayland.test.input-method
    wayland.test.tablet
    wayland.test.syncobj
    wayland.test.viewporter
    wayland.test.subsurface
    wayland.test.damage-buffer
    wayland.test.buffer-lifetime
    wayland.test.screencopy
    wayland.test.multi-output
    wayland.test.init
    wayland.test.activation-toplevels
    wayland.test.session-lock
    wayland.test.tinywl
    wayland.test.rattoon
    wayland.test.windows
    wayland.test.config
    wayland.test.xwayland
    wayland.test.eval-channel)
  "The test packages, in dependency order.  Each names one file's suite.")

(defun suite-result (suite style)
  "Run SUITE under a fresh reporter and return its pass flag and three counts.

SUITE is a Rove suite object and STYLE names the reporter, such as :spec or :dot.
The four values are the pass flag, the number of tests, the number of failed tests
and the number of pending tests.

A reporter *is* the statistics object Rove records into, and ROVE:WITH-REPORTER
gives each suite a fresh one.  Binding a bare STATS object instead would keep the
counters tidy but silence the reporter, so a failing suite would say how many tests
failed and nothing about which."
  (rove:with-reporter style
    (let ((passed-p (rove:run-suite suite)))
      (values passed-p
              (length (suite-tests suite))
              (length (rove:failed-tests *stats*))
              (length (rove:pending-tests *stats*))))))

;;; ---------------------------------------------------------------------------
;;; Selecting suites
;;;
;;; A full run is thousands of tests and takes minutes; while one file is being
;;; changed, a pattern for its suite is the difference between a check and a wait.
;;; A pattern is a case-insensitive substring of the package name, so "screencopy",
;;; "buffer" and "wayland.test.server" all do what they read like.  A pattern that
;;; names nothing is a failure: a run of zero suites must never look green.
;;; ---------------------------------------------------------------------------

(defun suite-name (suite)
  "The package name of SUITE as a lowercase string, which is what a pattern spells."
  (string-downcase (symbol-name suite)))

(defun suite-arguments ()
  "The arguments a script passed after `--`, or NIL.

SBCL leaves a program's own arguments after the `--` that ends its option list, and
UIOP:COMMAND-LINE-ARGUMENTS hands back the whole command line -- the --eval forms and
--non-interactive included.  Everything before that marker is SBCL's, not a suite
pattern; a bare (RUN-ALL) from ASDF's test-op has no marker at all and so asks for
every suite."
  (cdr (member "--" (uiop:command-line-arguments) :test #'string=)))

(defun select-suites (patterns &key (suites +suites+))
  "Return the suites in SUITES that PATTERNS name, and the patterns that named none.

Each pattern is a case-insensitive substring of a suite's package name.  The matched
suites come back in the order SUITES holds them, so a subset reads in the same order
as the full run; the unmatched patterns come back as they arrived, for the caller to
refuse.  Two patterns that both name one suite run it once."
  (let* ((needles (mapcar #'string-downcase patterns))
         (hit-p (lambda (suite)
                  (some (lambda (needle) (search needle (suite-name suite))) needles))))
    (values (remove-if-not hit-p suites)
            (remove-if (lambda (pattern)
                         (some (lambda (suite)
                                 (search (string-downcase pattern) (suite-name suite)))
                               suites))
                       patterns))))

(defun list-suites (&optional (stream *standard-output*))
  "Print one line per suite in +SUITES+ and return how many there are."
  (dolist (name +suites+)
    (format stream "~A~%" (suite-name name)))
  (length +suites+))

(defun run-all (&key (stream *standard-output*) (style :spec) (suites +suites+))
  "Run SUITES and report a single verdict on STREAM.

SUITES is the list of suite packages to run and defaults to all of +SUITES+.  STREAM
receives the summary line, one line per problem, and the final PASSED or FAILED word;
STYLE names the reporter given each suite.  Returns true when every suite asked for
was found, held tests and passed.  An empty list is a failure, not a green run of
nothing."
  (when (null suites)
    (format stream "~&no suite was selected, so nothing was run~%")
    (return-from run-all nil))
  (let ((all-passed t)
        (problems '())
        (tests 0)
        (failed 0)
        (pending 0))
    (dolist (name suites)
      (let ((suite (rove:find-suite name)))
        (cond
          ((null suite)
           (setf all-passed nil)
           (push (format nil "suite ~A is not defined; did its file load?" name)
                 problems))
          ((zerop (length (suite-tests suite)))
           (setf all-passed nil)
           (push (format nil "suite ~A contains no tests" name) problems))
          (t
           (multiple-value-bind (passed-p suite-tests suite-failed suite-pending)
               (suite-result suite style)
             (unless passed-p
               (setf all-passed nil))
             (incf tests suite-tests)
             (incf failed suite-failed)
             (incf pending suite-pending))))))
    (format stream "~&~D suite~:P, ~D test~:P, ~D failed, ~D skipped~%"
            (length suites) tests failed pending)
    (dolist (problem (reverse problems))
      (format stream "  ~A~%" problem))
    (let ((ok (and all-passed (null problems))))
      (format stream "~&~:[FAILED~;PASSED~]~%" ok)
      ok)))

(defun main ()
  "Entry point for scripts: run the suites named on the command line, or everything.

The exit status is 0 on success and 1 otherwise, which is what a script or a build
step reads.  Arguments after `--` are suite patterns (see SELECT-SUITES); with none,
every suite runs, which is the verdict that matters.  `--list` prints the suite names
instead.  The compact reporter is right for logs; TEST_VERBOSE=1 asks for every
assertion and its form, which is what a failure read in a terminal needs."
  (let ((arguments (suite-arguments))
        (style (if (uiop:getenv "TEST_VERBOSE") :spec :dot)))
    (cond
      ((member "--list" arguments :test #'string=)
       (list-suites)
       (uiop:quit 0))
      ((null arguments)
       (uiop:quit (if (run-all :style style) 0 1)))
      (t
       (multiple-value-bind (suites unmatched) (select-suites arguments)
         (when unmatched
           (format *error-output* "~&no suite matches ~{~S~^, ~}; the suites are:~%"
                   unmatched)
           (let ((*standard-output* *error-output*))
             (list-suites))
           (uiop:quit 1))
         (format *standard-output* "~&~D of ~D suites selected: ~{~A~^, ~}~%"
                 (length suites) (length +suites+) (mapcar #'suite-name suites))
         (uiop:quit (if (run-all :suites suites :style style) 0 1)))))))
