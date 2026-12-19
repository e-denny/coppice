;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later

(in-package #:cl-user)

(defpackage #:rattoon.config
  (:use #:cl)
  (:documentation
   "The setters a configuration file calls.

A configuration is Lisp: each setter changes one part of the running compositor, and
DEFINE-KEY binds one key.  The setters are defined in RATTOON and re-exported here, so
a file evaluated in RATTOON-USER gets them without the rest of the compositor's
namespace."))

(in-package #:cl-user)

(defpackage #:rattoon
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
                    (#:config #:rattoon.config)
                    (#:render #:cf.render)
                    (#:ffi #:wayland.ffi))
  (:documentation
   "The compositor: outputs, workspaces, layouts and the commands that change them.

The exported functions are the control surface.  A REPL attached to the running image
calls them directly, and the eval channel reaches the same functions from a script or
a bar, so there is no second command protocol (docs/config-and-control.md).  Queries
default to *COMPOSITOR*, the running session, and commands take the session as their
last optional argument so a test can drive a session it made itself.

RATTOON-COMPOSITOR extends CF:HEADLESS-COMPOSITOR with placement policy.
RATTOON-OUTPUT owns a vector of WORKSPACE objects, each with a LAYOUT; a window that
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
   #:session-screens
   #:vt-screen
   #:make-vt-screen
   #:vt-screen-vt-output
   #:vt-screen-output
   #:add-vt-screen
   #:remove-vt-screen
   #:sync-screen-cursor-plane
   #:vt-connected-connectors
   #:poll-connectors
   #:session-seat
   #:session-eval-channel
   #:session-input
   #:start
   #:run
   #:advance
   #:stop
   #:main
   ;; the stall guard: the one thing that runs when the loop does not
   #:*stall-seconds*
   #:session-beat
   #:note-cycle
   #:start-stall-guard
   #:stop-stall-guard
   ;; the eval channel: forms in over a 0600 socket, printed values out
   #:eval-channel
   #:start-eval-channel
   #:stop-eval-channel
   #:eval-channel-path
   #:eval-channel-read-only
   #:eval-channel-deadline
   #:eval-channel-connections
   #:default-eval-socket-path
   #:start-slynk
   #:rattoon-compositor
   #:make-rattoon
   #:initialize-rattoon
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
   #:config-error
   #:config-error-file
   #:config-error-detail
   #:compositor-config-file
   #:compositor-config-bindings
   #:compositor-rules
   #:compositor-layer-rules
   #:refresh-layer-layout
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
   #:cursor-size
   #:cursor-theme
   #:cursor-theme-directories
   #:*cursor-theme-directories*
   #:refresh-cursor
   #:compositor-cursor-size
   #:compositor-cursor-theme
   #:cursor-shape-for-edges
   #:default-config-file
   #:system-config-file
   #:config-file-for-start
   #:*system-config-file*
   #:reload-config
   ;; the setters a configuration file calls
   #:set-default-layout
   #:set-workspace-layout
   #:define-region
   #:split
   #:define-split
   #:set-group-layout
   #:configure-output
   #:set-decoration
   #:set-animations
   #:define-curve
   #:define-effect
   #:animation-settings-summary
   #:compositor-animation-settings
   #:animation-event-settings
   #:animation-event-enabled
   #:animation-event-duration
   #:animation-event-curve
   #:animation-event-style
   #:animation-event-scale
   #:animation-event-dim
   #:animation-event-blur
   #:animation-event-physics
   #:animation-event-workspace-curve
   #:animation-event-effect
   #:compositor-workspace-duration
   #:compositor-overview-duration
   #:compositor-animation-easing
   #:set-gaps
   #:set-idle-policy
   #:set-xwayland
   #:set-keyboard
   #:set-pointer
   #:set-cursor
   #:set-drag-modifier
   #:set-environment-variables
   #:add-window-rule
   #:add-layer-rule
   #:define-key
   ;; outputs, regions and workspaces
   #:rattoon-output
   #:make-rattoon-output
   #:compositor-outputs
   #:focused-output
   #:add-output
   #:remove-output
   #:relayout-outputs
   #:set-output-mode
   #:layout-size-for-mode
   #:set-output-scale
   #:output-scale
   #:output-screen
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
   #:cycle-extent
   #:set-extent
   #:end-grab
   #:move-floating
   #:resize-floating
   #:overview-show
   #:overview-hide
   #:overview-toggle
   #:overview-refresh
   #:overview-next
   #:overview-previous
   #:overview-next-tile
   #:overview-previous-tile
   #:overview-choose
   #:compositor-overview
   ;; starting programs in this session, for a startup hook or a binding
   #:spawn
   #:spawn-command
   #:program-found-p
   #:*spawner*
   ;; maximize and minimize: a frame that takes the group's area, a window that leaves
   ;; the arrangement and comes back
   #:maximize-window
   #:unmaximize-window
   #:toggle-maximized-window
   #:minimize-window
   #:minimize-focused-window
   #:unminimize-window
   #:window-context
   #:workspace-holding
   ;; closing, killing and the scratchpad
   #:focused-window
   #:close-window
   #:kill-window
   #:move-window-to-scratchpad
   #:scratchpad-toggle
   #:scratchpad-shown-window
   #:compositor-scratchpad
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
   ;; managed Xwayland: the socket, the satellite child and DISPLAY for children
   #:xwayland-display
   #:xwayland-environment
   #:launch-xwayland-program
   #:supervise-xwayland
   #:stop-xwayland
   #:start-xwayland-process
   #:make-xwayland-supervisor
   #:xwayland-process-alive-p
   #:xwayland-process-exit-code
   #:xwayland-terminate-process
   #:compositor-xwayland-enabled
   #:compositor-xwayland-command
   #:compositor-xwayland-launcher
   #:compositor-xwayland-supervisor
   #:compositor-xwayland-display
   ;; logind: the session manager's sleep and lock signals
   #:start-logind-monitor
   #:poll-logind-monitor
   #:stop-logind-monitor
   #:compositor-logind-monitor
   #:overview-view
   #:overview-view-layout
   #:overview-view-index
   #:overview-view-selected
   #:overview-view-ghost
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
   #:workspace-floating-frame-p
   #:window-preferred-size
   #:workspace-focused
   #:workspace-frames
   #:workspace-target-frame
   #:workspace-region
   #:workspace-minimized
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
   #:install-output-region-tree
   #:compositor-drag-modifier
   #:compositor-environment
   #:compositor-client-side-decorations
   #:compositor-gaps
   #:compositor-margin
   #:set-focus-follows-mouse
   #:focus-under-pointer
   #:focus-follow-fired
   #:compositor-focus-follows-mouse
   #:compositor-focus-follow-delay
   #:compositor-focus-follow-timer
   #:compositor-scroll-binding-until
   #:compositor-scroll-binding-interval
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
   #:move-window
   ;; filing windows into groups, making and deleting them, and choosing the layout
   #:move-window-to-workspace
   #:create-workspace
   #:delete-workspace
   #:set-layout
   #:cycle-layout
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
   #:frame-extent
   #:frame-maximized-p
   #:frame-empty-p
   #:frame-client-count
   #:frame-shown-client
   #:frame-add-client
   #:frame-remove-client
   #:sync-frame-maximized-state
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
   #:decoration-blur
   #:decoration-shadow-blur
   #:decoration-shadow-colour
   #:decoration-shadow-x
   #:decoration-shadow-y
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
   #:centred-window-rect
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
   #:scrolling-column-extent
   #:scrolling-focused-frame
   #:scrolling-extent-presets
   #:scrolling-default-extent
   #:adjust-column-width
   ;; layouts: monocle
   #:monocle
   #:make-monocle-layout
   ;; layouts: stacking (sway/ion3)
   #:stacking
   #:make-stacking-layout
   #:stacking-step))

;;;; The configuration setters, re-exported for a configuration file.
;;;;
;;;; They are defined in the files they configure -- SET-DEFAULT-LAYOUT in layout.lisp,
;;;; SET-DECORATION in decoration.lisp, DEFINE-REGION in region.lisp -- and change the
;;;; running compositor directly.  This package is the narrower namespace a file uses.

(defpackage #:rattoon.config
  (:use #:cl)
  (:import-from #:rattoon
                #:set-default-layout
                #:set-workspace-layout
                #:define-region
                #:split
                #:define-split
                #:set-group-layout
                #:configure-output
                #:set-decoration
                #:set-animations
                #:define-curve
                #:define-effect
                #:set-gaps
                #:set-idle-policy
                #:set-xwayland
                #:set-keyboard
                #:set-pointer
                #:set-cursor
                #:set-drag-modifier
                #:set-environment-variables
                #:add-window-rule
                #:add-layer-rule
                #:define-key)
  (:export
   #:set-default-layout
   #:set-workspace-layout
   #:define-region
   #:split
   #:define-split
   #:set-group-layout
   #:configure-output
   #:set-decoration
   #:set-animations
   #:define-curve
   #:define-effect
   #:set-gaps
   #:set-idle-policy
   #:set-xwayland
   #:set-keyboard
   #:set-pointer
   #:set-cursor
   #:set-drag-modifier
   #:set-environment-variables
   #:add-window-rule
   #:add-layer-rule
   #:define-key)
  (:documentation
   "The setters a configuration file calls.

A configuration is Lisp: each setter changes one part of the running compositor, and
DEFINE-KEY binds one key.  The setters are defined in RATTOON and re-exported here, so
a file evaluated in RATTOON-USER gets them without the rest of the compositor's
namespace."))

;;;; The evaluated configuration's packages (D141).
;;;;
;;;; RATTOON.INIT holds the hooks, advice and plugin loading; RATTOON-USER is where a
;;;; configuration file is evaluated.  They are defined here, after RATTOON, because
;;;; RATTOON.INIT imports the compositor's own functions and RATTOON-USER uses
;;;; RATTOON.CONFIG for the setters.

(defpackage #:rattoon.init
  (:use #:cl)
  (:import-from #:rattoon
                #:config-error)
  (:documentation
   "The evaluated configuration: RATTOON-USER, its hooks, advice and plugin loading.

LOAD-CONFIG loads a file in RATTOON-USER into the running compositor.  Everything else
here is what a configuration file may call.")
  (:export
   #:load-config
   #:eval-config-file
   #:reload-config-for
   #:check-config
   #:report-config-check
   #:*config-file*
   #:*debug-config*
   #:*startup-hook*
   #:*config-reloaded-hook*
   #:*window-mapped-hook*
   #:*window-closed-hook*
   #:*workspace-switched-hook*
   #:*focus-changed-hook*
   #:add-hook
   #:remove-hook
   #:run-hooks
   #:advise
   #:unadvise
   #:advised-p
   #:load-plugin
   #:plugin-unload
   #:*plugin-path*
   #:plugin-package
   #:plugin-package-name
   ;; starting programs in this session, for a startup hook or a binding
   #:spawn
   #:spawn-command
   #:program-found-p
   #:*spawner*))

(defpackage #:rattoon-user
  (:use #:cl #:rattoon #:rattoon.config)
  (:import-from #:rattoon
                #:spawn #:program-found-p)
  (:import-from #:rattoon.init
                #:add-hook #:remove-hook #:run-hooks
                #:advise #:unadvise #:advised-p
                #:load-plugin #:plugin-unload #:*plugin-path*
                #:*startup-hook* #:*config-reloaded-hook*
                #:*window-mapped-hook* #:*window-closed-hook*
                #:*workspace-switched-hook* #:*focus-changed-hook*)
  (:documentation
   "The package a configuration file is evaluated in.

Setters come from RATTOON.CONFIG; hooks, advice and plugins from RATTOON.INIT.  A file
that needs the compositor's commands writes its own IMPORT-FROM, or calls them with the
package prefix; a function it defines stays here, where the next load can call it."))
