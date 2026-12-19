;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The demo display: a server that speaks enough of the protocol to be
;;;; inspected.
;;;;
;;;; MAKE-DEMO-DISPLAY builds a DISPLAY offering two globals, wl_compositor at
;;;; version 1 and wl_output at version 4.  That is what a client such as
;;;; wayland-info needs in order to connect, enumerate the registry, bind both
;;;; globals and print the output's properties.  Binding wl_output sends the
;;;; whole initial event batch: geometry, mode, scale, name, description and
;;;; done.
;;;;
;;;; The demo carries no visual state.  It offers no wl_shm, so a client cannot
;;;; create a buffer, and no backend consumes or presents a commit, so nothing
;;;; is drawn and no frame callback fires.  The globals, the resources behind
;;;; them and the binding are the server's ordinary ones; the demo only fixes
;;;; what the output reports (1024x768 at 60 Hz, no known physical size) and
;;;; registers the two globals before any client can see the list.

(in-package #:wayland.server)

(defun send-demo-output-events (output)
  "Send the initial events of a dummy 1024x768 output, in libwayland's order.

OUTPUT is the wl_output resource a client just bound, at version 1 to 4.  It is
reported at position 0,0 with no known physical size or subpixel order, under
the make rattoon and the model demo output, with the normal transform and one
1024x768 mode at 60 Hz marked current.

wl_output.done comes last, after every property, because a client that waits for
it must find the output complete.  SEND-EVENT drops an event the resource is too
young for, which covers scale at version 2 and name, description and done at
version 4, so a v1 client is sent geometry and mode alone.

Returns the value of SEND-EVENT for the final done event: T when it was queued,
NIL when OUTPUT was too old for it."
  (wl-output.geometry output
                      0 0                         ; X and Y.
                      0 0                         ; Physical size, unknown.
                      0                           ; Subpixel order, unknown.
                      "rattoon" "demo output"     ; Make and model.
                      0)                          ; Normal transform.
  (wl-output.mode output
                  1                           ; Flags: current.
                  1024 768                    ; Width and height.
                  60000)                      ; Refresh in mHz.
  (wl-output.scale output 1)
  (wl-output.name output "HEADLESS-1")
  (wl-output.description output "rattoon phase-1 demo output")
  (wl-output.done output))

(defun make-demo-display (&key (display-name (uiop:getenv "WAYLAND_DISPLAY"))
                               (runtime-dir (uiop:getenv "XDG_RUNTIME_DIR"))
                               (reactor (make-reactor)))
  "Create a display offering wl_compositor and wl_output, for demos and tools.

The result is a MAKE-DISPLAY display with wl_compositor at version 1 and
wl_output at version 4 registered on it.  Both globals are registered before the
reactor runs, so every client sees the same list in the same order and none sees
a partial one.  A client that binds wl_output is sent the demo's initial events
(see SEND-DEMO-OUTPUT-EVENTS); the compositor creates surfaces and regions but
no buffer can be made, since the display offers no wl_shm.

DISPLAY-NAME is the socket name and defaults to $WAYLAND_DISPLAY.  RUNTIME-DIR
holds the socket and its lock file and defaults to $XDG_RUNTIME_DIR.  REACTOR
serves the socket and defaults to a new reactor, which CLOSE-DISPLAY closes.

Returns the new DISPLAY.  Signals SOCKET-CONDITION when the socket name cannot
be resolved or the socket cannot be bound, and SOCKET-IN-USE when another
process holds the lock."
  (let ((display (make-display :display-name display-name
                               :runtime-dir runtime-dir
                               :reactor reactor)))
    (add-global display
                :interface "wl_compositor"
                :version 1
                :resource-class 'compositor)
    (add-global display
                :interface "wl_output"
                :version 4
                :resource-class 'output
                :bind #'send-demo-output-events)
    display))
