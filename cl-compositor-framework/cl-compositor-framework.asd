;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later

(defsystem "cl-compositor-framework"
  :description "A Lisp framework that does wlroots' job: backends, renderer,
scene graph, seat and focus policy, and the shell protocol state machines."
  :license "GPL-3.0-or-later"
  :version "0.0.1"
  ;; CFFI is for libpixman, the reference renderer (D3); the protocol system for
  ;; the generated interface metadata the surface and shm code uses; nothing here
  ;; touches libwayland, libwlroots, EGL or DRM.
  :depends-on ("cffi" "cl-wayland-core" "cl-wayland-protocols" "cl-wayland-server"
               "cl-wayland-client")
  :serial t
  :components ((:file "src/package")
               (:file "src/dbus")
               (:file "src/render")
               (:file "src/render-pixman")
               (:file "src/render-gles2")
               (:file "src/dmabuf")
               (:file "src/font")
               (:file "src/text")
               (:file "src/scene")
               (:file "src/cursor-shape")
               ;; Cursor pictures out of an X cursor theme: the file format, and resizing
               ;; one picture to the size a session asked for.
               (:file "src/xcursor")
               (:file "src/grab")
               (:file "src/keybindings")
               (:file "src/xkb")
               (:file "src/png")
               (:file "src/drm")
               (:file "src/syncobj")
               (:file "src/session")
               (:file "src/vt")
               (:file "src/headless")
               ;; The input-method bridge: activates a context on a bound input
               ;; method and translates its preedit and commit requests into the
               ;; text-input events the focused application sees.
               (:file "src/input-method")
               ;; Tablet-v2 devices, tools and pads: the headless compositor's
               ;; virtual devices and the libinput event translation that reaches
               ;; them.
               (:file "src/tablet")
               (:file "src/tearing")
               (:file "src/color")
               (:file "src/layer-shell")
               (:file "src/idle")
               (:file "src/logind")
               (:file "src/session-lock")
               (:file "src/idle-inhibit")
               (:file "src/presentation-time")
               (:file "src/libinput")
               (:file "src/switcher")
               (:file "src/nested")))
