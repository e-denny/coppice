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
;;;; It is Lisp (D141, D183): the configuration is set by calling functions --
;;;; SET-DEFAULT-LAYOUT, SET-DECORATION, ADD-WINDOW-RULE, SET-ENVIRONMENT-VARIABLES and the
;;;; rest -- and DEFINE-KEY is the one macro, because a key's action is code that runs when
;;;; the key is pressed.  Everything else is ordinary code, including the commands below:
;;;; LAUNCH takes any number of words, VOLUME one step, and SHOW-GROUP and MOVE-TO-GROUP
;;;; call the compositor's own commands.
;;;;
;;;; Nothing here is required.  The compositor's built-in defaults are smaller still
;;;; (Alt+Escape quits, Alt+j/k focus, Alt+1..9 show a workspace); this file is what
;;;; makes a fresh session feel like a desktop.

;;; The screen and the keyboard.  Both are commented out because the defaults are the
;;; machine's own: the card's preferred mode, and the layout XKB_DEFAULT_LAYOUT names.
;;; :mode is the size in layout coordinates and :scale is how many device pixels each
;;; of them is, so a 4K panel at scale 2 wants the 1920x1080 layout on its 3840x2160 mode.
;;; The scale may be fractional: 3/2 on that panel is a 2560x1440 layout, and the card
;;; still gets its 3840x2160 mode.  Naming only :scale keeps the mode the card prefers.
;;
;; (configure-output "eDP-1" :mode "1920x1200" :scale 1)
;; (configure-output "HDMI-A-1" :scale 3/2)
;; :adaptive-sync t asks that screen for variable refresh (VRR) when the card supports it.
;; (configure-output "eDP-1" :adaptive-sync t)
;; (set-keyboard :layout "us" :variant "colemak" :repeat-rate 25 :repeat-delay 600)

;;; The pointer's picture.  The built-in shapes are 16 pixels; a bigger size is crisper on
;;; a large screen, and a theme draws the names X toolkits ask for from the files under
;;; ~/.icons or /usr/share/icons.  A shape the theme does not have falls back to the
;;; built-in one, so a half-installed theme is not a session without a pointer.
;;
;; (set-cursor :size 24 :theme "Adwaita")

;;; The mouse.  Also commented out, because each device knows its own speed and direction:
;;; a touchpad scrolls with the content and a wheel keeps the wheel's direction unless this
;;; says otherwise.  :accel-speed is libinput's -1 to 1 with 0 the device's own, and
;;; :focus-delay is how long the pointer must rest before the keyboard follows it.
;;
;; (set-pointer :accel-speed 0.2 :accel-profile :adaptive :natural-scroll t
;;          :focus-follows-mouse t :focus-delay 0.15)

;;; What to start.  Each entry is a program and its arguments; change them to what the
;;; machine has.  SPAWN looks the program up on PATH and logs, without failing the rest
;;; of the hook, when it is not installed.
(defvar *terminal* '("kitty"))
(defvar *startup-programs*
  '(("waybar")
    ("swaybg" "-c" "1a1a1a")
    ;; The policy-kit agent, so pkexec, a package manager asking for the superuser and
    ;; an udisks mount ask on this screen instead of answering "no agent is available".
    ;; A passphrase for an SSH key is not one of those: SSH never asks polkit.  It asks
    ;; SSH_AUTH_SOCK's agent (gcr-ssh-agent here, whose own dialog is what pops up) and,
    ;; having no terminal, SSH_ASKPASS.  The socket comes from the session environment,
    ;; which scripts/coppice.sh takes back from the user manager (D233).
    ("/usr/lib/mate-polkit/polkit-mate-authentication-agent-1")))

