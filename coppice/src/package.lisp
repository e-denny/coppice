;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later

(in-package #:cl-user)

(defpackage #:coppice.config
  (:use #:cl)
  (:export #:read-config-file #:proper-list-p
           ;; the sections, as macros, for a file evaluated in COPPICE-USER (D141)
           #:section
           #:layout #:workspace-layout #:region #:split #:group #:output
           #:decoration #:rule #:layer-rule #:bind #:idle #:keyboard #:pointer #:gaps
           #:cursor #:drag #:env)
  (:documentation
   "The package configuration forms are read into.

Configuration is data, not code: the reader interns every symbol here, and a form
such as (bind ... (quit)) is inspected and executed by COPPICE rather than evaluated
by the Lisp reader.  Keeping the symbols in their own package is what makes that
possible without polluting the compositor's namespace."))

(in-package #:cl-user)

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
   #:config-binding-source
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
   #:parse-config
   #:check-config-forms
   #:check-config
   #:report-config-check
   #:apply-config
   #:current-config
   #:reload-config
   #:config-schema
   ;; outputs, regions and workspaces
   #:coppice-output
   #:make-coppice-output
   #:compositor-outputs
   #:focused-output
   #:add-output
   #:remove-output
   #:relayout-outputs
   #:set-output-mode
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
   ;; commands a configuration may define, and the list of every command
   #:define-command
   #:commands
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
   #:apply-output-settings
   #:config-output-settings
   #:apply-keyboard
   #:config-keyboard
   #:apply-pointer
   #:config-pointer
   #:config-gaps
   #:config-client-side-decorations
   #:apply-cursor
   #:config-cursor
   #:apply-drag
   #:config-drag
   #:compositor-drag-modifier
   #:apply-environment
   #:config-environment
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

;;;; The evaluated configuration's packages (D141).
;;;;
;;;; COPPICE.INIT holds the hooks, advice and plugin loading; COPPICE-USER is where a
;;;; configuration file is evaluated.  They are defined here, after COPPICE, because
;;;; COPPICE.INIT imports the compositor's checker and COPPICE-USER uses COPPICE.CONFIG --
;;;; and because the section macros at the bottom of this file name RECORD-SECTION, which
;;;; the reader must be able to intern.

(defpackage #:coppice.init
  (:use #:cl)
  (:import-from #:coppice
                #:check-config-forms
                #:check-config
                #:config-error
                #:define-command
                #:commands)
  (:import-from #:coppice.config
                #:read-config-file)
  (:documentation
   "The evaluated configuration: COPPICE-USER, its hooks, advice and plugin loading.

LOAD-CONFIG evaluates a file in COPPICE-USER and returns the CONFIG the checker made of the
forms it recorded.  Everything else here is what a configuration file may call.")
  (:export
   #:load-config
   #:eval-config-file
   #:config-for-start
   #:reload-config-for
   #:record-section
   #:*sections*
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
   #:define-command
   #:commands
   ;; starting programs in this session, for a startup hook or a binding
   #:spawn
   #:spawn-command
   #:program-found-p
   #:*spawner*))

(defpackage #:coppice-user
  (:use #:cl #:coppice.config)
  (:import-from #:coppice
                #:define-command #:commands #:spawn #:program-found-p)
  (:import-from #:coppice.init
                #:record-section
                #:add-hook #:remove-hook #:run-hooks
                #:advise #:unadvise #:advised-p
                #:load-plugin #:plugin-unload #:*plugin-path*
                #:*startup-hook* #:*config-reloaded-hook*
                #:*window-mapped-hook* #:*window-closed-hook*
                #:*workspace-switched-hook* #:*focus-changed-hook*)
  (:documentation
   "The package a configuration file is read and evaluated in.

Sections come from COPPICE.CONFIG; hooks, advice and plugins from COPPICE.INIT.  A file
that needs the compositor's commands writes its own IMPORT-FROM, or calls them with the
package prefix; a function it defines stays here, where the next load can call it."))

(in-package #:coppice.config)

;;;; The sections as macros (D141).
;;;;
;;;; A configuration evaluated in COPPICE-USER writes (region main :groups ("1")) and gets
;;;; a recorded form: the arguments are not evaluated, because MAIN is a name and not a
;;;; variable, and a dialect in which a bare name had to be quoted would be a data format
;;;; wearing Lisp's clothes.  A section whose parts are computed calls
;;;; COPPICE.INIT:RECORD-SECTION instead, which is one line and says what it is doing.
;;;; The expansion is a quoted list, so the checker sees exactly the form the file wrote.

(defmacro section (name &rest arguments)
  "Record (NAME . ARGUMENTS), unevaluated, as a configuration section."
  `(coppice.init:record-section ',(cons name arguments)))

(defmacro layout (&rest arguments) `(coppice.init:record-section ',(cons 'layout arguments)))
(defmacro workspace-layout (&rest arguments)
  `(coppice.init:record-section ',(cons 'workspace-layout arguments)))
(defmacro region (&rest arguments) `(coppice.init:record-section ',(cons 'region arguments)))
(defmacro split (&rest arguments) `(coppice.init:record-section ',(cons 'split arguments)))
(defmacro group (&rest arguments) `(coppice.init:record-section ',(cons 'group arguments)))
(defmacro output (&rest arguments) `(coppice.init:record-section ',(cons 'output arguments)))
(defmacro decoration (&rest arguments) `(coppice.init:record-section ',(cons 'decoration arguments)))
(defmacro rule (&rest arguments) `(coppice.init:record-section ',(cons 'rule arguments)))
(defmacro layer-rule (&rest arguments) `(coppice.init:record-section ',(cons 'layer-rule arguments)))
(defmacro bind (&rest arguments) `(coppice.init:record-section ',(cons 'bind arguments)))
(defmacro idle (&rest arguments) `(coppice.init:record-section ',(cons 'idle arguments)))
(defmacro keyboard (&rest arguments)
  `(coppice.init:record-section ',(cons 'keyboard arguments)))
(defmacro pointer (&rest arguments)
  `(coppice.init:record-section ',(cons 'pointer arguments)))
(defmacro gaps (&rest arguments)
  `(coppice.init:record-section ',(cons 'gaps arguments)))
(defmacro cursor (&rest arguments)
  `(coppice.init:record-section ',(cons 'cursor arguments)))
(defmacro drag (&rest arguments)
  `(coppice.init:record-section ',(cons 'drag arguments)))
(defmacro env (&rest arguments)
  `(coppice.init:record-section ',(cons 'env arguments)))
