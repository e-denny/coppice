;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later

(in-package #:cl-user)

(defpackage #:coppice.config
  (:use #:cl)
  (:export #:read-config-file #:proper-list-p)
  (:documentation
   "The package configuration forms are read into.

Configuration is data, not code: the reader interns every symbol here, and a form
such as (bind ... (quit)) is inspected and executed by COPPICE rather than evaluated
by the Lisp reader.  Keeping the symbols in their own package is what makes that
possible without polluting the compositor's namespace."))

(defpackage #:coppice
  (:use #:cl)
  (:local-nicknames (#:scene #:cf.scene)
                    (#:srv #:wayland.server)
                    (#:reactor #:wayland.reactor)
                    (#:input #:cf.input)
                    (#:font #:cf.font)
                    (#:text #:cf.text)
                    (#:nested #:cf.backend.nested)
                    (#:vt #:cf.backend.vt)
                    (#:seat #:cf.session)
                    (#:drm #:cf.backend.drm)
                    (#:gles2 #:cf.render.gles2)
                    (#:config #:coppice.config)
                    (#:ffi #:wayland.ffi))
  (:documentation
   "The compositor: outputs, workspaces, layouts and the commands that change them.

The exported functions are the control surface.  A REPL attached to the running image
calls them directly, and the eval channel reaches the same functions from a script or
a bar, so there is no second command protocol (docs/config-and-control.md).  Queries
default to *COMPOSITOR*, the running session, and commands take the session as their
last optional argument so a test can drive a session it made itself.

COPPICE-COMPOSITOR extends CF:HEADLESS-COMPOSITOR with placement policy.
COPPICE-OUTPUT owns a vector of WORKSPACE objects, each with a LAYOUT; a window that
maps joins the current workspace of the focused output.  A SESSION pairs a compositor
with the backend it draws through -- headless, nested inside another compositor, or
on a VT -- and START/STOP own the lifetime of both.")
  (:export
   ;; the session
   #:*compositor*
   #:*session*
   #:session
   #:session-mode
   #:session-compositor
   #:session-nested
   #:session-vt-output
   #:session-seat
   #:session-input
   #:start
   #:run
   #:advance
   #:stop
   #:main
   #:coppice-compositor
   #:make-coppice
   #:initialize-coppice
   ;; remembered state
   #:compositor-state-file
   #:compositor-state
   #:save-state
   #:restore-state
   #:default-state-file
   #:make-state
   #:read-state
   #:write-state
   #:state-output-workspace
   #:+state-version+
   ;; configuration
   #:config
   #:config-path
   #:config-default-layout
   #:config-workspace-layouts
   #:config-regions
   #:config-region-tree
   #:config-outputs
   #:config-output
   #:config-output-region
   #:config-group-layouts
   #:config-rules
   #:config-layer-rules
   #:config-decoration
   #:config-idle
   #:make-decoration-from-config
   #:config-bindings
   #:config-binding
   #:config-binding-key
   #:config-binding-function
   #:config-binding-modifiers
   #:config-binding-description
   #:config-section-count
   #:config-error
   #:config-error-file
   #:config-error-line
   #:config-error-form
   #:config-error-expected
   #:config-error-got
   #:config-error-hint
   #:config-error-detail
   #:compositor-config
   #:compositor-config-bindings
   #:compositor-rules
   #:compositor-layer-rules
   #:layer-rule-layer
   #:sync-usable-area
   #:output-usable-area
   #:output-headless
   #:compositor-decoration
   #:sync-decorations
   #:window-frame
   #:frame-workspace
   #:tab-at
   #:select-tab
   #:compositor-cursor-shape
   #:set-cursor-shape
   #:cursor-image
   #:cursor-shape-for-edges
   #:default-config-file
   #:parse-config
   #:check-config
   #:report-config-check
   #:apply-config
   #:current-config
   #:config-schema
   ;; outputs, regions and workspaces
   #:coppice-output
   #:make-coppice-output
   #:compositor-outputs
   #:focused-output
   #:add-output
   #:remove-output
   #:output-name
   #:output-named
   #:output-x
   #:output-y
   #:output-width
   #:output-height
   #:output-regions
   #:output-primary-region
   #:output-workspaces
   #:output-current-workspace
   #:current-region
   #:region-named
   #:screens
   #:surface-app-id
   #:surface-title
   #:matching-rule
   #:decoration-for-window
   #:split-region
   #:resize-column
   #:adjust-master-ratio
   #:consume-frame
   #:expel-frame
   #:end-grab
   #:move-floating
   #:resize-floating
   #:overview-show
   #:overview-hide
   #:overview-toggle
   #:overview-next
   #:overview-previous
   #:overview-next-tile
   #:overview-previous-tile
   #:overview-choose
   #:compositor-overview
   ;; the lock client: the program that holds the session, and starting it
   #:lock-now
   #:supervise-lock-client
   #:release-sleep-hold
   #:launch-lock-client
   #:lock-client-environment
   #:lock-client-alive-p
   #:lock-client-exit-code
   #:compositor-lock-command
   #:compositor-lock-launcher
   #:compositor-lock-process
   #:compositor-lock-process-locked-p
   ;; logind: the session manager's sleep and lock signals
   #:start-logind-monitor
   #:poll-logind-monitor
   #:stop-logind-monitor
   #:compositor-logind-monitor
   #:overview-view
   #:overview-view-layout
   #:overview-view-index
   #:overview-view-selected
   #:overview-layout
   #:overview-grid
   #:overview-tile-rects
   #:overview-fit
   #:workspace
   #:make-workspace
   #:workspace-name
   #:workspace-layout
   #:workspace-windows
   #:workspace-shown-windows
   #:workspace-tiled-frames
   #:workspace-floating-frames
   #:window-preferred-size
   #:workspace-focused
   #:workspace-frames
   #:workspace-target-frame
   #:workspace-region
   #:workspace-frame-of
   #:workspace-effective-layout
   #:workspace-insert-frame
   #:workspace-split-frame
   #:workspace-rotate-frame
   #:workspace-tab-count
   #:workspace-frame-rects
   #:workspace-visible-clients
   #:workspace-layout-state
   #:workspace-layout-setting
   #:workspace-add-window
   #:workspace-remove-window
   #:workspace-focus-window
   #:workspace-focus-frame
   #:switch-workspace
   #:switch-group-by
   #:apply-layout
   #:prune-workspaces
   #:sync-output-size
   #:assign-client
   #:move-client
   #:detach-client
   #:client-slots
   #:client-region
   #:client-displayed-p
   ;; the overview
   #:overview
   #:overview-entry
   #:make-overview-entry
   #:overview-entry-client
   #:overview-entry-region
   #:overview-entry-group
   #:overview-entry-frame
   #:overview-entry-rect
   #:overview-entry-displayed
   #:overview-frames
   #:overview-select
   #:overview-move
   #:overview-close
   ;; queries
   #:workspaces
   #:workspace-named
   #:current-workspace
   #:focus-window
   #:focus-next-window
   #:focus-previous-window
   #:rotate-frame
   #:quit
   ;; regions
   #:region-node
   #:region
   #:region-split
   #:region-name
   #:make-region
   #:make-region-split
   #:make-groups
   #:region-set-groups
   #:region-split-area
   #:region-resize
   #:region-rect
   #:region-x
   #:region-y
   #:region-width
   #:region-height
   #:region-output
   #:region-grouping
   #:region-groups
   #:region-group-names
   #:region-selection
   #:region-layout
   #:region-group
   #:region-group-index
   #:region-select
   #:region-selected-p
   #:region-clients
   #:region-all-groups
   #:region-lifecycle
   #:region-minimum
   #:region-group-count
   #:region-next-group-name
   #:region-add-group
   #:region-remove-group
   #:region-prune-groups
   #:region-ensure-empty-ahead
   #:region-live-groups
   #:region-apply-layout
   #:region-show
   #:region-leaves
   #:region-first
   #:region-second
   #:region-split-direction
   #:region-split-ratio
   ;; frames
   #:container
   #:frame
   #:frame-split
   #:make-frame
   #:make-frame-split
   #:frame-stack
   #:frame-shown
   #:frame-rect
   #:frame-decoration
   #:frame-decoration-nodes
   #:frame-empty-p
   #:frame-client-count
   #:frame-shown-client
   #:frame-add-client
   #:frame-remove-client
   #:frame-show-client
   #:frame-rotate
   #:container-frames
   #:container-clients
   #:container-frame-of
   #:container-frame-count
   #:container-first-frame
   #:container-last-frame
   #:container-depth-direction
   #:container-split-frame
   #:container-without-frame
   #:container-insert-frame
   #:split-direction
   #:split-ratio
   #:split-first
   #:split-second
   ;; decorations: the values a frame draws with, and the geometry they imply
   #:+plain-decoration+
   #:decoration
   #:make-decoration
   #:decoration-plist
   #:decoration-over
   #:parse-colour
   #:decoration-border-width
   #:decoration-border-active
   #:decoration-border-inactive
   #:decoration-radius
   #:decoration-background-active
   #:decoration-background-inactive
   #:decoration-bar
   #:decoration-bar-height
   #:decoration-bar-font
   #:decoration-title-colour-active
   #:decoration-title-colour-inactive
   #:decoration-tab-max-width
   #:decoration-tab-gap
   #:decoration-bar-position
   #:decoration-bar-drawn-p
   #:frame-content-rect
   #:frame-bar-rect
   #:frame-title-text
   #:frame-tab-clients
   #:frame-tab-layout
   #:frame-tab-at
   #:frame-decoration-title
   #:frame-drawing-decoration
   #:client-prefers-client-side-decoration-p
   #:sync-frame-decoration
   #:hide-frame-decoration
   #:resync-frame-decoration
   #:remove-frame-decoration
   ;; layouts: the protocol and the registry
   #:layout
   #:layout-name
   #:layout-gap
   #:layout-margin
   #:layout-frame-rects
   #:layout-rectangles
   #:layout-insertion
   #:layout-display
   #:layout-boundaries
   #:layout-types
   #:layout-documentation
   #:register-layout
   #:define-layout
   #:make-layout
   #:layout-from-spec
   ;; layouts: geometry a policy builds on
   #:inset-rect
   #:split-rects
   #:tile-sizes
   #:cascade-rect
   #:clamp-frame-rect
   #:pair-frames-with-rects
   #:place-window
   ;; layouts: master and stack
   #:master-stack
   #:make-master-stack-layout
   #:master-count
   #:master-ratio
   ;; layouts: dwindle
   #:dwindle
   #:make-dwindle-layout
   #:dwindle-split-direction
   ;; layouts: floating
   #:floating
   #:make-floating-layout
   ;; layouts: scrolling
   #:scrolling
   #:make-scrolling-layout
   #:scrolling-column-width
   #:scrolling-share
   #:scrolling-columns
   #:scrolling-set-columns
   #:scrolling-consume-frame
   #:scrolling-expel-frame
   #:scrolling-column-of
   #:scrolling-focus-column
   #:scrolling-column-size
   #:adjust-column-width
   ;; layouts: monocle
   #:monocle
   #:make-monocle-layout
   ;; layouts: stacking (sway/ion3)
   #:stacking
   #:make-stacking-layout
   #:stacking-step))
