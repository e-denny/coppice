;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The configuration coppice ships as a starting point.
;;;;
;;;; A session reads the user's file, $XDG_CONFIG_HOME/coppice/init.lisp, when it exists,
;;;; and falls back to this one otherwise (or to the copy installed as
;;;; $XDG_DATA_DIRS/coppice/init.lisp).  So this is both the typical desktop and the
;;;; example to copy: cp it to ~/.config/coppice/init.lisp and edit.
;;;;
;;;; It is Lisp (D141, D183): the section forms -- bind, layout, decoration, rule,
;;;; layer-rule, idle -- are macros that record the form they were written as and hand it
;;;; to the checker, and everything else is ordinary code.  The two commands below show
;;;; the two ways a file adds one: LAUNCH takes any number of words and VOLUME one step,
;;;; and both are checked when a binding names them.
;;;;
;;;; Nothing here is required.  The compositor's built-in defaults are smaller still
;;;; (Alt+Escape quits, Alt+j/k focus, Alt+1..9 show a workspace); this file is what
;;;; makes a fresh session feel like a desktop.

;;; What to start.  Each entry is a program and its arguments; change them to what the
;;; machine has.  SPAWN looks the program up on PATH and logs, without failing the rest
;;; of the hook, when it is not installed.
(defvar *terminal* '("kitty"))
(defvar *startup-programs*
  '(("waybar")
    ("swaybg" "-c" "1a1a1a")))

(define-command launch (&rest words)
  "Start WORDS as a program in this session; (launch \"kitty\") opens a terminal."
  (apply 'spawn words))

(define-command volume (change)
  "Change the default sink's volume by CHANGE, a wpctl step such as \"5%+\"."
  (spawn "wpctl" "set-volume" "@DEFAULT_AUDIO_SINK@" change))

(add-hook *startup-hook*
          (lambda (compositor)
            (declare (ignore compositor))
            (dolist (words *startup-programs*)
              (when (program-found-p (first words))
                (apply 'spawn words)))))

;;; Keys.  The built-in set stays; these are added to it, and a later bind for the same
;;; key replaces what was there.  A binding action is a command, so it is checked before
;;; it can run.
(bind "Super+Return" (launch "kitty"))
(bind "XF86AudioRaiseVolume" (volume "5%+"))
(bind "XF86AudioLowerVolume" (volume "5%-"))
(bind "Super+o" (overview-toggle))
(bind "Super+l" (lock))

;;; Workspaces.  Nine exist by default; the layout section is the rule for every group
;;; that does not say otherwise, and a workspace-layout gives one group its own rule.
(layout :default :master :master-count 1 :master-ratio 0.6 :gaps 8 :margin 8)
(workspace-layout "4" :scrolling :column-width 1200 :gaps 8)
(workspace-layout "5" :monocle :margin 8)

;;; Chrome: two-pixel rounded borders, a title bar that asks the client whether it draws
;;; its own, and the colours the active and inactive frames use.
(decoration :border-width 2
            :radius 6
            :border-active "#4c7899"
            :border-inactive "#2f343f"
            :background-active "#1e1e1e"
            :background-inactive "#181818"
            :bar :auto
            :bar-height 26)

;;; Where a few known programs belong.  A rule matches the application id or the title,
;;; the first match wins, and a rule is about the next window unless it says :reapply t.
(rule :app-id "firefox" :workspace "2")
(rule :app-id "pavucontrol" :float t)
(rule :title "Picture-in-Picture" :float t)

;;; Layers: the bar on top and smart-hidden for a fullscreen window, the wallpaper behind
;;; everything.
(layer-rule :namespace "waybar" :layer :top :hide t)
(layer-rule :namespace "swaybg" :layer :background)

;;; The idle policy: ask for a lock after five minutes and blank the screen after ten,
;;; the delays measured from the last input.  The lock program is an ext-session-lock
;;; client of your choosing; swaylock is the one this tree's documentation walks through.
(idle :timeout 300 :blank 600 :lock-command ("swaylock" "-c" "101010"))

;;; A plugin is a file in ~/.config/coppice/plugins/, loaded into its own package.  The
;;; tree ships an example at coppice/config/plugins/example.lisp; copy it there and:
;;
;; (load-plugin "example")
