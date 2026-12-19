;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later

(defsystem "cl-wayland-protocols"
  :description "Generated Lisp metadata for the protocol XML this project uses.
Every symbol here is produced from protocols/ at build time; nothing in this
system is written by hand."
  :license "GPL-3.0-or-later"
  :version "0.0.1"
  :defsystem-depends-on ("cl-wayland-asdf")
  :depends-on ("cl-wayland-core")
  :components
  ((:module "protocols"
    :pathname "../protocols/"
    :components
    ((:module "wayland"
      :components ((:wayland-protocol "wayland")))
     (:module "wayland-protocols"
      :components
      ((:module "stable"
        :components
        ((:module "xdg-shell"
          :components ((:wayland-protocol "xdg-shell")))
         (:module "linux-dmabuf"
          :components ((:wayland-protocol "linux-dmabuf-v1")))
         (:module "presentation-time"
          :components ((:wayland-protocol "presentation-time")))
         (:module "viewporter"
          :components ((:wayland-protocol "viewporter")))
         (:module "tablet"
          :components ((:wayland-protocol "tablet-v2")))))
       (:module "staging"
        :components
        ((:module "ext-data-control"
          :components ((:wayland-protocol "ext-data-control-v1")))
         (:module "cursor-shape"
          :components ((:wayland-protocol "cursor-shape-v1")))
         (:module "fractional-scale"
          :components ((:wayland-protocol "fractional-scale-v1")))
         (:module "ext-session-lock"
          :components ((:wayland-protocol "ext-session-lock-v1")))
         (:module "xdg-activation"
          :components ((:wayland-protocol "xdg-activation-v1")))
         (:module "color-management"
          :components ((:wayland-protocol "color-management-v1")))
         (:module "tearing-control"
          :components ((:wayland-protocol "tearing-control-v1")))
         (:module "linux-drm-syncobj"
          :components ((:wayland-protocol "linux-drm-syncobj-v1")))))
       (:module "unstable"
        :components
        ((:module "xdg-decoration"
          :components ((:wayland-protocol "xdg-decoration-unstable-v1")))
         (:module "primary-selection"
          :components ((:wayland-protocol "primary-selection-unstable-v1")))
         (:module "idle-inhibit"
          :components ((:wayland-protocol "idle-inhibit-unstable-v1")))
         (:module "pointer-constraints"
          :components ((:wayland-protocol "pointer-constraints-unstable-v1")))
         (:module "relative-pointer"
          :components ((:wayland-protocol "relative-pointer-unstable-v1")))
         (:module "pointer-gestures"
          :components ((:wayland-protocol "pointer-gestures-unstable-v1")))
         (:module "text-input"
          :components ((:wayland-protocol "text-input-unstable-v3")))
         (:module "input-method"
          :components ((:wayland-protocol "input-method-unstable-v1")))
         (:module "xdg-output"
          :components ((:wayland-protocol "xdg-output-unstable-v1")))))))
     (:module "wlr-protocols"
      :components
      ((:module "unstable"
        :components
        ((:wayland-protocol "wlr-layer-shell-unstable-v1")
         (:wayland-protocol "wlr-screencopy-unstable-v1")
         (:wayland-protocol "wlr-foreign-toplevel-management-unstable-v1"))))))))
)
