;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later

(defsystem "coppice"
  :description "A daily-driver compositor: layouts, workspaces, rules, config,
and a control surface that is just the running Lisp image."
  :license "GPL-3.0-or-later"
  :version "0.0.1"
  :depends-on ("cl-compositor-framework")
  :serial t
  :components ((:file "src/package")
               (:file "src/layout")
               (:file "src/frame")
               (:file "src/decoration")
               (:file "src/workspace")
               (:file "src/region")
               ;; One file per layout policy.  Each registers itself with DEFINE-LAYOUT,
               ;; so a configuration names a policy and this file list is the only place
               ;; the built-in ones are enumerated.
               (:module "src/layouts"
                :serial t
                :components ((:file "master-stack")
                             (:file "dwindle")
                             (:file "floating")
                             (:file "scrolling")
                             (:file "monocle")
                             (:file "stacking")))
               (:file "src/state")
               (:file "src/compositor")
               (:file "src/cursor")
               (:file "src/drag")
               (:file "src/overview")
               (:file "src/maximize")
               (:file "src/window-commands")
               (:file "src/config")
               ;; The evaluated configuration: COPPICE-USER, its section macros' recording,
               ;; hooks and advice (D141).  After CONFIG, because it hands the forms it
               ;; collects to the checker, and before SESSION, which loads with it.
               (:file "src/init")
               (:file "src/lock")
               (:file "src/logind")
               (:file "src/session")
               (:file "src/main")))
