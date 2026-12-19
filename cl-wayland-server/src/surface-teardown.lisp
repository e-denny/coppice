;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; What a surface tells the objects that refer to it when the surface dies.
;;;;
;;;; A role is told through SURFACE-SHELL-LOST, but an idle inhibitor and a
;;;; presentation feedback are not roles: they are separate client objects that
;;;; merely name the surface.  Their ids outlive it and must remain destroyable,
;;;; so they are not destroyed here; they are told to let go.
;;;;
;;;; This file exists so that one method on SURFACE-DESTROYED can call every
;;;; module's teardown function.  Each module could not define its own method on
;;;; the surface class -- CLOS would keep only the last one -- and calling the
;;;; functions from SURFACE.LISP would leave that file knowing about protocols
;;;; compiled after it.  The aggregator is compiled after the modules instead.

(in-package #:wayland.server)

(defmethod surface-destroyed ((surface surface))
  "Let every object that refers to SURFACE stop pointing at it.

The role has already been told it lost the surface, and the surface's buffers have
not been released yet.  Idle inhibitors become inert but keep their ids;
presentation feedback is answered discarded, because the commit it named can never
be presented.  Returns NIL."
  (forget-surface-idle-inhibitors surface)
  (forget-surface-presentation-feedbacks surface)
  (forget-surface-fractional-scale surface)
  (forget-surface-color-management surface)
  (forget-surface-tearing-control surface)
  (forget-surface-pointer-constraints surface)
  (forget-surface-syncobj surface)
  (forget-surface-viewport surface)
  ;; A sub-surface is a role, but one whose wl_subsurface object may outlive the
  ;; surface: it is made inert rather than destroyed.  A surface that was a parent
  ;; detaches its children and unmaps them, as the protocol says.
  (forget-surface-subsurface surface)
  (forget-surface-subsurfaces surface)
  nil)