(defun launch (&rest words)
  "Start WORDS as a program in this session; (launch \"kitty\") opens a terminal."
  (apply 'spawn words))

(defun volume (change)
  "Change the default sink's volume by CHANGE, a wpctl step such as \"5%+\"."
  (spawn "wpctl" "set-volume" "@DEFAULT_AUDIO_SINK@" change))

;;; The two group commands the key map below needs.  A session's number of groups is a
;;; command-line choice (--workspaces), so a key that names group 7 in a four-group
;;; session must do nothing rather than fail: these look the group up first.  A user
;;; file that knows its own groups can call SWITCH-WORKSPACE and MOVE-WINDOW-TO-WORKSPACE
;;; directly, which also checks the names when the file is read.
(defun show-group (name)
  "Show the group or tag called NAME; do nothing when this session has no such group."
  (let ((group (workspace-named name)))
    (when group (switch-workspace group))))

(defun move-to-group (name)
  "Move the focused window to the group or tag NAME, and follow it there."
  (let ((group (workspace-named name)))
    (when group (move-window-to-workspace group))))

(add-hook *startup-hook*
          (lambda (compositor)
            (declare (ignore compositor))
            (dolist (words *startup-programs*)
              (when (program-found-p (first words))
                (apply 'spawn words)))))

;;; Keys.
;;;
;;; This is the whole map a fresh session has, because this file is also what a session
;;; with no user file reads: the built-in Alt keys stay, and a later define-key for the
;;; same key replaces what was there.  A binding's action is Lisp, evaluated when the key
;;; is pressed; the function it calls is the same one the REPL and a script call.
;;;
;;; Focus moves by screen direction (arrows and the vim row), and so does moving a
;;; window: the window trades places with the neighbour in that direction.  Tab walks
;;; the windows in layout order, which is also how a frame's tabs are cycled.

;;; The modifier every binding below starts with.  A nested session runs inside a
;;; compositor that already holds Super: the parent takes it for its own bindings and
;;; does not pass it down, so Alt is the only prefix the window can see.  A session on
;;; its own TTY owns the keyboard and takes Super, which is the desktop convention and
;;; leaves Alt to the programs.  The mode is read once, when this file is loaded; a
;;; running session's mode cannot change, so a reload reads the same answer.
(defparameter *prefix*
  (if (and *session* (eq (session-mode *session*) :drm))
      "Super"
      "Alt")
  "The modifier a binding starts with: Super on a TTY session, Alt when nested.")

(defun key (chord)
  "CHORD under this session's modifier, such as (key \"Shift+q\")."
  (format nil "~A+~A" *prefix* chord))

(defparameter *floating*
  (if (equal *prefix* "Super") "Alt" "Ctrl")
  "The second modifier of the floating-window layer: Alt with Super, Ctrl with Alt.

Alt+Alt is not a chord, and Alt+arrow already focuses, so a nested session cannot use
Alt for both.  Ctrl is the layer the nested map has always used for a nudge.")

(defun key2 (chord)
  "CHORD under this session's prefix and the floating layer's second modifier."
  (format nil "~A+~A+~A" *prefix* *floating* chord))

(define-key (key "Left")  (focus-window :direction :left))
(define-key (key "Down")  (focus-window :direction :down))
(define-key (key "Up")    (focus-window :direction :up))
(define-key (key "Right") (focus-window :direction :right))
(define-key (key "h") (focus-window :direction :left))
(define-key (key "j") (focus-window :direction :down))
(define-key (key "k") (focus-window :direction :up))
(define-key (key "l") (focus-window :direction :right))
(define-key (key "Tab")       (focus-next-window))
(define-key (key "Shift+Tab") (focus-previous-window))

(define-key (key "Shift+Left")  (move-window :direction :left))
(define-key (key "Shift+Down")  (move-window :direction :down))
(define-key (key "Shift+Up")    (move-window :direction :up))
(define-key (key "Shift+Right") (move-window :direction :right))
(define-key (key "Shift+h") (move-window :direction :left))
(define-key (key "Shift+j") (move-window :direction :down))
(define-key (key "Shift+k") (move-window :direction :up))
(define-key (key "Shift+l") (move-window :direction :right))

;;; Groups.  A region is a screen or a side of a split, and its groups are its
;;; workspaces -- or its tags, if the file says (define-region ... :grouping :tags).  The same
;;; two keys mean both: a digit shows that group, and the digit with Shift files the
;;; focused window into it, which in a tag region adds a tag rather than moving house.
;;; The brackets step one group at a time and wrap.
(define-key (key "1") (show-group "1"))
(define-key (key "2") (show-group "2"))
(define-key (key "3") (show-group "3"))
(define-key (key "4") (show-group "4"))
(define-key (key "5") (show-group "5"))
(define-key (key "6") (show-group "6"))
(define-key (key "7") (show-group "7"))
(define-key (key "8") (show-group "8"))
(define-key (key "9") (show-group "9"))
(define-key (key "Shift+1") (move-to-group "1"))
(define-key (key "Shift+2") (move-to-group "2"))
(define-key (key "Shift+3") (move-to-group "3"))
(define-key (key "Shift+4") (move-to-group "4"))
(define-key (key "Shift+5") (move-to-group "5"))
(define-key (key "Shift+6") (move-to-group "6"))
(define-key (key "Shift+7") (move-to-group "7"))
(define-key (key "Shift+8") (move-to-group "8"))
(define-key (key "Shift+9") (move-to-group "9"))
(define-key (key "bracketleft")  (switch-workspace :previous))
(define-key (key "bracketright") (switch-workspace :next))
(define-key (key "Shift+bracketleft")  (move-window-to-workspace :previous))
(define-key (key "Shift+bracketright") (move-window-to-workspace :next))

;;; Making and deleting a group, and the layout that divides one.  A group with windows
;;; in it is not deleted: the command refuses it and the log says why.
(define-key (key "Shift+n") (create-workspace))
(define-key (key "Shift+c") (delete-workspace))
(define-key (key "t")       (cycle-layout))
(define-key (key "Shift+t") (set-layout :master))
(define-key (key "r")       (cycle-extent))
(define-key (key "Shift+r") (cycle-extent :direction :previous))
(define-key (key "Shift+f") (set-layout :floating))
(define-key (key "Ctrl+h") (adjust-master-ratio -0.05))
(define-key (key "Ctrl+l") (adjust-master-ratio 0.05))

;;; A floating window, nudged by key: PREFIX+Alt and an arrow moves the focused one
;;; eight pixels (PREFIX+Ctrl when nested, because Alt is the prefix there), and Shift
;;; with those resizes from that edge.  A nudge that reaches the
;;; region's edge or another window's edge lands on it, so a small window is put
;;; against a neighbour without counting pixels; a binding that wants a grid too says
;;; :grid, as (move-floating :left :grid 16) does.
(define-key (key2 "Left")  (move-floating :left))
(define-key (key2 "Right") (move-floating :right))
(define-key (key2 "Up")    (move-floating :up))
(define-key (key2 "Down")  (move-floating :down))
(define-key (key2 "Shift+Left")  (resize-floating :left))
(define-key (key2 "Shift+Right") (resize-floating :right))
(define-key (key2 "Shift+Up")    (resize-floating :up))
(define-key (key2 "Shift+Down")  (resize-floating :down))

;;; The environment every program this session starts is given.  A toolkit that would still
;;; rather speak X11 is told to speak Wayland -- which on a compositor with no Xwayland is
;;; the only way the program can run at all -- and a bar's own children inherit it, because
;;; the bar inherited it first.  Only programs this session starts are affected; nothing
;;; outside it changes.  Remove a line whose program crashes with the variable rather than
;;; without it; the value "wayland;xcb" lets Qt fall back to X11 when a plugin is missing.
(set-environment-variables "MOZ_ENABLE_WAYLAND" "1"                 ; Firefox and Thunderbird
     "GDK_BACKEND" "wayland"                  ; GTK 3 and GTK 4
     "QT_QPA_PLATFORM" "wayland;xcb"          ; Qt 5 and Qt 6, with a fallback
     "SDL_VIDEODRIVER" "wayland"              ; SDL2 games and emulators
     "CLUTTER_BACKEND" "wayland"              ; the GNOME-era toolkits
     "ELECTRON_OZONE_PLATFORM_HINT" "auto")   ; Electron's own way of saying "prefer Wayland"

;;; Xwayland.  When xwayland-satellite is installed, the compositor owns the X11 socket,
;;; starts the satellite only when an X client first connects, and gives children DISPLAY;
;;; a crash is restarted without a key or a manual launch.  Remove this block to leave X11
;;; to the environment the session inherited.
(when (program-found-p "xwayland-satellite")
  (set-xwayland :enabled t))

;;; The pointer gesture.  A modifier and the left button drag a floating window, resize it
;;; from an edge or corner, or move a region split's line; Super is the default, and a
;;; session nested inside a compositor that takes Super names another one instead.
;;
;; (set-drag-modifier :alt)

;;; A modifier and the wheel are keys too: one gesture moves one group, whether it is a
;;; notch of a wheel or a flick on a touchpad, and an ordinary scroll still goes to the
;;; window under the pointer.  ScrollLeft and ScrollRight are the horizontal axis.
(define-key (key "ScrollDown") (switch-workspace :next))
(define-key (key "ScrollUp") (switch-workspace :previous))

;;; Windows, the session and the chrome.  These restate the built-in defaults so the
;;; file shows one map rather than half a one; the unminimize key moves, because Shift
;;; with n is new group here.
(define-key (key "Return") (launch "kitty"))
(define-key (key "q") (close-window))
(define-key (key "Shift+q") (kill-window))
(define-key (key "m") (toggle-maximized-window))
(define-key (key "n") (minimize-focused-window))
(define-key (key "Shift+m") (unminimize-window))
(define-key (key "minus") (scratchpad-toggle))
(define-key (key "Shift+minus") (move-window-to-scratchpad))
(define-key (key "o") (overview-toggle))
(define-key (key "Escape") (lock-now))
;; Quit on a chord of the map's own.  The built-in Alt+Escape quits too, but when the
;; prefix is Alt (a nested session) this file's lock takes that key, so the map has to
;; say which chord ends the session or a nested window would have none.
(define-key (key "Shift+Escape") (quit))
(define-key "XF86AudioRaiseVolume" (volume "5%+"))
(define-key "XF86AudioLowerVolume" (volume "5%-"))

;;; Workspaces.  Nine exist by default; SET-DEFAULT-LAYOUT is the rule for every group
;;; that does not say otherwise, and SET-WORKSPACE-LAYOUT gives one group its own rule.
;;; The gaps are the session's, so one line spaces every group that names none; a region
;;; or a group that wants its own says :gaps and :margin on its layout instead.
(set-gaps :width 8 :margin 8)
(set-default-layout :master :master-count 1 :master-ratio 0.6)
;;; Group 4 is a strip: a new column takes half the screen, and Super+r steps the
;;; focused one through a third, a half, two thirds and the whole of it.  A fixed
;;; :column-width in pixels is the other way to say how wide a column is.
(set-workspace-layout "4" :scrolling :extent-presets '(1/3 1/2 2/3 1) :default-extent 1/2)
(set-workspace-layout "5" :monocle)

;;; Chrome: two-pixel rounded borders, a title bar that asks the client whether it draws
;;; its own, and the colours the active and inactive frames use.  :client-side t would say
;;; the opposite for the whole session -- every window is told to draw its own decorations
;;; and none gets a bar -- which is what a desktop built from toolkits with header bars
;;; wants.
(set-decoration :border-width 2
            :radius 6
            :border-active "#4c7899"
            :border-inactive "#2f343f"
            :background-active "#1e1e1ee6"   ; a little translucent so the backdrop shows
            :background-inactive "#181818e6"
            :blur 12                          ; frost what is behind the frame
            :shadow-blur 20                   ; soft shadow under a frame with a client
            :shadow-colour "#00000080"
            :shadow-x 0
            :shadow-y 4
            :bar :auto
            :bar-height 26)

;;; Motion: every event has its own table, inheriting :duration and :curve from the
;;; top level.  Curves are a built-in name, a cubic Bézier (four numbers), a spring
;;; (:spring damping stiffness), or a name DEFINE-CURVE registered.  Built-in
;;; defaults are instant; this block is the starting point for a desktop.
;;;
;;; A transition can also name a shader effect with :effect on its table.  The shipped
;;; presets are :pixelate, :wave, :ripple and :swirl; a custom one is a GLES2
;;; fragment shader, optionally with the matching CPU warp for the reference renderer:
;;;
;; (define-effect :mirror
;;   :glsl "precision mediump float; varying vec2 v_texcoord;
;;          uniform sampler2D texture_sampler; uniform vec2 uv_origin;
;;          uniform vec2 uv_scale;
;;          void main() {
;;              vec2 uv = vec2(1.0 - v_texcoord.x, v_texcoord.y);
;;              gl_FragColor = texture2D(texture_sampler, uv_origin + uv * uv_scale);
;;          }"
;;   :pixel (lambda (u v progress width height)
;;            (declare (ignore progress width height))
;;            (values (- 1d0 u) v)))
(set-animations :enabled t
                :duration 0.25
                :curve :ease-out
                :windows-in '(:enabled t :style :popin :scale 0.5
                              :curve (:spring 1.0 900.0))
                :windows-out '(:enabled t :style :popin :scale 0.8
                               :curve (:spring 1.0 1400.0))
                :windows-minimize '(:enabled t :scale 0.8
                                    :curve (:spring 1.0 900.0))
                :windows-move '(:enabled t :curve (:spring 1.0 800.0))
                :windows-resize '(:enabled t :curve (:spring 1.0 900.0))
                :windows-opacity '(:enabled t :curve (:spring 1.0 900.0))
                :workspaces '(:enabled t :style :slide :curve (:spring 1.0 800.0))
                :overview '(:enabled t :curve (:spring 1.0 800.0)
                            :workspace-curve (:spring 1.0 1000.0))
                :scratchpad '(:enabled t :curve (:spring 1.0 800.0)
                              :dim 0.8 :blur nil)
                :dialogs '(:enabled t :dim 0.3)
                :border '(:enabled t :curve (:spring 1.0 900.0))
                :dim-unfocused '(:enabled t :dim 0.0)
                :layers '(:enabled nil)
                :windows-drag '(:physics t
                                :stiffness 36.0 :damping 6.5 :coupling 100.0
                                :pointer-response 2.0 :max-displacement-px 200.0
                                :settle-after-pause-s 0.25))

;;; Where a few known programs belong.  A rule matches the application id or the title,
;;; the first match wins, and a rule is about the next window unless it says :reapply t.
;;; A toolkit window that draws its own header bar and never negotiates
;;; zxdg_decoration_manager_v1 -- GTK does not -- shows that bar *and* this file's bar.
;;; :bar :never gives it the frame's border alone, so the window wears one title bar.
;;
;; (add-window-rule :app-id "pavucontrol" :decoration '(:bar :never))

(add-window-rule :app-id "firefox" :workspace "2")
(add-window-rule :app-id "pavucontrol" :float t)
(add-window-rule :title "Picture-in-Picture" :float t)
;; The policy-kit agent's dialog is a modal question, not a window to tile: floated at its
;; own size with nothing rearranging around it while it waits for a password.  The app id
;; is mate-polkit's agent and the title is the dialog's; POLKIT-GNOME's dialog carries the
;; same title with its own app id, which is why the title rule is there as well.
(add-window-rule :app-id "polkit-mate-authentication-agent-1" :float t)
(add-window-rule :title "Authenticate" :float t)
;; The password dialogs that belong to no window of their own -- a zenity askpass shim, gcr's
;; prompter for an SSH key -- are questions too, and they set no parent for a compositor to
;; recognise them by, so each program needs its line.  They float centred, like every window
;; a rule floats.
(add-window-rule :app-id "zenity" :float t)
(add-window-rule :app-id "gcr-prompter" :float t)

;;; Layers: the bar on top and smart-hidden for a fullscreen window, the wallpaper behind
;;; everything.
(add-layer-rule :namespace "waybar" :layer :top :hide t)
(add-layer-rule :namespace "swaybg" :layer :background)

;;; The idle policy: ask for a lock after five minutes and blank the screen after ten,
;;; the delays measured from the last input.  The lock program is an ext-session-lock
;;; client of your choosing; swaylock is the one this tree's documentation walks through.
(set-idle-policy :timeout 300 :blank 600 :lock-command '("swaylock" "-c" "101010"))

;;; A plugin is a file in ~/.config/coppice/plugins/, loaded into its own package.  The
;;; tree ships an example at coppice/config/plugins/example.lisp; copy it there and:
;;
;; (load-plugin "example")
