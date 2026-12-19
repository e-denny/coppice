;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The WAYLAND.SERVER package: what it imports, what it exports, and how a
;;;; compositor plugs into it.
;;;;
;;;; The server sits on the same layers as the client.  The wire codec comes
;;;; from WAYLAND.WIRE, buffered I/O from WAYLAND.IO, the id namespaces and the
;;;; object table from WAYLAND.OBJECT, the event loop from WAYLAND.REACTOR, the
;;;; syscalls from WAYLAND.FFI, and the interface metadata from
;;;; WAYLAND.PROTOCOL.
;;;;
;;;; The request and event generic functions are generated per protocol and
;;;; arrive from the generated packages (WAYLAND for the core protocol,
;;;; XDG-SHELL for xdg-shell).  Request methods are specialised on resource
;;;; classes here and handle incoming messages; event methods are specialised on
;;;; resources too and send outgoing ones.
;;;;
;;;; The import lists are grouped by the layer or the protocol a name comes
;;;; from, and the export list by the part of the server API its names belong
;;;; to.

(in-package #:cl-user)

(defpackage #:wayland.server
  (:use #:cl)
  (:nicknames #:wl.server)
  (:documentation
   "The server side of the Wayland protocol: the socket, the clients on it,
globals, resources, the id namespaces and the protocol objects a compositor
serves.

This is a protocol implementation and not a binding.  It encodes and decodes
the wire format that WAYLAND.WIRE defines and works from the interface metadata
in WAYLAND.PROTOCOL, so opcodes, argument types and versions come from the
schema rather than from hand-written code (docs/protocol-layer.md §4.3, §5).  A
compositor is built on top of the server by subclassing RESOURCE and
specialising the generated request generic functions:

  (defmethod wl-surface.attach ((surface my-surface) buffer x y) ...)

DISPLAY is the listening socket and the reactor that serves it, CLIENT one peer
on that socket, and RESOURCE the base class of every object a client can name.
The package owns the id namespaces, global registration and bind, wl_display
sync and delete_id, the error that disconnects a client, and the teardown that
releases everything a client held.  It also implements the objects themselves:
wl_registry, wl_compositor, wl_shm, wl_output, wl_seat with pointer, keyboard
and touch, the data device, and xdg-shell at version 1, each with the state
transitions and error replies the protocol requires.")
  (:import-from #:wayland.object
                #:+first-client-id+
                #:+client-id-max+
                #:+first-server-id+
                #:+max-id+
                #:client-id-p
                #:server-id-p
                #:object-table
                #:make-object-table
                #:object-table-ref
                #:object-table-set
                #:object-table-remove
                #:object-table-count
                #:object-table-ids
                #:allocate-client-id
                #:release-client-id
                #:allocate-server-id
                #:release-server-id)
  (:import-from #:wayland.protocol
                #:resolve-interface
                #:wl-interface
                #:interface-name
                #:interface-version
                #:interface-requests
                #:interface-events
                #:message-name
                #:message-opcode
                #:message-args
                #:message-since
                #:message-symbol
                #:arg-name
                #:arg-type
                #:arg-interface
                #:arg-allow-null)
  (:import-from #:wayland.wire
                #:message-buffer
                #:make-message-buffer
                #:buffer-size
                #:buffer-fds
                #:buffer-fd-count
                #:clear-message-buffer
                #:begin-message
                #:end-message
                #:put-int
                #:put-uint
                #:put-fixed
                #:put-string
                #:put-object
                #:put-new-id
                #:put-array
                #:put-fd
                #:reader
                #:read-int
                #:read-uint
                #:read-fixed
                #:read-string
                #:read-object
                #:read-array
                #:read-fd
                #:reader-done-p
                #:reader-remaining
                #:wire-error)
  (:import-from #:wayland.io
                #:flush-buffer
                #:input-buffer
                #:make-input-buffer
                #:reset-input-buffer
                #:pump
                #:truncated-descriptors)
  (:import-from #:wayland.ffi
                #:close-fd
                #:fd-open-p
                #:effective-uid
                #:listen-unix-socket
                #:accept-unix-socket
                #:open-lock-file
                #:io-error
                #:io-error-errno
                #:connection-closed
                #:+eagain+)
  (:import-from #:wayland.reactor
                #:make-reactor
                #:close-reactor
                #:monotonic-now
                #:add-source
                #:remove-source
                #:set-source-interest
                #:add-idle
                #:add-timer
                #:cancel-timer
                #:request-stop
                #:source-fd
                #:source-interest)
  ;; The generated generic functions this package implements the server side of
  ;; (docs/protocol-layer.md §4.3).  A request method is specialised on the
  ;; resource the message arrived for and handles it; an event method is
  ;; specialised on the resource the event goes out on and sends it, so on this
  ;; side a call on an event generic function means "send it" (EVENTS.LISP).
  (:import-from #:wayland
                #:wl-display.sync
                #:wl-display.get-registry
                #:wl-display.error
                #:wl-display.delete-id
                #:wl-registry.bind
                #:wl-registry.global
                #:wl-registry.global-remove
                #:wl-callback.done
                #:wl-compositor.release
                #:wl-output.geometry
                #:wl-output.mode
                #:wl-output.done
                #:wl-output.scale
                #:wl-output.name
                #:wl-output.description
                #:wl-output.release
                #:wl-shm.format
                #:wl-shm.create-pool
                #:wl-shm-pool.create-buffer
                #:wl-shm-pool.destroy
                #:wl-shm-pool.resize
                #:wl-buffer.destroy
                #:wl-buffer.release
                #:wl-compositor.create-surface
                #:wl-compositor.create-region
                #:wl-region.add
                #:wl-region.subtract
                #:wl-region.destroy
                #:wl-surface.attach
                #:wl-surface.damage
                #:wl-surface.frame
                #:wl-surface.set-opaque-region
                #:wl-surface.set-input-region
                #:wl-surface.commit
                #:wl-surface.destroy
                #:wl-surface.set-buffer-transform
                #:wl-surface.set-buffer-scale
                #:wl-surface.damage-buffer
                #:wl-subcompositor.destroy
                #:wl-subcompositor.get-subsurface
                #:wl-subsurface.destroy
                #:wl-subsurface.set-position
                #:wl-subsurface.place-above
                #:wl-subsurface.place-below
                #:wl-subsurface.set-sync
                #:wl-subsurface.set-desync
                #:wl-surface.enter
                #:wl-surface.leave
                ;; wl_seat, wl_pointer, wl_keyboard and wl_touch at version 5.
                #:wl-seat.get-pointer
                #:wl-seat.get-keyboard
                #:wl-seat.get-touch
                #:wl-seat.release
                #:wl-seat.capabilities
                #:wl-seat.name
                #:wl-pointer.set-cursor
                #:wl-pointer.release
                #:wl-pointer.enter
                #:wl-pointer.leave
                #:wl-pointer.motion
                #:wl-pointer.button
                #:wl-pointer.axis
                #:wl-keyboard.release
                #:wl-keyboard.keymap
                #:wl-keyboard.enter
                #:wl-keyboard.leave
                #:wl-keyboard.key
                #:wl-keyboard.modifiers
                #:wl-keyboard.repeat-info
                #:wl-touch.release
                #:wl-touch.down
                #:wl-touch.up
                #:wl-touch.motion
                #:wl-touch.cancel
                ;; The data device: manager, source, device and offer.
                #:wl-data-device-manager.create-data-source
                #:wl-data-device-manager.get-data-device
                #:wl-data-source.offer
                #:wl-data-source.destroy
                #:wl-data-source.set-actions
                #:wl-data-source.target
                #:wl-data-source.send
                #:wl-data-source.cancelled
                #:wl-data-source.dnd-drop-performed
                #:wl-data-source.dnd-finished
                #:wl-data-source.action
                #:wl-data-device.start-drag
                #:wl-data-device.set-selection
                #:wl-data-device.release
                #:wl-data-device.data-offer
                #:wl-data-device.enter
                #:wl-data-device.leave
                #:wl-data-device.motion
                #:wl-data-device.drop
                #:wl-data-device.selection
                #:wl-data-offer.accept
                #:wl-data-offer.receive
                #:wl-data-offer.destroy
                #:wl-data-offer.finish
                #:wl-data-offer.set-actions
                #:wl-data-offer.offer
                #:wl-data-offer.source-actions
                #:wl-data-offer.action
                ;; The opcodes of the events the server sends for the core
                ;; protocol objects.
                #:+wl-display-error+
                #:+wl-display-delete-id+
                #:+wl-registry-global+
                #:+wl-registry-global-remove+
                #:+wl-callback-done+
                #:+wl-output-geometry+
                #:+wl-output-mode+
                #:+wl-output-done+
                #:+wl-output-scale+
                #:+wl-output-name+
                #:+wl-output-description+
                #:+wl-shm-format+
                #:+wl-buffer-release+
                #:+wl-surface-enter+
                #:+wl-surface-error-invalid-transform+
                #:+wl-surface-error-invalid-scale+
                #:+wl-subcompositor-error-bad-surface+
                #:+wl-subcompositor-error-bad-parent+
                #:+wl-subsurface-error-bad-surface+
                #:+wl-surface-leave+
                #:+wl-seat-capabilities+
                #:+wl-seat-name+
                #:+wl-pointer-enter+
                #:+wl-pointer-leave+
                #:+wl-pointer-motion+
                #:+wl-pointer-button+
                #:+wl-pointer-axis+
                #:+wl-pointer-frame+
                #:+wl-pointer-axis-source+
                #:+wl-pointer-axis-stop+
                #:+wl-pointer-axis-discrete+
                #:+wl-keyboard-keymap+
                #:+wl-keyboard-enter+
                #:+wl-keyboard-leave+
                #:+wl-keyboard-key+
                #:+wl-keyboard-modifiers+
                #:+wl-keyboard-repeat-info+
                #:+wl-touch-down+
                #:+wl-touch-up+
                #:+wl-touch-motion+
                #:+wl-touch-cancel+
                ;; The opcodes of the data-device events the server sends.
                #:+wl-data-source-target+
                #:+wl-data-source-send+
                #:+wl-data-source-cancelled+
                #:+wl-data-source-dnd-drop-performed+
                #:+wl-data-source-dnd-finished+
                #:+wl-data-source-action+
                #:+wl-data-device-data-offer+
                #:+wl-data-device-enter+
                #:+wl-data-device-leave+
                #:+wl-data-device-motion+
                #:+wl-data-device-drop+
                #:+wl-data-device-selection+
                #:+wl-data-offer-offer+
                #:+wl-data-offer-source-actions+
                #:+wl-data-offer-action+
                ;; The data-device enums: drag-and-drop actions and the error
                ;; codes of the four objects.
                #:+wl-data-device-manager-dnd-action-none+
                #:+wl-data-device-manager-dnd-action-copy+
                #:+wl-data-device-manager-dnd-action-move+
                #:+wl-data-device-manager-dnd-action-ask+
                #:+wl-data-source-error-invalid-action-mask+
                #:+wl-data-source-error-invalid-source+
                #:+wl-data-device-error-role+
                #:+wl-data-device-error-used-source+
                #:+wl-data-offer-error-invalid-finish+
                #:+wl-data-offer-error-invalid-action-mask+
                #:+wl-data-offer-error-invalid-action+
                #:+wl-data-offer-error-invalid-offer+
                ;; The seat capability, pointer button and axis, and keyboard
                ;; keymap and key-state enums.
                #:+wl-seat-capability-pointer+
                #:+wl-seat-capability-keyboard+
                #:+wl-seat-capability-touch+
                #:+wl-seat-error-missing-capability+
                #:+wl-pointer-error-role+
                #:+wl-pointer-button-state-pressed+
                #:+wl-pointer-button-state-released+
                #:+wl-pointer-axis-vertical-scroll+
                #:+wl-pointer-axis-horizontal-scroll+
                #:+wl-pointer-axis-source-wheel+
                #:+wl-pointer-axis-source-finger+
                #:+wl-pointer-axis-source-continuous+
                #:+wl-keyboard-keymap-format-xkb-v1+
                #:+wl-keyboard-key-state-pressed+
                #:+wl-keyboard-key-state-released+
                #:+wl-keyboard-key-state-repeated+
                ;; The wl_shm and wl_shm_pool error codes.
                #:+wl-shm-error-invalid-format+
                #:+wl-shm-error-invalid-stride+
                #:+wl-shm-error-invalid-fd+
                #:+wl-shm-pool-error-invalid-format+
                #:+wl-shm-pool-error-invalid-stride+)
  ;; xdg-decoration's requests and events, from its own generated package.  The
  ;; manager and decoration objects are in OBJECTS.LISP and the state machine in
  ;; XDG-DECORATION.LISP.
  (:import-from #:xdg-decoration-unstable-v1
                #:zxdg-decoration-manager-v1.destroy
                #:zxdg-decoration-manager-v1.get-toplevel-decoration
                #:zxdg-toplevel-decoration-v1.destroy
                #:zxdg-toplevel-decoration-v1.set-mode
                #:zxdg-toplevel-decoration-v1.unset-mode
                #:+zxdg-toplevel-decoration-v1-configure+
                #:+zxdg-toplevel-decoration-v1-error-unconfigured-buffer+
                #:+zxdg-toplevel-decoration-v1-error-already-constructed+
                #:+zxdg-toplevel-decoration-v1-error-orphaned+
                #:+zxdg-toplevel-decoration-v1-error-invalid-mode+
                #:+zxdg-toplevel-decoration-v1-mode-client-side+
                #:+zxdg-toplevel-decoration-v1-mode-server-side+)
  ;; Primary selection and data-control.  Their objects are in OBJECTS.LISP,
  ;; the state machines in PRIMARY-SELECTION.LISP and DATA-CONTROL.LISP.
  (:import-from #:wp-primary-selection-unstable-v1
                #:zwp-primary-selection-device-manager-v1.destroy
                #:zwp-primary-selection-device-manager-v1.create-source
                #:zwp-primary-selection-device-manager-v1.get-device
                #:zwp-primary-selection-device-v1.set-selection
                #:zwp-primary-selection-device-v1.destroy
                #:zwp-primary-selection-device-v1.data-offer
                #:zwp-primary-selection-device-v1.selection
                #:zwp-primary-selection-offer-v1.receive
                #:zwp-primary-selection-offer-v1.destroy
                #:zwp-primary-selection-offer-v1.offer
                #:zwp-primary-selection-source-v1.offer
                #:zwp-primary-selection-source-v1.destroy
                #:zwp-primary-selection-source-v1.send
                #:zwp-primary-selection-source-v1.cancelled
                #:+zwp-primary-selection-device-v1-data-offer+
                #:+zwp-primary-selection-device-v1-selection+
                #:+zwp-primary-selection-offer-v1-offer+
                #:+zwp-primary-selection-source-v1-send+
                #:+zwp-primary-selection-source-v1-cancelled+)
  (:import-from #:ext-data-control-v1
                #:ext-data-control-manager-v1.destroy
                #:ext-data-control-manager-v1.create-data-source
                #:ext-data-control-manager-v1.get-data-device
                #:ext-data-control-device-v1.set-selection
                #:ext-data-control-device-v1.set-primary-selection
                #:ext-data-control-device-v1.destroy
                #:ext-data-control-device-v1.data-offer
                #:ext-data-control-device-v1.selection
                #:ext-data-control-device-v1.primary-selection
                #:ext-data-control-offer-v1.receive
                #:ext-data-control-offer-v1.destroy
                #:ext-data-control-offer-v1.offer
                #:ext-data-control-source-v1.offer
                #:ext-data-control-source-v1.destroy
                #:ext-data-control-source-v1.send
                #:ext-data-control-source-v1.cancelled
                #:+ext-data-control-device-v1-data-offer+
                #:+ext-data-control-device-v1-selection+
                #:+ext-data-control-device-v1-finished+
                #:+ext-data-control-device-v1-primary-selection+
                #:+ext-data-control-offer-v1-offer+
                #:+ext-data-control-source-v1-send+
                #:+ext-data-control-source-v1-cancelled+
                #:+ext-data-control-device-v1-error-used-source+
                #:+ext-data-control-source-v1-error-invalid-offer+)
  ;; The layer shell.  Its objects are in OBJECTS.LISP and the state machine in
  ;; LAYER-SHELL.LISP; the placement policy belongs to the compositor.
  (:import-from #:wlr-layer-shell-unstable-v1
                #:zwlr-layer-shell-v1.destroy
                #:zwlr-layer-shell-v1.get-layer-surface
                #:zwlr-layer-surface-v1.set-size
                #:zwlr-layer-surface-v1.set-anchor
                #:zwlr-layer-surface-v1.set-exclusive-zone
                #:zwlr-layer-surface-v1.set-margin
                #:zwlr-layer-surface-v1.set-keyboard-interactivity
                #:zwlr-layer-surface-v1.get-popup
                #:zwlr-layer-surface-v1.ack-configure
                #:zwlr-layer-surface-v1.destroy
                #:zwlr-layer-surface-v1.set-layer
                #:zwlr-layer-surface-v1.configure
                #:zwlr-layer-surface-v1.closed
                #:+zwlr-layer-surface-v1-configure+
                #:+zwlr-layer-surface-v1-closed+
                #:+zwlr-layer-shell-v1-error-role+
                #:+zwlr-layer-shell-v1-error-invalid-layer+
                #:+zwlr-layer-shell-v1-error-already-constructed+
                #:+zwlr-layer-surface-v1-error-invalid-surface-state+
                #:+zwlr-layer-surface-v1-error-invalid-size+
                #:+zwlr-layer-surface-v1-error-invalid-anchor+
                #:+zwlr-layer-surface-v1-error-invalid-keyboard-interactivity+
                #:+zwlr-layer-surface-v1-anchor-top+
                #:+zwlr-layer-surface-v1-anchor-bottom+
                #:+zwlr-layer-surface-v1-anchor-left+
                #:+zwlr-layer-surface-v1-anchor-right+)
  ;; Colour management: the manager, image descriptions, output and surface
  ;; handles.  The value type and hooks live in COLOR-MANAGEMENT.LISP.
  (:import-from #:color-management-v1
                #:wp-color-manager-v1.destroy
                #:wp-color-manager-v1.get-output
                #:wp-color-manager-v1.get-surface
                #:wp-color-manager-v1.get-surface-feedback
                #:wp-color-manager-v1.create-icc-creator
                #:wp-color-manager-v1.create-parametric-creator
                #:wp-color-manager-v1.create-windows-scrgb
                #:wp-color-manager-v1.get-image-description
                #:wp-color-manager-v1.create-windows-bt2100
                #:wp-color-manager-v1.supported-intent
                #:wp-color-manager-v1.supported-feature
                #:wp-color-manager-v1.supported-tf-named
                #:wp-color-manager-v1.supported-primaries-named
                #:wp-color-manager-v1.done
                #:+wp-color-manager-v1-supported-intent+
                #:+wp-color-manager-v1-supported-feature+
                #:+wp-color-manager-v1-supported-tf-named+
                #:+wp-color-manager-v1-supported-primaries-named+
                #:+wp-color-manager-v1-done+
                #:+wp-color-manager-v1-render-intent-perceptual+
                #:+wp-color-manager-v1-error-unsupported-feature+
                #:+wp-color-manager-v1-error-surface-exists+
                #:+wp-color-manager-v1-feature-parametric+
                #:+wp-color-manager-v1-feature-set-primaries+
                #:+wp-color-manager-v1-feature-set-tf-power+
                #:+wp-color-manager-v1-feature-set-luminances+
                #:+wp-color-manager-v1-feature-set-mastering-display-primaries+
                #:+wp-color-manager-v1-feature-windows-scrgb+
                #:+wp-color-manager-v1-feature-windows-bt2100+
                #:+wp-color-manager-v1-primaries-srgb+
                #:+wp-color-manager-v1-primaries-pal-m+
                #:+wp-color-manager-v1-primaries-pal+
                #:+wp-color-manager-v1-primaries-ntsc+
                #:+wp-color-manager-v1-primaries-generic-film+
                #:+wp-color-manager-v1-primaries-bt2020+
                #:+wp-color-manager-v1-primaries-cie1931-xyz+
                #:+wp-color-manager-v1-primaries-dci-p3+
                #:+wp-color-manager-v1-primaries-display-p3+
                #:+wp-color-manager-v1-primaries-adobe-rgb+
                #:+wp-color-manager-v1-transfer-function-bt1886+
                #:+wp-color-manager-v1-transfer-function-gamma22+
                #:+wp-color-manager-v1-transfer-function-gamma28+
                #:+wp-color-manager-v1-transfer-function-ext-linear+
                #:+wp-color-manager-v1-transfer-function-st2084-pq+
                #:+wp-color-manager-v1-transfer-function-hlg+
                #:+wp-color-manager-v1-transfer-function-compound-power-2-4+
                #:wp-color-management-output-v1.destroy
                #:wp-color-management-output-v1.get-image-description
                #:wp-color-management-output-v1.image-description-changed
                #:+wp-color-management-output-v1-image-description-changed+
                #:wp-color-management-surface-v1.destroy
                #:wp-color-management-surface-v1.set-image-description
                #:wp-color-management-surface-v1.unset-image-description
                #:+wp-color-management-surface-v1-error-render-intent+
                #:+wp-color-management-surface-v1-error-image-description+
                #:+wp-color-management-surface-v1-error-inert+
                #:wp-color-management-surface-feedback-v1.destroy
                #:wp-color-management-surface-feedback-v1.get-preferred
                #:wp-color-management-surface-feedback-v1.get-preferred-parametric
                #:wp-color-management-surface-feedback-v1.preferred-changed
                #:wp-color-management-surface-feedback-v1.preferred-changed2
                #:+wp-color-management-surface-feedback-v1-preferred-changed+
                #:+wp-color-management-surface-feedback-v1-preferred-changed2+
                #:+wp-color-management-surface-feedback-v1-error-inert+
                #:+wp-color-management-surface-feedback-v1-error-unsupported-feature+
                #:wp-image-description-creator-params-v1.create
                #:wp-image-description-creator-params-v1.set-tf-named
                #:wp-image-description-creator-params-v1.set-tf-power
                #:wp-image-description-creator-params-v1.set-primaries-named
                #:wp-image-description-creator-params-v1.set-primaries
                #:wp-image-description-creator-params-v1.set-luminances
                #:wp-image-description-creator-params-v1.set-mastering-display-primaries
                #:wp-image-description-creator-params-v1.set-mastering-luminance
                #:wp-image-description-creator-params-v1.set-max-cll
                #:wp-image-description-creator-params-v1.set-max-fall
                #:+wp-image-description-creator-params-v1-error-incomplete-set+
                #:+wp-image-description-creator-params-v1-error-already-set+
                #:+wp-image-description-creator-params-v1-error-unsupported-feature+
                #:+wp-image-description-creator-params-v1-error-invalid-tf+
                #:+wp-image-description-creator-params-v1-error-invalid-primaries-named+
                #:+wp-image-description-creator-params-v1-error-invalid-luminance+
                #:wp-image-description-v1.destroy
                #:wp-image-description-v1.get-information
                #:wp-image-description-v1.failed
                #:wp-image-description-v1.ready
                #:wp-image-description-v1.ready2
                #:+wp-image-description-v1-failed+
                #:+wp-image-description-v1-ready+
                #:+wp-image-description-v1-ready2+
                #:+wp-image-description-v1-error-not-ready+
                #:+wp-image-description-v1-error-no-information+
                #:+wp-image-description-v1-cause-low-version+
                #:+wp-image-description-v1-cause-unsupported+
                #:+wp-image-description-v1-cause-operating-system+
                #:+wp-image-description-v1-cause-no-output+
                #:wp-image-description-info-v1.done
                #:wp-image-description-info-v1.primaries
                #:wp-image-description-info-v1.primaries-named
                #:wp-image-description-info-v1.tf-power
                #:wp-image-description-info-v1.tf-named
                #:wp-image-description-info-v1.luminances
                #:wp-image-description-info-v1.target-primaries
                #:wp-image-description-info-v1.target-luminance
                #:wp-image-description-info-v1.target-max-cll
                #:wp-image-description-info-v1.target-max-fall
                #:+wp-image-description-info-v1-done+
                #:+wp-image-description-info-v1-primaries+
                #:+wp-image-description-info-v1-primaries-named+
                #:+wp-image-description-info-v1-tf-power+
                #:+wp-image-description-info-v1-tf-named+
                #:+wp-image-description-info-v1-luminances+
                #:+wp-image-description-info-v1-target-primaries+
                #:+wp-image-description-info-v1-target-luminance+
                #:+wp-image-description-info-v1-target-max-cll+
                #:+wp-image-description-info-v1-target-max-fall+
                #:wp-image-description-reference-v1.destroy)
  ;; Tearing control: one per-surface object and the double-buffered hint.  The
  ;; state machine lives in TEARING-CONTROL.LISP.
  (:import-from #:tearing-control-v1
                #:wp-tearing-control-manager-v1.destroy
                #:wp-tearing-control-manager-v1.get-tearing-control
                #:wp-tearing-control-v1.destroy
                #:wp-tearing-control-v1.set-presentation-hint
                #:+wp-tearing-control-manager-v1-error-tearing-control-exists+
                #:+wp-tearing-control-v1-presentation-hint-vsync+
                #:+wp-tearing-control-v1-presentation-hint-async+)
  ;; Explicit synchronization: the manager, timeline and surface objects.  The
  ;; protocol state machine and backend contract live in SYNC-DRM.LISP.
  (:import-from #:linux-drm-syncobj-v1
                #:wp-linux-drm-syncobj-manager-v1.destroy
                #:wp-linux-drm-syncobj-manager-v1.get-surface
                #:wp-linux-drm-syncobj-manager-v1.import-timeline
                #:wp-linux-drm-syncobj-timeline-v1.destroy
                #:wp-linux-drm-syncobj-surface-v1.destroy
                #:wp-linux-drm-syncobj-surface-v1.set-acquire-point
                #:wp-linux-drm-syncobj-surface-v1.set-release-point
                #:+wp-linux-drm-syncobj-manager-v1-error-surface-exists+
                #:+wp-linux-drm-syncobj-manager-v1-error-invalid-timeline+
                #:+wp-linux-drm-syncobj-surface-v1-error-no-surface+
                #:+wp-linux-drm-syncobj-surface-v1-error-unsupported-buffer+
                #:+wp-linux-drm-syncobj-surface-v1-error-no-buffer+
                #:+wp-linux-drm-syncobj-surface-v1-error-no-acquire-point+
                #:+wp-linux-drm-syncobj-surface-v1-error-no-release-point+
                #:+wp-linux-drm-syncobj-surface-v1-error-conflicting-points+)
  ;; Pointer constraints: lock and confine one pointer to its surface's region.
  ;; The state machine lives in POINTER-CONSTRAINTS.LISP.
  (:import-from #:pointer-constraints-unstable-v1
                #:zwp-pointer-constraints-v1.destroy
                #:zwp-pointer-constraints-v1.lock-pointer
                #:zwp-pointer-constraints-v1.confine-pointer
                #:zwp-locked-pointer-v1.destroy
                #:zwp-locked-pointer-v1.set-cursor-position-hint
                #:zwp-locked-pointer-v1.set-region
                #:zwp-confined-pointer-v1.destroy
                #:zwp-confined-pointer-v1.set-region
                #:+zwp-pointer-constraints-v1-error-already-constrained+
                #:+zwp-pointer-constraints-v1-lifetime-oneshot+
                #:+zwp-pointer-constraints-v1-lifetime-persistent+
                #:+zwp-locked-pointer-v1-locked+
                #:+zwp-locked-pointer-v1-unlocked+
                #:+zwp-confined-pointer-v1-confined+
                #:+zwp-confined-pointer-v1-unconfined+)
  ;; Pointer gestures: the manager, the swipe/pinch/hold objects and their events.
  ;; The state machine lives in POINTER-GESTURES.LISP.
  (:import-from #:pointer-gestures-unstable-v1
                #:zwp-pointer-gestures-v1.get-swipe-gesture
                #:zwp-pointer-gestures-v1.get-pinch-gesture
                #:zwp-pointer-gestures-v1.get-hold-gesture
                #:zwp-pointer-gestures-v1.release
                #:zwp-pointer-gesture-swipe-v1.destroy
                #:zwp-pointer-gesture-swipe-v1.begin
                #:zwp-pointer-gesture-swipe-v1.update
                #:zwp-pointer-gesture-swipe-v1.end
                #:zwp-pointer-gesture-pinch-v1.destroy
                #:zwp-pointer-gesture-pinch-v1.begin
                #:zwp-pointer-gesture-pinch-v1.update
                #:zwp-pointer-gesture-pinch-v1.end
                #:zwp-pointer-gesture-hold-v1.destroy
                #:zwp-pointer-gesture-hold-v1.begin
                #:zwp-pointer-gesture-hold-v1.end
                #:+zwp-pointer-gesture-swipe-v1-begin+
                #:+zwp-pointer-gesture-swipe-v1-update+
                #:+zwp-pointer-gesture-swipe-v1-end+
                #:+zwp-pointer-gesture-pinch-v1-begin+
                #:+zwp-pointer-gesture-pinch-v1-update+
                #:+zwp-pointer-gesture-pinch-v1-end+
                #:+zwp-pointer-gesture-hold-v1-begin+
                #:+zwp-pointer-gesture-hold-v1-end+)
  ;; Text input: zwp_text_input_manager_v3 and one zwp_text_input_v3 per seat.
  ;; The state machine lives in TEXT-INPUT.LISP.
  (:import-from #:text-input-unstable-v3
                #:zwp-text-input-manager-v3.destroy
                #:zwp-text-input-manager-v3.get-text-input
                #:zwp-text-input-v3.destroy
                #:zwp-text-input-v3.enable
                #:zwp-text-input-v3.disable
                #:zwp-text-input-v3.set-surrounding-text
                #:zwp-text-input-v3.set-text-change-cause
                #:zwp-text-input-v3.set-content-type
                #:zwp-text-input-v3.set-cursor-rectangle
                #:zwp-text-input-v3.commit
                #:zwp-text-input-v3.set-available-actions
                #:zwp-text-input-v3.show-input-panel
                #:zwp-text-input-v3.hide-input-panel
                #:zwp-text-input-v3.enter
                #:zwp-text-input-v3.leave
                #:zwp-text-input-v3.preedit-string
                #:zwp-text-input-v3.commit-string
                #:zwp-text-input-v3.delete-surrounding-text
                #:zwp-text-input-v3.done
                #:zwp-text-input-v3.action
                #:zwp-text-input-v3.language
                #:zwp-text-input-v3.preedit-hint
                #:+zwp-text-input-v3-enter+
                #:+zwp-text-input-v3-leave+
                #:+zwp-text-input-v3-preedit-string+
                #:+zwp-text-input-v3-commit-string+
                #:+zwp-text-input-v3-delete-surrounding-text+
                #:+zwp-text-input-v3-done+
                #:+zwp-text-input-v3-action+
                #:+zwp-text-input-v3-language+
                #:+zwp-text-input-v3-preedit-hint+
                #:+zwp-text-input-v3-change-cause-input-method+
                #:+zwp-text-input-v3-change-cause-other+
                #:+zwp-text-input-v3-action-none+
                #:+zwp-text-input-v3-action-submit+
                #:+zwp-text-input-v3-error-invalid-action+)
  ;; Input method: zwp_input_method_v1, its context objects and the input
  ;; panel surfaces.  The state machine lives in INPUT-METHOD.LISP.
  (:import-from #:input-method-unstable-v1
                #:zwp-input-method-v1.activate
                #:zwp-input-method-v1.deactivate
                #:zwp-input-method-context-v1.destroy
                #:zwp-input-method-context-v1.commit-string
                #:zwp-input-method-context-v1.preedit-string
                #:zwp-input-method-context-v1.preedit-styling
                #:zwp-input-method-context-v1.preedit-cursor
                #:zwp-input-method-context-v1.delete-surrounding-text
                #:zwp-input-method-context-v1.cursor-position
                #:zwp-input-method-context-v1.modifiers-map
                #:zwp-input-method-context-v1.keysym
                #:zwp-input-method-context-v1.grab-keyboard
                #:zwp-input-method-context-v1.key
                #:zwp-input-method-context-v1.modifiers
                #:zwp-input-method-context-v1.language
                #:zwp-input-method-context-v1.text-direction
                #:zwp-input-method-context-v1.surrounding-text
                #:zwp-input-method-context-v1.reset
                #:zwp-input-method-context-v1.content-type
                #:zwp-input-method-context-v1.invoke-action
                #:zwp-input-method-context-v1.commit-state
                #:zwp-input-method-context-v1.preferred-language
                #:zwp-input-panel-v1.get-input-panel-surface
                #:zwp-input-panel-surface-v1.set-toplevel
                #:zwp-input-panel-surface-v1.set-overlay-panel
                #:+zwp-input-method-v1-activate+
                #:+zwp-input-method-v1-deactivate+
                #:+zwp-input-method-context-v1-surrounding-text+
                #:+zwp-input-method-context-v1-reset+
                #:+zwp-input-method-context-v1-content-type+
                #:+zwp-input-method-context-v1-invoke-action+
                #:+zwp-input-method-context-v1-commit-state+
                #:+zwp-input-method-context-v1-preferred-language+)
  ;; Relative pointer: deltas for a wl_pointer's client, sharing its focus.  The
  ;; state machine lives in RELATIVE-POINTER.LISP.
  (:import-from #:relative-pointer-unstable-v1
                #:zwp-relative-pointer-manager-v1.destroy
                #:zwp-relative-pointer-manager-v1.get-relative-pointer
                #:zwp-relative-pointer-v1.destroy
                #:zwp-relative-pointer-v1.relative-motion
                #:+zwp-relative-pointer-v1-relative-motion+)
  ;; Idle inhibition.  Its objects are in OBJECTS.LISP and the state machine in
  ;; IDLE-INHIBIT.LISP; the policy that would use it belongs to the compositor.
  (:import-from #:idle-inhibit-unstable-v1
                #:zwp-idle-inhibit-manager-v1.destroy
                #:zwp-idle-inhibit-manager-v1.create-inhibitor
                #:zwp-idle-inhibitor-v1.destroy)
  ;; Presentation timing.  Its objects are in OBJECTS.LISP and the state machine
  ;; in PRESENTATION-TIME.LISP; output identity and refresh are compositor answers.
  (:import-from #:presentation-time
                #:wp-presentation.destroy
                #:wp-presentation.feedback
                #:wp-presentation.clock-id
                #:wp-presentation-feedback.sync-output
                #:wp-presentation-feedback.presented
                #:wp-presentation-feedback.discarded
                #:+wp-presentation-clock-id+
                #:+wp-presentation-feedback-sync-output+
                #:+wp-presentation-feedback-presented+
                #:+wp-presentation-feedback-discarded+)
  ;; Named cursor shapes.  The objects are in OBJECTS.LISP and the state machine
  ;; in CURSOR-SHAPE.LISP; the picture is a compositor answer.
  (:import-from #:cursor-shape-v1
                #:wp-cursor-shape-manager-v1.destroy
                #:wp-cursor-shape-manager-v1.get-pointer
                #:wp-cursor-shape-manager-v1.get-tablet-tool-v2
                #:wp-cursor-shape-device-v1.destroy
                #:wp-cursor-shape-device-v1.set-shape
                #:+wp-cursor-shape-device-v1-error-invalid-shape+)
  ;; xdg-output: logical output rectangles for the output that already exists.
  (:import-from #:xdg-output-unstable-v1
                #:zxdg-output-manager-v1.destroy
                #:zxdg-output-manager-v1.get-xdg-output
                #:zxdg-output-v1.destroy
                #:zxdg-output-v1.logical-position
                #:zxdg-output-v1.logical-size
                #:zxdg-output-v1.done
                #:zxdg-output-v1.name
                #:zxdg-output-v1.description
                #:+zxdg-output-v1-logical-position+
                #:+zxdg-output-v1-logical-size+
                #:+zxdg-output-v1-done+
                #:+zxdg-output-v1-name+
                #:+zxdg-output-v1-description+)
  ;; Fractional scale: one preferred_scale event per surface.
  (:import-from #:fractional-scale-v1
                #:wp-fractional-scale-manager-v1.destroy
                #:wp-fractional-scale-manager-v1.get-fractional-scale
                #:wp-fractional-scale-v1.destroy
                #:wp-fractional-scale-v1.preferred-scale
                #:+wp-fractional-scale-manager-v1-error-fractional-scale-exists+
                #:+wp-fractional-scale-v1-preferred-scale+)
  ;; Crop and scale: source rectangle and destination size on a surface.
  (:import-from #:viewporter
                #:wp-viewporter.destroy
                #:wp-viewporter.get-viewport
                #:wp-viewport.destroy
                #:wp-viewport.set-source
                #:wp-viewport.set-destination
                #:+wp-viewporter-error-viewport-exists+
                #:+wp-viewport-error-bad-value+
                #:+wp-viewport-error-bad-size+
                #:+wp-viewport-error-out-of-buffer+
                #:+wp-viewport-error-no-surface+)
  ;; Screen capture.  The manager and frame state machines are in
  ;; WLR-SCREENCOPY.LISP; the pixels and the output's geometry are compositor
  ;; answers.
  (:import-from #:wlr-screencopy-unstable-v1
                #:zwlr-screencopy-manager-v1.destroy
                #:zwlr-screencopy-manager-v1.capture-output
                #:zwlr-screencopy-manager-v1.capture-output-region
                #:zwlr-screencopy-frame-v1.copy
                #:zwlr-screencopy-frame-v1.copy-with-damage
                #:zwlr-screencopy-frame-v1.destroy
                #:zwlr-screencopy-frame-v1.buffer
                #:zwlr-screencopy-frame-v1.buffer-done
                #:zwlr-screencopy-frame-v1.flags
                #:zwlr-screencopy-frame-v1.ready
                #:zwlr-screencopy-frame-v1.failed
                #:zwlr-screencopy-frame-v1.damage
                #:+zwlr-screencopy-frame-v1-buffer+
                #:+zwlr-screencopy-frame-v1-buffer-done+
                #:+zwlr-screencopy-frame-v1-flags+
                #:+zwlr-screencopy-frame-v1-ready+
                #:+zwlr-screencopy-frame-v1-failed+
                #:+zwlr-screencopy-frame-v1-damage+
                #:+zwlr-screencopy-frame-v1-error-already-used+
                #:+zwlr-screencopy-frame-v1-error-invalid-buffer+)
  ;; Activation: a one-shot token handed between clients.  The state machine is
  ;; XDG-ACTIVATION.LISP; what activating a surface means is a compositor answer.
  (:import-from #:xdg-activation-v1
                #:xdg-activation-v1.destroy
                #:xdg-activation-v1.get-activation-token
                #:xdg-activation-v1.activate
                #:xdg-activation-token-v1.set-serial
                #:xdg-activation-token-v1.set-app-id
                #:xdg-activation-token-v1.set-surface
                #:xdg-activation-token-v1.commit
                #:xdg-activation-token-v1.destroy
                #:xdg-activation-token-v1.done
                #:+xdg-activation-token-v1-done+
                #:+xdg-activation-token-v1-error-already-used+)
  ;; The taskbar's view of the windows.  The objects and property events are in
  ;; FOREIGN-TOPLEVEL.LISP; the window list, the outputs and every request's
  ;; effect are compositor answers.
  (:import-from #:wlr-foreign-toplevel-management-unstable-v1
                #:zwlr-foreign-toplevel-manager-v1.stop
                #:zwlr-foreign-toplevel-manager-v1.toplevel
                #:zwlr-foreign-toplevel-manager-v1.finished
                #:zwlr-foreign-toplevel-handle-v1.title
                #:zwlr-foreign-toplevel-handle-v1.app-id
                #:zwlr-foreign-toplevel-handle-v1.output-enter
                #:zwlr-foreign-toplevel-handle-v1.output-leave
                #:zwlr-foreign-toplevel-handle-v1.state
                #:zwlr-foreign-toplevel-handle-v1.done
                #:zwlr-foreign-toplevel-handle-v1.closed
                #:zwlr-foreign-toplevel-handle-v1.parent
                #:zwlr-foreign-toplevel-handle-v1.set-maximized
                #:zwlr-foreign-toplevel-handle-v1.unset-maximized
                #:zwlr-foreign-toplevel-handle-v1.set-minimized
                #:zwlr-foreign-toplevel-handle-v1.unset-minimized
                #:zwlr-foreign-toplevel-handle-v1.activate
                #:zwlr-foreign-toplevel-handle-v1.close
                #:zwlr-foreign-toplevel-handle-v1.set-rectangle
                #:zwlr-foreign-toplevel-handle-v1.destroy
                #:zwlr-foreign-toplevel-handle-v1.set-fullscreen
                #:zwlr-foreign-toplevel-handle-v1.unset-fullscreen
                #:+zwlr-foreign-toplevel-manager-v1-toplevel+
                #:+zwlr-foreign-toplevel-manager-v1-finished+
                #:+zwlr-foreign-toplevel-handle-v1-title+
                #:+zwlr-foreign-toplevel-handle-v1-app-id+
                #:+zwlr-foreign-toplevel-handle-v1-output-enter+
                #:+zwlr-foreign-toplevel-handle-v1-output-leave+
                #:+zwlr-foreign-toplevel-handle-v1-state+
                #:+zwlr-foreign-toplevel-handle-v1-done+
                #:+zwlr-foreign-toplevel-handle-v1-closed+
                #:+zwlr-foreign-toplevel-handle-v1-parent+
                #:+zwlr-foreign-toplevel-handle-v1-state-maximized+
                #:+zwlr-foreign-toplevel-handle-v1-state-minimized+
                #:+zwlr-foreign-toplevel-handle-v1-state-activated+
                #:+zwlr-foreign-toplevel-handle-v1-state-fullscreen+
                #:+zwlr-foreign-toplevel-handle-v1-error-invalid-rectangle+)
  ;; The session lock.  The objects are in OBJECTS.LISP and the state machine in
  ;; SESSION-LOCK.LISP; what locking hides, draws and focuses is a compositor
  ;; answer.
  (:import-from #:ext-session-lock-v1
                #:ext-session-lock-manager-v1.destroy
                #:ext-session-lock-manager-v1.lock
                #:ext-session-lock-v1.destroy
                #:ext-session-lock-v1.get-lock-surface
                #:ext-session-lock-v1.unlock-and-destroy
                #:ext-session-lock-v1.locked
                #:ext-session-lock-v1.finished
                #:ext-session-lock-surface-v1.ack-configure
                #:ext-session-lock-surface-v1.destroy
                #:ext-session-lock-surface-v1.configure
                #:+ext-session-lock-v1-locked+
                #:+ext-session-lock-v1-finished+
                #:+ext-session-lock-surface-v1-configure+
                #:+ext-session-lock-v1-error-invalid-destroy+
                #:+ext-session-lock-v1-error-invalid-unlock+
                #:+ext-session-lock-v1-error-role+
                #:+ext-session-lock-v1-error-duplicate-output+
                #:+ext-session-lock-v1-error-already-constructed+
                #:+ext-session-lock-surface-v1-error-commit-before-first-ack+
                #:+ext-session-lock-surface-v1-error-null-buffer+
                #:+ext-session-lock-surface-v1-error-dimensions-mismatch+
                #:+ext-session-lock-surface-v1-error-invalid-serial+)
  ;; xdg-shell has its own protocol XML, so its requests live in a generated
  ;; package of their own.  This server implements version 1 of it; see
  ;; XDG-SHELL.LISP for the state machine and the objects.
  (:import-from #:xdg-shell
                #:xdg-wm-base.destroy
                #:xdg-wm-base.get-xdg-surface
                #:xdg-wm-base.create-positioner
                #:xdg-wm-base.pong
                #:xdg-wm-base.ping
                #:xdg-surface.destroy
                #:xdg-surface.get-toplevel
                #:xdg-surface.get-popup
                #:xdg-surface.set-window-geometry
                #:xdg-surface.ack-configure
                #:xdg-surface.configure
                #:xdg-toplevel.destroy
                #:xdg-toplevel.set-parent
                #:xdg-toplevel.set-title
                #:xdg-toplevel.set-app-id
                #:xdg-toplevel.show-window-menu
                #:xdg-toplevel.move
                #:xdg-toplevel.resize
                #:xdg-toplevel.set-max-size
                #:xdg-toplevel.set-min-size
                #:xdg-toplevel.set-maximized
                #:xdg-toplevel.unset-maximized
                #:xdg-toplevel.set-fullscreen
                #:xdg-toplevel.unset-fullscreen
                #:xdg-toplevel.set-minimized
                #:xdg-toplevel.configure
                #:xdg-toplevel.close
                ;; Popups and positioners.  At version 1 a popup gets one
                ;; configure and is never repositioned.
                #:xdg-positioner.destroy
                #:xdg-positioner.set-size
                #:xdg-positioner.set-anchor-rect
                #:xdg-positioner.set-anchor
                #:xdg-positioner.set-gravity
                #:xdg-positioner.set-constraint-adjustment
                #:xdg-positioner.set-offset
                #:xdg-popup.destroy
                #:xdg-popup.grab
                #:xdg-popup.configure
                #:xdg-popup.popup-done
                ;; The opcodes of the xdg-shell events the server sends.
                #:+xdg-wm-base-ping+
                #:+xdg-surface-configure+
                #:+xdg-toplevel-configure+
                #:+xdg-toplevel-close+
                #:+xdg-popup-configure+
                #:+xdg-popup-popup-done+
                ;; The xdg_wm_base.error codes.
                #:+xdg-wm-base-error-role+
                #:+xdg-wm-base-error-defunct-surfaces+
                #:+xdg-wm-base-error-not-the-topmost-popup+
                #:+xdg-wm-base-error-invalid-popup-parent+
                #:+xdg-wm-base-error-invalid-positioner+
                ;; The xdg_surface.error codes.
                #:+xdg-surface-error-not-constructed+
                #:+xdg-surface-error-already-constructed+
                #:+xdg-surface-error-unconfigured-buffer+
                #:+xdg-surface-error-invalid-serial+
                #:+xdg-surface-error-invalid-size+
                #:+xdg-surface-error-defunct-role-object+
                ;; The xdg_toplevel.error codes.
                #:+xdg-toplevel-error-invalid-resize-edge+
                #:+xdg-toplevel-error-invalid-parent+
                #:+xdg-toplevel-error-invalid-size+
                ;; The xdg_popup.error codes.
                #:+xdg-popup-error-invalid-grab+
                ;; The xdg_positioner.error code, and its anchor, gravity and
                ;; constraint-adjustment enums.
                #:+xdg-positioner-error-invalid-input+
                #:+xdg-positioner-anchor-none+
                #:+xdg-positioner-anchor-top+
                #:+xdg-positioner-anchor-bottom+
                #:+xdg-positioner-anchor-left+
                #:+xdg-positioner-anchor-right+
                #:+xdg-positioner-anchor-top-left+
                #:+xdg-positioner-anchor-bottom-left+
                #:+xdg-positioner-anchor-top-right+
                #:+xdg-positioner-anchor-bottom-right+
                #:+xdg-positioner-gravity-none+
                #:+xdg-positioner-gravity-top+
                #:+xdg-positioner-gravity-bottom+
                #:+xdg-positioner-gravity-left+
                #:+xdg-positioner-gravity-right+
                #:+xdg-positioner-gravity-top-left+
                #:+xdg-positioner-gravity-bottom-left+
                #:+xdg-positioner-gravity-top-right+
                #:+xdg-positioner-gravity-bottom-right+
                #:+xdg-positioner-constraint-adjustment-slide-x+
                #:+xdg-positioner-constraint-adjustment-slide-y+
                #:+xdg-positioner-constraint-adjustment-flip-x+
                #:+xdg-positioner-constraint-adjustment-flip-y+
                #:+xdg-positioner-constraint-adjustment-resize-x+
                #:+xdg-positioner-constraint-adjustment-resize-y+
                ;; The xdg_toplevel.state enum.
                #:+xdg-toplevel-state-maximized+
                #:+xdg-toplevel-state-fullscreen+
                #:+xdg-toplevel-state-activated+)
  (:export
   ;; Conditions.  SERVER-ERROR is the root, and every other condition here
   ;; descends from it.
   #:server-error
   #:server-error-detail
   #:socket-condition
   #:socket-condition-path
   #:socket-in-use
   #:socket-in-use-path
   #:wl-protocol-error
   #:wl-protocol-error-client
   #:wl-protocol-error-object-id
   #:wl-protocol-error-code
   #:wl-protocol-error-message
   #:internal-error
   ;; The wl_display.error codes.
   #:+error-invalid-object+
   #:+error-invalid-method+
   #:+error-no-memory+
   #:+error-implementation+
   ;; The id range, shared with the client side through WAYLAND.OBJECT.
   #:+first-client-id+
   #:+client-id-max+
   #:+first-server-id+
   #:+max-id+
   ;; The display: one listening socket, one reactor, the clients connected to
   ;; it, the globals it offers, and the serial counter that every enter, leave,
   ;; button, key, configure and ping takes its serial from.
   #:display
   #:make-display
   #:close-display
   #:run
   #:run-once
   #:display-name
   #:display-socket-path
   #:display-socket-fd
   #:display-lock-fd
   #:display-reactor
   #:display-clients
   #:display-globals
   #:display-closed-p
   #:display-next-serial
   #:display-valid-serial-p
   #:display-recent-serials
   #:display-compositor
   #:flush-all
   ;; A client: its socket and peer credentials, its object table, its input
   ;; and output buffers, and the resources it owns.
   #:client
   #:client-id
   #:client-fd
   #:client-pid
   #:client-uid
   #:client-gid
   #:client-display
   #:client-objects
   #:client-input
   #:client-output
   #:client-registries
   #:client-resources
   #:client-closed-p
   #:client-congested-p
   #:teardown-client
   #:disconnect-client
   #:flush-client
   ;; Resources: the server side of an object a client named, and the new_id
   ;; the request being dispatched is about to claim.
   #:resource
   #:resource-id
   #:resource-client
   #:resource-interface
   #:resource-version
   #:resource-destroyed-p
   #:make-resource
   #:allocate-resource
   #:destroy-resource
   #:pending-new-id
   #:take-new-id
   ;; The core protocol objects: wl_registry, wl_compositor, wl_shm, wl_output,
   ;; and the surfaces, regions and buffers a compositor draws with.
   #:display-resource
   #:registry
   #:callback
   #:compositor
   #:compositor-surface-class
   #:output
   #:output-name
   #:output-description
   #:output-logical-x
   #:output-logical-y
   #:output-logical-width
   #:output-logical-height
   #:output-scale
   #:output-xdg-outputs
   #:surface
   #:surface-pending-buffer
   #:surface-current-buffer
   #:surface-mapped-p
   #:surface-committed-p
   #:surface-buffer-transform
   #:surface-buffer-scale
   #:surface-committed-callbacks
   #:surface-pending-damage
   #:surface-owner
   #:surface-current-x
   #:surface-current-y
   #:surface-frame-callbacks
   #:surface-shell-surface
   #:region
   #:region-rects
   #:region-add-rectangle
   #:region-subtract-rectangle
   #:region-empty-p
   #:region-contains-p
   #:region-rectangles
   #:rectangle-difference
   #:surface-opaque-region
   #:surface-input-region
   #:surface-pending-opaque-region
   #:surface-pending-input-region
   #:surface-buffer-damage
   #:surface-pending-buffer-damage
   #:surface-shell-check-commit
   #:surface-shell-committed
   #:surface-shell-lost
   #:surface-destroyed
   #:surface-idle-inhibitors
   #:surface-idle-inhibited-p
   #:surface-pending-presentation-feedbacks
   #:surface-submitted-presentation-feedbacks
   #:surface-commit-noted
   #:surface-presented-noted
   #:surface-viewport
   #:surface-viewport-source
   #:surface-viewport-destination
   #:surface-viewport-pending-source
   #:surface-viewport-pending-destination
   #:surface-viewport-pending-p
   #:surface-viewport-pending-clear-p
   #:surface-viewport-size
   #:surface-subsurface
   #:subsurface-surface
   #:subsurface-parent
   #:subsurface-position
   #:subsurface-synchronized-p
   #:surface-subsurfaces
   #:surface-subsurfaces-below
   #:surface-subsurfaces-above
   #:surface-commit-cached-p
   #:surface-commit-cached
   #:surface-subsurfaces-commit
   #:surface-subsurface-lost
   #:surface-effectively-synchronized-p
   #:add-subcompositor-global
   #:subcompositor
   #:subsurface
   #:surface-fractional-scale
   #:buffer-pixel-size
   #:surface-committed
   #:surface-damage-since-frame
   #:surface-presented
   #:fire-frame-callbacks
   #:release-surface-buffer
   #:claim-buffer
   #:release-buffer
   #:retain-buffer
   #:unretain-buffer
   #:buffer-usable-p
   #:protocol-error
   #:shm
   #:shm-pool
   #:shm-buffer
   #:shm-buffer-pool
   #:shm-buffer-offset
   #:shm-buffer-width
   #:shm-buffer-height
   #:shm-buffer-stride
   #:shm-buffer-format
   #:shm-buffer-pointer
   #:shm-buffer-writable-pointer
   #:shm-buffer-byte-length
   #:shm-buffer-in-use-p
   #:shm-buffer-released-p
   #:shm-buffer-damage
   #:shm-buffer-damage-generation
   #:shm-buffer-caches
   #:buffer-destroyed
   #:shm-pool-fd
   #:shm-pool-size
   #:shm-pool-mapping
   #:shm-pool-write-mapping
   #:shm-pool-writable-mapping
   #:shm-pool-buffers
   #:release-shm-pool-mapping
   #:release-shm-buffer
   #:claim-shm-buffer
   #:send-shm-formats
   #:shm-format-supported-p
   #:+wl-shm-format-argb8888+
   #:+wl-shm-format-xrgb8888+
   #:+wl-shm-error-invalid-format+
   #:+wl-shm-error-invalid-stride+
   #:+wl-shm-error-invalid-fd+
   #:+wl-shm-pool-error-invalid-format+
   #:+wl-shm-pool-error-invalid-stride+
   #:resource-destroy-function
   ;; xdg-shell at version 1: the objects, their state, and the policy hooks a
   ;; compositor overrides.
   #:xdg-wm-base
   #:xdg-surface
   #:xdg-toplevel
   #:xdg-wm-base-shell-surfaces
   #:xdg-wm-base-pending-pings
   #:xdg-wm-base-ping-count
   #:xdg-wm-base-pong-count
   #:xdg-surface-surface
   #:xdg-surface-wm-base
   #:xdg-surface-role
   #:xdg-surface-role-name
   #:xdg-surface-configured-p
   #:xdg-surface-acknowledged-p
   #:xdg-surface-configure-serial
   #:xdg-surface-pending-serials
   #:xdg-surface-last-acked-serial
   #:xdg-surface-ack-count
   #:xdg-surface-window-geometry
   #:xdg-surface-pending-configure
   #:xdg-surface-configure-queued-p
   #:xdg-surface-mapped-p
   #:request-configure
   #:xdg-surface-live-p
   #:xdg-toplevel-shell-surface
   #:xdg-toplevel-title
   #:xdg-toplevel-app-id
   #:xdg-toplevel-parent
   #:xdg-toplevel-min-width
   #:xdg-toplevel-min-height
   #:xdg-toplevel-max-width
   #:xdg-toplevel-max-height
   #:xdg-toplevel-maximized-p
   #:xdg-toplevel-fullscreen-p
   #:xdg-toplevel-restore-size
   #:xdg-toplevel-activated-p
   #:xdg-toplevel-minimized-p
   #:xdg-toplevel-configure-count
   #:xdg-toplevel-configure-width
   #:xdg-toplevel-configure-height
   #:xdg-toplevel-configure-states
   #:xdg-toplevel-mapped-p
   #:xdg-toplevel-closed-p
   #:xdg-toplevel-popups
   ;; Decorations: the manager, the handle and the preference it negotiates.
   #:zxdg-decoration-manager-v1
   #:zxdg-toplevel-decoration-v1
   #:zxdg-toplevel-decoration-v1-toplevel
   #:xdg-toplevel-decoration
   #:xdg-toplevel-decoration-mode
   #:xdg-toplevel-decoration-mode-in-force
   #:configure-decoration
   #:toplevel-decoration-mode-answer
   #:toplevel-decoration-mode-changed
   ;; Idle inhibition: the manager, the inhibitors, and the question a
   ;; compositor asks of a surface.
   #:zwp-idle-inhibit-manager-v1
   #:zwp-idle-inhibitor-v1
   #:zwp-idle-inhibit-manager-v1-inhibitors
   #:zwp-idle-inhibitor-v1-manager
   #:zwp-idle-inhibitor-v1-surface
   #:zwp-idle-inhibitor-v1-live-p
   #:add-idle-inhibit-manager-global
   ;; Presentation timing: the global, the feedback objects, and the compositor
   ;; questions about which output showed a surface and how fast it refreshes.
   #:wp-presentation
   #:wp-presentation-feedback
   #:wp-presentation-clock-id
   #:wp-presentation-feedback-surface
   #:wp-presentation-feedback-state
   #:add-presentation-global
   #:presentation-sync-outputs
   #:presentation-refresh
   #:presentation-vsync-p
   ;; Named cursor shapes: the manager, the device and the shape enum.
   #:wp-cursor-shape-manager-v1
   #:wp-cursor-shape-device-v1
   #:wp-cursor-shape-manager-v1-devices
   #:wp-cursor-shape-device-v1-manager
   #:wp-cursor-shape-device-v1-pointer
   #:add-cursor-shape-manager-global
   #:+cursor-shape-version+
   ;; Logical outputs, fractional scale and crop-and-scale viewports.
   #:zxdg-output-manager-v1
   #:zxdg-output-v1
   #:zxdg-output-manager-v1-outputs
   #:zxdg-output-v1-manager
   #:zxdg-output-v1-output
   #:add-xdg-output-manager-global
   #:notify-xdg-output-changed
   #:+xdg-output-version+
   #:wp-fractional-scale-manager-v1
   #:wp-fractional-scale-v1
   #:wp-fractional-scale-manager-v1-objects
   #:wp-fractional-scale-v1-manager
   #:wp-fractional-scale-v1-surface
   #:add-fractional-scale-manager-global
   #:notify-fractional-scale-changed
   #:surface-preferred-scale
   #:+fractional-scale-version+
   #:wp-viewporter
   #:wp-viewport
   #:wp-viewporter-viewports
   #:wp-viewport-manager
   #:wp-viewport-surface
   #:add-viewporter-global
   #:surface-viewport-commit
   #:+viewporter-version+
   ;; Screen capture: the manager, the frame, the compositor questions about an
   ;; output's pixels, and the global a compositor offers.
   #:zwlr-screencopy-manager-v1
   #:zwlr-screencopy-frame-v1
   #:zwlr-screencopy-frame-v1-output
   #:zwlr-screencopy-frame-v1-overlay-cursor-p
   #:zwlr-screencopy-frame-v1-region
   #:zwlr-screencopy-frame-v1-scale
   #:zwlr-screencopy-frame-v1-buffer-width
   #:zwlr-screencopy-frame-v1-buffer-height
   #:zwlr-screencopy-frame-v1-state
   #:add-screencopy-manager-global
   #:screencopy-output-geometry
   #:screencopy-frame-octets
   #:+screencopy-version+
   #:+zwlr-screencopy-frame-v1-error-already-used+
   #:+zwlr-screencopy-frame-v1-error-invalid-buffer+
   ;; Activation and the taskbar's view of the windows.
   #:xdg-activation-v1
   #:xdg-activation-token-v1
   #:xdg-activation-token-v1-serial
   #:xdg-activation-token-v1-seat
   #:xdg-activation-token-v1-surface
   #:xdg-activation-token-v1-app-id
   #:xdg-activation-token-v1-committed-p
   #:add-activation-global
   #:activation-requested
   #:+xdg-activation-version+
   #:zwlr-foreign-toplevel-manager-v1
   #:zwlr-foreign-toplevel-handle-v1
   #:zwlr-foreign-toplevel-manager-v1-handles
   #:zwlr-foreign-toplevel-handle-v1-manager
   #:zwlr-foreign-toplevel-handle-v1-toplevel
   #:zwlr-foreign-toplevel-handle-v1-state
   #:zwlr-foreign-toplevel-handle-v1-rectangle
   #:add-foreign-toplevel-manager-global
   #:announce-foreign-toplevel
   #:withdraw-foreign-toplevel
   #:notify-foreign-toplevel-title
   #:notify-foreign-toplevel-app-id
   #:notify-foreign-toplevel-parent
   #:notify-foreign-toplevel-state
   #:foreign-toplevel-outputs
   #:foreign-toplevel-activate-requested
   #:foreign-toplevel-maximize-requested
   #:foreign-toplevel-minimize-requested
   #:xdg-toplevel-foreign-handles
   #:display-foreign-toplevel-managers
   #:display-foreign-toplevel-toplevels
   #:display-activation-tokens
   #:+foreign-toplevel-version+
   ;; The session lock: the manager, the lock, the lock surface, the compositor's
   ;; questions about each, and the global a compositor offers.
   #:ext-session-lock-manager-v1
   #:ext-session-lock-v1
   #:ext-session-lock-surface-v1
   #:ext-session-lock-v1-manager
   #:ext-session-lock-v1-compositor
   #:ext-session-lock-v1-surfaces
   #:ext-session-lock-v1-locked-p
   #:ext-session-lock-v1-finished-p
   #:ext-session-lock-surface-v1-lock
   #:ext-session-lock-surface-v1-surface
   #:ext-session-lock-surface-v1-output
   #:ext-session-lock-surface-v1-configure-serial
   #:ext-session-lock-surface-v1-configure-width
   #:ext-session-lock-surface-v1-configure-height
   #:ext-session-lock-surface-v1-configure-count
   #:ext-session-lock-surface-v1-pending-serials
   #:ext-session-lock-surface-v1-last-acked-serial
   #:ext-session-lock-surface-v1-acknowledged-p
   #:ext-session-lock-surface-v1-acked-width
   #:ext-session-lock-surface-v1-acked-height
   #:ext-session-lock-surface-v1-mapped-p
   #:ext-session-lock-surface-v1-live-p
   #:add-session-lock-manager-global
   #:configure-session-lock-surface
   #:session-lock-requested
   #:session-lock-surface-size
   #:session-lock-surface-committed
   #:session-lock-surface-closed
   #:session-lock-unlocked
   #:display-session-lock
   #:+session-lock-version+
   #:+presentation-version+
   #:+presentation-clock-id+
   ;; Popups and positioners: where a popup goes, and when it is dismissed.
   #:xdg-positioner
   #:xdg-popup
   #:xdg-positioner-size
   #:xdg-positioner-anchor-rect
   #:xdg-positioner-anchor
   #:xdg-positioner-gravity
   #:xdg-positioner-constraint-adjustment
   #:xdg-positioner-offset
   #:xdg-positioner-complete-p
   #:xdg-positioner-rule
   #:xdg-popup-shell-surface
   #:xdg-popup-parent
   #:xdg-popup-layer-parent
   #:popup-parent-surface
   #:xdg-popup-rule
   #:xdg-popup-geometry
   #:xdg-popup-configure-count
   #:xdg-popup-mapped-p
   #:xdg-popup-grabbed-p
   #:xdg-popup-dismissed-p
   #:xdg-popup-toplevel
   #:popup-topmost-p
   #:send-popup-configure
   #:configure-popup
   #:dismiss-popup
   #:dismiss-popup-chain
   #:popup-constraint-box
   #:popup-grab-requested
   #:popup-dismissed
   #:place-popup
   #:constrain-popup
   #:popup-position
   #:anchor-point
   #:gravity-origin
   #:corner-directions
   #:flip-horizontal
   #:flip-vertical
   #:slide-position
   #:span-inside-p
   #:send-configure
   #:ping-xdg-wm-base
   #:close-toplevel
   #:set-toplevel-activated
   #:request-toplevel-size
   #:toplevel-wanted-size
   #:initial-toplevel-size
   #:toplevel-fullscreen-requested
   #:toplevel-fullscreen-ended
   #:set-toplevel-fullscreen
   #:unset-toplevel-fullscreen
   #:toplevel-maximize-requested
   #:toplevel-maximize-ended
   #:set-toplevel-maximized
   #:unset-toplevel-maximized
   #:toplevel-minimize-requested
   #:set-toplevel-minimized
   #:clear-toplevel-minimized
   #:toplevel-state-array
   #:toplevel-move-requested
   #:toplevel-resize-requested
   #:grab-request-acceptable-p
   #:valid-serial-p
   #:+xdg-toplevel-state-activated+
   ;; Seats and input at version 4: the seat, its pointer, keyboard and touch,
   ;; and the focus state that routes events to one surface.
   #:+seat-version+
   #:seat
   #:make-seat
   #:add-seat-global
   #:seat-name
   #:seat-capabilities
   #:set-seat-capabilities
   #:seat-capabilities-changed
   #:seat-keymap
   #:set-seat-keymap
   #:seat-repeat-rate
   #:seat-repeat-delay
   #:seat-bindings
   #:seat-keyboard-focus
   #:seat-pointer-focus
   #:seat-pointer-x
   #:seat-pointer-y
   #:seat-pressed-buttons
   #:seat-pressed-keys
   #:seat-mods-depressed
   #:seat-mods-latched
   #:seat-mods-locked
   #:seat-group
   #:seat-resource
   #:seat-resource-seat
   #:seat-resource-pointers
   #:seat-resource-keyboards
   #:seat-resource-touches
   #:pointer
   #:pointer-seat
   #:pointer-surface
   #:pointer-cursor-surface
   #:pointer-cursor-hotspot-x
   #:pointer-cursor-hotspot-y
   #:pointer-cursor-serial
   #:pointer-enter-serial
   #:pointer-cursor-shape
   #:pointer-cursor-shape-devices
   #:pointer-cursor-shape-changed
   #:keyboard
   #:keyboard-seat
   #:keyboard-surface
   #:touch
   #:touch-seat
   #:touch-surface
   #:seat-focus-changed
   #:seat-cursor-changed
   #:set-keyboard-focus
   #:set-pointer-focus
   #:send-key-event
   #:send-pointer-motion
   #:send-pointer-button
   #:send-pointer-axis
   #:send-keymap
   #:keymap-memfd
   #:seat-time
   ;; The wl_seat and input enums a compositor or a backend needs.
   #:+wl-seat-capability-pointer+
   #:+wl-seat-capability-keyboard+
   #:+wl-seat-capability-touch+
   #:+wl-seat-error-missing-capability+
   #:+wl-pointer-button-state-pressed+
   #:+wl-pointer-button-state-released+
   #:+wl-pointer-axis-vertical-scroll+
   #:+wl-pointer-axis-horizontal-scroll+
   #:+wl-pointer-axis-source-wheel+
   #:+wl-pointer-axis-source-finger+
   #:+wl-pointer-axis-source-continuous+
   #:+wl-keyboard-keymap-format-xkb-v1+
   #:+wl-keyboard-key-state-pressed+
   #:+wl-keyboard-key-state-released+
   ;; The data device: clipboard and drag-and-drop, with the source, offer and
   ;; drag state a compositor drives in both directions.
   #:+data-device-manager-version+
   #:data-device-manager
   #:data-device
   #:data-source
   #:data-offer
   #:data-drag
   #:add-data-device-manager-global
   #:data-source-mime-types
   #:data-source-actions
   #:data-source-used-p
   #:data-source-seat
   #:data-source-purpose
   #:data-offer-mime-types
   #:data-offer-source
   #:data-offer-device
   #:data-offer-drag-p
   #:data-offer-accepted-mime
   #:data-offer-accepted-p
   #:data-offer-source-actions
   #:data-offer-actions
   #:data-offer-preferred-action
   #:data-offer-finished-p
   #:data-device-seat
   #:seat-selection
   #:seat-data-devices
   #:seat-drag
   #:data-drag-seat
   #:data-drag-source
   #:data-drag-device
   #:data-drag-target
   #:data-drag-offer
   #:data-device-drag-started
   #:data-device-drag-ended
   #:data-drag-active-p
   #:update-data-drag
   #:finish-data-drag
   #:cancel-data-drag
   #:set-seat-selection
   #:send-selection-to
   #:+wl-data-device-manager-dnd-action-none+
   #:+wl-data-device-manager-dnd-action-copy+
   #:+wl-data-device-manager-dnd-action-move+
   #:+wl-data-device-manager-dnd-action-ask+
   #:+wl-data-source-error-invalid-action-mask+
   #:+wl-data-source-error-invalid-source+
   #:+wl-data-device-error-role+
   #:+wl-data-device-error-used-source+
   #:+wl-data-offer-error-invalid-finish+
   #:+wl-data-offer-error-invalid-action-mask+
   #:+wl-data-offer-error-invalid-action+
   #:+wl-data-offer-error-invalid-offer+
   ;; Primary selection: X11's middle-click clipboard, focus-gated.
   #:+primary-selection-manager-version+
   #:primary-selection-device-manager
   #:primary-selection-device
   #:primary-selection-source
   #:primary-selection-offer
   #:add-primary-selection-manager-global
   #:seat-primary-selection
   #:seat-primary-selection-devices
   #:primary-selection-device-seat
   #:primary-selection-device-offer
   #:primary-selection-source-mime-types
   #:primary-selection-source-seat
   #:primary-selection-offer-mime-types
   #:primary-selection-offer-source
   #:primary-selection-offer-device
   #:set-seat-primary-selection
   #:send-primary-selection-to
   #:primary-selection-focus-changed
   ;; Data-control: a clipboard manager's view of both selections.
   #:+data-control-manager-version+
   #:ext-data-control-manager
   #:ext-data-control-device
   #:ext-data-control-source
   #:ext-data-control-offer
   #:add-data-control-manager-global
   #:seat-data-control-devices
   #:seat-selection-change-hooks
   #:note-selection-change
   #:note-data-control-device
   #:notify-data-control-selection-change
   #:ext-data-control-device-seat
   #:ext-data-control-source-mime-types
   #:ext-data-control-source-used-p
   #:ext-data-control-source-seat
   #:ext-data-control-source-purpose
   #:ext-data-control-offer-mime-types
   #:ext-data-control-offer-source
   #:ext-data-control-offer-device
   #:selection-source-mime-types
   #:selection-source-send
   #:selection-source-cancelled
   #:selection-source-target
   ;; The layer shell: a surface that is a panel or a wallpaper rather than a
   ;; window, and the hooks a compositor places it through.
   #:zwlr-layer-shell-v1
   #:zwlr-layer-surface-v1
   #:zwlr-layer-shell-v1-surfaces
   #:zwlr-layer-surface-v1-manager
   #:zwlr-layer-surface-v1-surface
   #:zwlr-layer-surface-v1-output
   #:zwlr-layer-surface-v1-namespace
   #:zwlr-layer-surface-v1-state
   #:zwlr-layer-surface-v1-pending
   #:zwlr-layer-surface-v1-configured-p
   #:zwlr-layer-surface-v1-acknowledged-p
   #:zwlr-layer-surface-v1-configure-serial
   #:zwlr-layer-surface-v1-pending-serials
   #:zwlr-layer-surface-v1-last-acked-serial
   #:zwlr-layer-surface-v1-ack-count
   #:zwlr-layer-surface-v1-configure-width
   #:zwlr-layer-surface-v1-configure-height
   #:zwlr-layer-surface-v1-configure-count
   #:zwlr-layer-surface-v1-mapped-p
   #:zwlr-layer-surface-v1-closed-p
   #:zwlr-layer-surface-v1-live-p
   #:layer-surface-state
   #:make-layer-surface-state
   #:layer-surface-state-layer
   #:layer-surface-state-width
   #:layer-surface-state-height
   #:layer-surface-state-anchor
   #:layer-surface-state-exclusive-zone
   #:layer-surface-state-margin-top
   #:layer-surface-state-margin-right
   #:layer-surface-state-margin-bottom
   #:layer-surface-state-margin-left
   #:layer-surface-state-keyboard-interactivity
   #:layer-surface-layer
   #:layer-surface-anchor
   #:layer-surface-size
   #:layer-surface-exclusive-zone
   #:layer-surface-margins
   #:layer-surface-keyboard-interactivity
   #:layer-surface-output
   #:add-layer-shell-global
   #:configure-layer-surface
   #:close-layer-surface
   #:layer-surface-committed
   #:layer-surface-closed
   #:+layer-shell-version+
   ;; Colour management: the value type, the protocol objects and the hooks a
   ;; compositor answers.
   #:color-description
   #:make-color-description
   #:color-description-p
   #:color-description-identity
   #:color-description-kind
   #:color-description-primaries
   #:color-description-primaries-name
   #:color-description-transfer-name
   #:color-description-transfer-power
   #:color-description-min-lum
   #:color-description-max-lum
   #:color-description-reference-lum
   #:color-description-target-primaries
   #:color-description-target-min-lum
   #:color-description-target-max-lum
   #:color-description-max-cll
   #:color-description-max-fall
   #:color-description-equal-p
   #:color-description-srgb
   #:color-description-windows-scrgb
   #:color-description-windows-bt2100
   #:+color-management-version+
   #:wp-color-manager-v1
   #:wp-color-management-output-v1
   #:wp-color-management-surface-v1
   #:wp-color-management-surface-feedback-v1
   #:wp-image-description-v1
   #:wp-image-description-creator-params-v1
   #:wp-image-description-info-v1
   #:wp-image-description-reference-v1
   #:wp-color-management-output-v1-key
   #:wp-color-management-output-v1-output
   #:wp-color-management-surface-v1-surface
   #:wp-color-management-surface-feedback-v1-surface
   #:wp-image-description-v1-record
   #:wp-image-description-v1-ready-p
   #:wp-image-description-v1-failed-p
   #:wp-image-description-v1-allow-information-p
   #:surface-color-surface
   #:surface-color-feedbacks
   #:surface-image-description
   #:surface-render-intent
   #:surface-pending-image-description
   #:surface-pending-image-description-p
   #:surface-pending-render-intent
   #:add-color-management-global
   #:supported-color-features
   #:color-output-key
   #:color-output-description
   #:color-output-live-p
   #:surface-preferred-image-description
   #:surface-color-output-key
   #:surface-color-commit
   #:notify-color-output-changed
   #:notify-surface-color-preference-changed
   #:forget-surface-color-management
   ;; Tearing control: the manager, its objects, and the surface hint a
   ;; compositor reads at presentation time.
   #:wp-tearing-control-manager-v1
   #:wp-tearing-control-v1
   #:wp-tearing-control-manager-v1-objects
   #:wp-tearing-control-v1-manager
   #:wp-tearing-control-v1-surface
   #:surface-tearing-control
   #:surface-presentation-hint
   #:surface-pending-presentation-hint
   #:surface-presentation-hint-pending-p
   #:add-tearing-control-manager-global
   #:surface-tearing-commit
   #:forget-surface-tearing-control
   #:+tearing-control-version+
   ;; Explicit synchronization: the protocol objects, the timeline backend
   ;; contract, the surface hooks and the frame-time wait/release calls.
   #:wp-linux-drm-syncobj-manager-v1
   #:wp-linux-drm-syncobj-timeline-v1
   #:wp-linux-drm-syncobj-surface-v1
   #:wp-linux-drm-syncobj-manager-v1-backend
   #:wp-linux-drm-syncobj-timeline-v1-timeline
   #:wp-linux-drm-syncobj-surface-v1-surface
   #:surface-syncobj-surface
   #:surface-pending-sync-acquire
   #:surface-pending-sync-release
   #:surface-sync-acquire-point
   #:surface-sync-release-point
   #:syncobj-point
   #:syncobj-point-timeline
   #:syncobj-point-point
   #:syncobj-point-waited-p
   #:syncobj-point-signaled-p
   #:syncobj-timeline
   #:syncobj-timeline-backend
   #:syncobj-timeline-handle
   #:syncobj-timeline-references
   #:syncobj-import-timeline
   #:syncobj-destroy-timeline
   #:syncobj-wait-timeline
   #:syncobj-signal-timeline
   #:syncobj-timeline-handles-identical-p
   #:syncobj-buffer-supported-p
   #:add-syncobj-manager-global
   #:surface-sync-check-commit
   #:surface-sync-commit
   #:surface-sync-buffer-released
   #:surface-sync-release-pending-p
   #:ensure-surface-sync-acquire
   #:forget-surface-syncobj
   #:+drm-syncobj-version+
   #:+syncobj-wait-timeout-ms+
   ;; Pointer constraints: the manager, the lock and confine objects, the
   ;; surface state they share, and the region questions the pointer path asks.
   #:zwp-pointer-constraints-v1
   #:zwp-locked-pointer-v1
   #:zwp-confined-pointer-v1
   #:zwp-pointer-constraints-v1-constraints
   #:pointer-constraint-manager
   #:pointer-constraint-surface
   #:pointer-constraint-pointer
   #:pointer-constraint-seat
   #:pointer-constraint-lifetime
   #:pointer-constraint-active-p
   #:pointer-constraint-spent-p
   #:pointer-constraint-region
   #:pointer-constraint-pending-region
   #:pointer-constraint-pending-region-p
   #:zwp-locked-pointer-v1-cursor-position-hint
   #:zwp-locked-pointer-v1-pending-cursor-position-hint
   #:zwp-locked-pointer-v1-cursor-position-hint-pending-p
   #:surface-pointer-constraints
   #:pointer-constraints
   #:add-pointer-constraints-global
   #:pointer-constraint-kind
   #:pointer-constraint-effective-region
   #:pointer-constraint-contains-p
   #:pointer-constraint-clamp-point
   #:active-pointer-constraint
   #:update-pointer-constraints
   #:surface-pointer-constraint-commit
   #:forget-surface-pointer-constraints
   #:forget-pointer-pointer-constraints
   #:+pointer-constraints-version+
   ;; Relative pointer: the manager, its objects, and the motion seam.
   #:zwp-relative-pointer-manager-v1
   #:zwp-relative-pointer-v1
   #:zwp-relative-pointer-manager-v1-objects
   #:zwp-relative-pointer-v1-manager
   #:zwp-relative-pointer-v1-pointer
   #:pointer-relative-pointers
   #:add-relative-pointer-manager-global
   #:send-relative-motion
   #:relative-pointer-time
   #:forget-pointer-relative-pointers
   #:+relative-pointer-version+
   ;; Pointer gestures: the manager, the swipe/pinch/hold objects and the seat's
   ;; gesture events.
   #:zwp-pointer-gestures-v1
   #:pointer-gesture
   #:zwp-pointer-gesture-swipe-v1
   #:zwp-pointer-gesture-pinch-v1
   #:zwp-pointer-gesture-hold-v1
   #:zwp-pointer-gestures-v1-objects
   #:pointer-gesture-manager
   #:pointer-gesture-pointer
   #:pointer-gesture-begin-serial
   #:pointer-gestures
   #:add-pointer-gestures-global
   #:send-pointer-gesture-begin
   #:send-pointer-gesture-update
   #:send-pointer-gesture-end
   #:pointer-gesture-focus-changed
   #:forget-pointer-pointer-gestures
   #:+pointer-gestures-version+
   ;; Text input: the manager, the per-seat object, its double-buffered state and
   ;; the events a compositor's input-method bridge sends.
   #:zwp-text-input-manager-v3
   #:zwp-text-input-v3
   #:zwp-text-input-manager-v3-objects
   #:text-input-manager
   #:text-input-seat
   #:text-input-surface
   #:text-input-commit-count
   #:text-input-pending-enabled-p
   #:text-input-pending-enable-request-p
   #:text-input-pending-surrounding-text
   #:text-input-pending-surrounding-cursor
   #:text-input-pending-surrounding-anchor
   #:text-input-pending-change-cause
   #:text-input-pending-content-hint
   #:text-input-pending-content-purpose
   #:text-input-pending-cursor-rect
   #:text-input-pending-available-actions
   #:text-input-current-enabled-p
   #:text-input-current-surrounding-text
   #:text-input-current-surrounding-cursor
   #:text-input-current-surrounding-anchor
   #:text-input-current-change-cause
   #:text-input-current-content-hint
   #:text-input-current-content-purpose
   #:text-input-current-available-actions
   #:text-input-committed-cursor-rect
   #:text-input-applied-cursor-rect
   #:text-input-panel-shown-p
   #:seat-text-inputs
   #:surface-text-inputs
   #:add-text-input-manager-global
   #:text-input-focus-changed
   #:text-input-surface-committed
   #:text-input-cursor-rectangle
   #:text-input-focused-enabled
   #:send-text-input-preedit-string
   #:send-text-input-commit-string
   #:send-text-input-delete-surrounding-text
   #:send-text-input-done
   #:send-text-input-action
   #:send-text-input-language
   #:send-text-input-preedit-hint
   #:text-input-committed
   #:text-input-focus-noted
   #:text-input-gone
   #:text-input-panel-requested
   #:+text-input-version+
   #:+zwp-text-input-v3-change-cause-input-method+
   #:+zwp-text-input-v3-change-cause-other+
   #:+zwp-text-input-v3-action-none+
   #:+zwp-text-input-v3-action-submit+
   #:+zwp-text-input-v3-error-invalid-action+
   ;; Input method: the global, its contexts, the bridge hooks and the panel
   ;; objects.
   #:zwp-input-method-v1
   #:zwp-input-method-context-v1
   #:zwp-input-panel-v1
   #:zwp-input-panel-surface-v1
   #:zwp-input-method-v1-contexts
   #:input-method-context-im
   #:input-method-context-text-input
   #:input-method-context-active-p
   #:input-method-context-serial
   #:input-method-context-pending-delete
   #:input-method-context-pending-cursor
   #:input-method-context-preedit-stylings
   #:input-method-context-preedit-cursor
   #:input-method-context-keyboard
   #:input-panel-surface-panel
   #:input-panel-surface-surface
   #:input-panel-surface-role
   #:input-panel-surface-output
   #:input-panel-surface-position
   #:display-input-methods
   #:add-input-method-global
   #:input-methods-on-display
   #:send-input-method-activate
   #:send-input-method-deactivate
   #:send-input-method-context-surrounding-text
   #:send-input-method-context-reset
   #:send-input-method-context-content-type
   #:send-input-method-context-invoke-action
   #:send-input-method-context-commit-state
   #:send-input-method-context-preferred-language
   #:input-method-commit-string
   #:input-method-preedit-string
   #:input-method-preedit-styling
   #:input-method-preedit-cursor
   #:input-method-delete-surrounding-text
   #:input-method-cursor-position
   #:input-method-modifiers-map
   #:input-method-keysym
   #:input-method-grab-keyboard
   #:input-method-key
   #:input-method-modifiers
   #:input-method-language
   #:input-method-text-direction
   #:input-method-context-destroyed
   #:add-input-panel-global
   #:input-panel-surface-toplevel
   #:input-panel-surface-overlay
   #:+input-method-version+
   ;; Globals: what the compositor offers, and the bind that hands it out.
   #:global
   #:global-name
   #:global-interface
   #:global-version
   #:global-resource-class
   #:global-data
   #:add-global
   #:remove-global
   #:find-global
   ;; Sending events: the one entry point a compositor needs.
   #:send-event
   ;; Limits and policy knobs: the per-client output buffer high-water mark
   ;; above which a client counts as congested, and logging.
   #:+output-high-water-mark+
   #:*log-level*
   #:*log-stream*
   #:log-message
   ;; A ready-made display with wl_compositor and wl_output, enough for
   ;; wayland-info to talk to.
   #:make-demo-display))
