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
               ;; The names, sizes, key syntax and condition every setter shares.
               (:file "src/config-support")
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
               ;; Motion: easing, the animation clock and workspace transitions.
               (:file "src/animation")
               ;; Window, focus, scratchpad, dialog and drag-physics motion built on it.
               (:file "src/motion")
               (:file "src/cursor")
               (:file "src/drag")
               ;; What the pointer asks of the keyboard: follow-the-mouse, with a delay.
               (:file "src/pointer")
               (:file "src/overview")
               (:file "src/maximize")
               (:file "src/window-commands")
               ;; Filing a window into another group, making and deleting a group, and
               ;; choosing the layout that divides one.
               (:file "src/groups")
               (:file "src/config")
               (:file "src/lock")
               (:file "src/spawn")
               ;; Managed Xwayland: the X11 sockets, the satellite child and DISPLAY for
               ;; children.  After LOCK/SPAWN, whose environment and program lookup it
               ;; uses, and before INIT, whose load ends by applying its configuration.
               (:file "src/xwayland")
               ;; The evaluated configuration: COPPICE-USER, its section macros' recording,
               ;; hooks and advice (D141).  After CONFIG, because it hands the forms it
               ;; collects to the checker, and before SESSION, which loads with it.
               (:file "src/init")
               (:file "src/logind")
               ;; The control channel a script uses: forms over a Unix socket, evaluated at
               ;; a reactor safe point.  After CONFIG (a read-only channel asks the command
               ;; registry what mutates) and before SESSION, which owns its lifetime.
               (:file "src/eval-channel")
               (:file "src/session")
               (:file "src/main")
               ;; The configuration a session falls back on, and the example plugin a
               ;; person copies; shipped with the system so a fresh install has a
               ;; starting point rather than the bare built-in defaults.
               (:static-file "config/init.lisp")
               (:static-file "config/plugins/example.lisp")))
