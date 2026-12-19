;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The package definitions for the compositor framework: one package per module,
;;;; and CF as the face a compositor author writes against.
;;;;
;;;; A module is its own package with its own export list, and its docstring here is
;;;; the module's summary.  The renderer seam comes first, then the two renderers
;;;; behind it, then the pieces a frame is built from (dma-buf protocol, input,
;;;; font, scene, grabs, keybindings), then the backends -- DRM, seat, VT output,
;;;; libinput, headless, nested -- and the switcher that joins the scene and the
;;;; focus stack.
;;;;
;;;; A module reaches the rest of the tree through short local nicknames (RENDER,
;;;; SCENE, SRV, WIRE and so on) rather than by using those packages, so a form says
;;;; which module it belongs to; CL is the only package a module uses outright.
;;;; Each native library is loaded in one place: libpixman by the renderer seam,
;;;; which needs it for regions, and the rest by the module that calls them.
;;;;
;;;; CF imports the names it re-exports from the modules, so the modules have to be
;;;; defined first.

(in-package #:cl-user)

(defpackage #:cf.render
  (:use #:cl)
  (:documentation
   "The renderer seam: what a frame is drawn with, as opposed to what is in it
(docs/memory-and-rendering.md §6-§7).

A renderer owns whatever it takes to draw: nothing for the reference pixman
renderer, a device and a context for a GPU one.  A target is one drawable surface:
a renderer behind it, a size and a stride in device pixels, and whatever that
renderer keeps in order to write into it.

Regions live here because they are the currency of where to draw: frame damage, an
item's clip, the area an opaque surface hides.  Every renderer consumes the same
rectangles, so there is one implementation of one answer.  libpixman, which supplies
the region arithmetic, is this package's only native dependency.

The geometry both renderers must agree about -- a buffer's display size, its
transform, the mapping from surface to buffer coordinates -- is decided here too, so
a difference between two frames of one scene is a renderer's own bug.")
  (:export
   ;; Renderers
   #:renderer
   #:renderer-name
   #:renderer-description
   #:reference-renderer
   #:*reference-renderer*
   ;; Targets
   #:render-target
   #:target-renderer
   #:target-width
   #:target-height
   #:target-stride
   #:make-render-target
   #:make-render-target-over-mapping
   #:make-target
   #:make-target-over-pointer
   #:destroy-target
   #:flush-target
   #:begin-gpu-timing
   #:end-gpu-timing
   #:gpu-frame-seconds
   #:gpu-timing-available-p
   #:target-octets-copy
   #:target-set-clip
   #:target-clear-clip
   #:copy-target-region
   #:target-pixel
   #:fill-target
   #:fill-rect
   #:fill-rounded-rect
   #:fill-rounded-rect-mesh
   #:stroke-rounded-rect
   #:composite-buffer
   #:composite-bitmap
   #:composite-bitmap-mesh
   #:blur-backdrop
   #:fill-shadow-rect
   #:fill-shadow-mesh
   #:mesh-triangles
   #:mesh-bounds
   #:blur-kernel
   #:blur-padding
   #:blur-step
   #:scale-colour-opacity
   #:renderer-begin-pass
   ;; Named effects: the shader/pixel registry and the post-processing pass
   #:effect
   #:effect-name
   #:effect-description
   #:effect-glsl
   #:effect-pixel-function
   #:define-effect
   #:find-effect
   #:effect-names
   #:clear-custom-effects
   #:apply-effect
   ;; Colour transformation and tone mapping
   #:color-transform
   #:color-transform-source
   #:color-transform-output
   #:color-transform-matrix
   #:color-transform-source-mode
   #:color-transform-output-mode
   #:color-transform-source-gamma
   #:color-transform-output-gamma
   #:color-transform-source-ref
   #:color-transform-source-max
   #:color-transform-output-ref
   #:color-transform-output-max
   #:color-mode-integer
   #:color-transform-for
   #:color-transform-signature
   #:transform-argb-pixel
   #:transform-colour-pixel
   #:transform-colour-tuple
   #:transform-linear-colour
   #:decode-color-transfer
   #:encode-color-transfer
   #:primaries-rgb-to-xyz
   #:color-transform-matrix
   #:primaries-color-matrix
   #:st2084-eotf
   #:st2084-oetf
   #:hlg-inverse-oetf
   #:hlg-oetf
   #:mat3-multiply
   #:mat3-inverse
   ;; Geometry both renderers must agree about
   #:buffer-display-size
   #:transform-matrix
   #:surface-rect-to-buffer-rect
   #:buffer-rect-to-surface-rect
   #:note-buffer-damage
   ;; Client buffers, and the questions both renderers answer about them
   #:buffer-pixel-width
   #:buffer-pixel-height
   #:buffer-opaque-p
   #:buffer-drawable-p
   #:dmabuf-buffer
   #:dmabuf-buffer-width
   #:dmabuf-buffer-height
   #:dmabuf-buffer-fourcc
   #:dmabuf-buffer-modifier
   #:dmabuf-buffer-flags
   #:dmabuf-buffer-planes
   #:dmabuf-buffer-opaque-p
   #:dmabuf-buffer-failed-p
   #:dmabuf-buffer-imports
   #:dmabuf-buffer-in-use-p
   #:dmabuf-buffer-released-p
   #:dmabuf-buffer-retained
   #:dmabuf-buffer-finished-p
   #:dmabuf-plane
   #:make-dmabuf-plane
   #:dmabuf-plane-fd
   #:dmabuf-plane-offset
   #:dmabuf-plane-stride
   #:dmabuf-plane-modifier
   #:dmabuf-buffer-import
   #:release-dmabuf-buffer-import
   #:release-buffer-texture
   #:release-buffer-caches
   #:renderer-dmabuf-p
   #:renderer-dmabuf-formats
   ;; Regions: damage, clip, and the area an opaque surface hides
   #:region
   #:make-region
   #:destroy-region
   #:region-pointer-or-nil
   #:region-clear
   #:region-empty-p
   #:region-add
   #:region-add-box
   #:region-union
   #:region-intersect
   #:region-subtract
   #:region-copy
   #:region-intersect-rect
   #:region-set-rect
   #:region-translate
   #:region-rectangles
   #:region-bounds
   #:region-area))

(defpackage #:cf.render.pixman
  (:use #:cl)
  (:import-from #:cf.render
                #:renderer
                #:render-target
                #:target-renderer
                #:target-width
                #:target-height
                #:target-stride
                #:make-render-target
                #:make-render-target-over-mapping
                #:destroy-target
                #:flush-target
                #:begin-gpu-timing
                #:end-gpu-timing
                #:gpu-frame-seconds
                #:gpu-timing-available-p
                #:target-octets-copy
                #:target-set-clip
                #:target-clear-clip
                #:copy-target-region
                #:target-pixel
                #:fill-target
                #:fill-rect
                #:fill-rounded-rect
                #:fill-rounded-rect-mesh
                #:stroke-rounded-rect
                #:composite-buffer
                #:composite-bitmap
                #:composite-bitmap-mesh
                #:blur-backdrop
                #:fill-shadow-rect
                #:fill-shadow-mesh
                #:mesh-triangles
                #:mesh-bounds
                #:blur-kernel
                #:blur-padding
                #:blur-step
                #:scale-colour-opacity
                #:apply-effect
                #:find-effect
                #:effect-name
                #:effect-pixel-function
                #:transform-argb-pixel
                #:buffer-pixel-width
                #:buffer-opaque-p
                #:buffer-pixel-height
                #:dmabuf-buffer
                #:dmabuf-buffer-fourcc
                #:region
                #:make-region
                #:destroy-region
                #:region-pointer-or-nil
                #:region-clear
                #:region-empty-p
                #:region-add
                #:region-add-box
                #:region-union
                #:region-intersect
                #:region-subtract
                #:region-copy
                #:region-intersect-rect
                #:region-set-rect
                #:region-translate
                #:region-rectangles
                #:region-bounds
                #:region-area
                #:transform-matrix
                #:buffer-display-size)
  (:documentation
   "The pixman renderer: CPU compositing through libpixman, and the reference for
what a frame looks like (docs/memory-and-rendering.md §6-§7).

It draws into a `pixman-target' -- a pixman image over foreign memory -- from
wl_shm buffers, which are read in place: no copy, no texture, no upload.

This renderer settles what correct means, so a golden test of the GPU renderer
compares its frame against one of these.  The file also holds the nearest-neighbour
scaler the pointer uses to write an image into a cursor picture at the size that
picture is shown at.")
  (:export
   #:make-pixman-renderer
   #:pixman-renderer
   #:pixman-target
   #:pixman-format-for-shm
   #:op-for-shm-format
   #:fill-boxes-with
   #:scale-premultiplied-bitmap
   #:scale-premultiplied-bitmap-rows))

(defpackage #:cf.render.gles2
  (:use #:cl)
  (:import-from #:cf.render
                #:renderer
                #:renderer-name
                #:renderer-description
                #:render-target
                #:target-renderer
                #:target-width
                #:target-height
                #:target-stride
                #:make-render-target
                #:destroy-target
                #:flush-target
                #:begin-gpu-timing
                #:end-gpu-timing
                #:gpu-frame-seconds
                #:gpu-timing-available-p
                #:target-octets-copy
                #:target-set-clip
                #:target-clear-clip
                #:copy-target-region
                #:target-pixel
                #:fill-target
                #:fill-rect
                #:fill-rounded-rect
                #:fill-rounded-rect-mesh
                #:stroke-rounded-rect
                #:composite-buffer
                #:composite-bitmap
                #:composite-bitmap-mesh
                #:blur-backdrop
                #:fill-shadow-rect
                #:fill-shadow-mesh
                #:mesh-triangles
                #:mesh-bounds
                #:blur-kernel
                #:blur-padding
                #:blur-step
                #:scale-colour-opacity
                #:renderer-begin-pass
                #:apply-effect
                #:find-effect
                #:effect-name
                #:effect-glsl
                #:color-transform
                #:color-mode-integer
                #:color-transform-matrix
                #:color-transform-source-mode
                #:color-transform-output-mode
                #:color-transform-source-gamma
                #:color-transform-output-gamma
                #:color-transform-source-ref
                #:color-transform-source-max
                #:color-transform-output-ref
                #:color-transform-output-max
                #:buffer-pixel-width
                #:buffer-pixel-height
                #:buffer-opaque-p
                #:buffer-drawable-p
                #:dmabuf-buffer
                #:dmabuf-buffer-fourcc
                #:dmabuf-buffer-modifier
                #:dmabuf-buffer-planes
                #:dmabuf-plane-fd
                #:dmabuf-plane-offset
                #:dmabuf-plane-stride
                #:dmabuf-buffer-import
                #:dmabuf-buffer-imports
                #:release-dmabuf-buffer-import
                #:release-buffer-texture
                #:renderer-dmabuf-p
                #:renderer-dmabuf-formats
                #:make-region
                #:destroy-region
                #:region-copy
                #:region-clear
                #:region-rectangles
                #:region-empty-p)
  (:documentation
   "The GPU renderer: EGL on the render node and GLES2, drawing the same scene pixman
draws (docs/memory-and-rendering.md §6-§7).

The renderer object owns the device it opened and the context it made current, plus
what that context can do: the EGL and GL versions, the driver's name, and the
dma-buf formats and modifiers it can import.  A target is a framebuffer object over
a texture of the renderer's own, or over a dma-buf -- a scanout buffer or a client's
linux-dmabuf buffer -- imported as an EGLImage once and sampled every frame.

The context is surfaceless (EGL_PLATFORM_SURFACELESS_MESA) rather than GBM: Mesa
imports a linear dma-buf into a texture and renders into it through a framebuffer,
which is the whole path a scanout buffer needs, so libgbm's allocator buys nothing
here and costs an API and a dependency.

Shared-memory content is uploaded into a per-buffer texture cache bounded by a
budget, so a buffer drawn again pays for no second upload and a client that
allocates a buffer per frame cannot grow the cache without limit.  The geometry the
two renderers must agree about -- quad positions, texture coordinates, scissor
rectangles, byte order -- is pure and testable without a GPU.")
  (:export
   #:gles2-renderer
   #:make-gles2-renderer
   #:close-gles2-renderer
   #:gles2-error
   #:gles2-error-detail
   #:gles2-renderer-egl-vendor
   #:gles2-renderer-egl-version
   #:gles2-renderer-egl-extensions
   #:gles2-renderer-gl-version
   #:renderer-bgra-p
   #:gles2-renderer-gl-renderer
   #:gles2-renderer-dmabuf-import-p
   #:gles2-renderer-dmabuf-import-modifiers-p
   #:gles2-renderer-dmabuf-formats
   #:fourcc-string
   #:check-gles2-renderer
   #:make-target-from-dmabuf
   #:gles2-renderer-upload-count
   #:gles2-renderer-upload-bytes
   ;; The per-buffer texture cache: what it costs and the policy that bounds it
   #:gles2-renderer-shm-cache-pass
   #:gles2-renderer-shm-cache-budget
   #:gles2-renderer-shm-cache-bytes
   #:gles2-renderer-shm-cache-count
   #:gles2-renderer-shm-cache-evictions
   #:*shm-cache-budget*
   #:make-shm-texture
   #:shm-texture-bytes
   #:shm-texture-used
   #:shm-cache-victims
   #:+drm-format-argb8888+
   #:+drm-format-xrgb8888+
   #:+drm-format-mod-linear+
   ;; The pure geometry a golden comparison rests on, testable without a GPU
   #:premultiplied-components
   #:quad-positions
   #:quad-texcoords
   #:scissor-rects
   #:rgba-bytes-to-argb
   #:gles2-target-p))

(defpackage #:cf.dmabuf
  (:use #:cl)
  (:local-nicknames (#:render #:cf.render)
                    (#:srv #:wayland.server)
                    (#:wire #:wayland.wire))
  (:import-from #:linux-dmabuf-v1
                #:zwp-linux-dmabuf-v1.destroy
                #:zwp-linux-dmabuf-v1.create-params
                #:zwp-linux-dmabuf-v1.get-default-feedback
                #:zwp-linux-dmabuf-v1.get-surface-feedback
                #:zwp-linux-dmabuf-v1.format
                #:zwp-linux-dmabuf-v1.modifier
                #:+zwp-linux-dmabuf-v1-format+
                #:+zwp-linux-dmabuf-v1-modifier+
                #:zwp-linux-dmabuf-feedback-v1.destroy
                #:zwp-linux-dmabuf-feedback-v1.done
                #:zwp-linux-dmabuf-feedback-v1.format-table
                #:zwp-linux-dmabuf-feedback-v1.main-device
                #:zwp-linux-dmabuf-feedback-v1.tranche-done
                #:zwp-linux-dmabuf-feedback-v1.tranche-target-device
                #:zwp-linux-dmabuf-feedback-v1.tranche-formats
                #:zwp-linux-dmabuf-feedback-v1.tranche-flags
                #:+zwp-linux-dmabuf-feedback-v1-done+
                #:+zwp-linux-dmabuf-feedback-v1-format-table+
                #:+zwp-linux-dmabuf-feedback-v1-main-device+
                #:+zwp-linux-dmabuf-feedback-v1-tranche-done+
                #:+zwp-linux-dmabuf-feedback-v1-tranche-target-device+
                #:+zwp-linux-dmabuf-feedback-v1-tranche-formats+
                #:+zwp-linux-dmabuf-feedback-v1-tranche-flags+
                #:zwp-linux-buffer-params-v1.destroy
                #:zwp-linux-buffer-params-v1.add
                #:zwp-linux-buffer-params-v1.create
                #:zwp-linux-buffer-params-v1.create-immed
                #:zwp-linux-buffer-params-v1.created
                #:zwp-linux-buffer-params-v1.failed
                #:+zwp-linux-buffer-params-v1-created+
                #:+zwp-linux-buffer-params-v1-failed+
                #:+zwp-linux-buffer-params-v1-error-already-used+
                #:+zwp-linux-buffer-params-v1-error-plane-idx+
                #:+zwp-linux-buffer-params-v1-error-plane-set+
                #:+zwp-linux-buffer-params-v1-error-incomplete+
                #:+zwp-linux-buffer-params-v1-error-invalid-format+
                #:+zwp-linux-buffer-params-v1-error-invalid-dimensions+
                #:+zwp-linux-buffer-params-v1-error-out-of-bounds+)
  (:import-from #:wayland
                #:wl-buffer.destroy
                #:wl-buffer.release
                #:+wl-buffer-release+)
  (:import-from #:wayland.object
                #:allocate-server-id)
  (:import-from #:wayland.ffi
                #:close-fd
                #:file-size)
  (:import-from #:wayland.server
                #:resource
                #:resource-client
                #:resource-id
                #:resource-version
                #:resource-destroyed-p
                #:allocate-resource
                #:make-resource
                #:destroy-resource
                #:add-global
                #:send-event
                #:protocol-error
                #:client-id
                #:client-objects
                #:log-message
                #:claim-buffer
                #:release-buffer)
  (:documentation
   "zwp_linux_dmabuf_v1 on the server: the global, the params state machine, the
wl_buffer resources whose pixels are dma-bufs, and the feedback objects a client uses
to ask what this renderer can import.

One rule decides everything here: a global is a promise.  ADD-DMABUF-GLOBAL offers
nothing unless the renderer can import, and the format list a client hears is the
driver's own answer, not a table this file curates.  Feedback has to name a device, so
a session that cannot name one advertises version 3 and no feedback at all.  The XML's
error codes are the validation checklist, and each one is a check in
VALIDATE-PARAMETERS, because each is a condition that would otherwise be a read of
memory this process does not own.")
  (:export
   #:dmabuf
   #:buffer-params
   #:feedback
   #:buffer-params-owner
   #:buffer-params-planes
   #:buffer-params-used-p
   #:feedback-owner
   #:feedback-surface
   #:feedback-sent
   #:dmabuf-formats
   #:dmabuf-scanout-formats
   #:dmabuf-table
   #:dmabuf-table-octets
   #:format-table-octets
   #:dmabuf-tranches
   #:dmabuf-main-device
   #:dmabuf-scanout-device
   #:add-dmabuf-global
   #:send-dmabuf-formats
   #:send-feedback
   #:make-feedback
   #:dmabuf-advertisement
   #:supported-formats
   #:scannable-formats
   #:format-pairs
   #:pairs->formats
   #:dmabuf-table-octets
   #:dev-t-octets
   #:dmabuf-modifier-planes
   #:+drm-format-mod-vendor-amd+
   #:format-name
   #:format-opaque-p
   #:+dmabuf-version+
   #:+dmabuf-legacy-version+
   #:+dmabuf-format-table-entry-size+
   #:+dmabuf-dev-t-size+
   #:+dmabuf-tranche-flag-scanout+
   #:+dmabuf-max-dimension+
   #:+dmabuf-max-planes+
   #:+drm-format-mod-invalid+))

(defpackage #:cf.input
  (:use #:cl)
  (:documentation
   "Keymaps, keycodes and modifier state, through libxkbcommon (docs/framework.md §5).

A client never sees a keysym: wl_keyboard carries an evdev keycode and a keymap, and
the client translates for itself.  So this package compiles a keymap from rules,
model, layout, variant and options and serializes it, reads each modifier's mask out
of the compiled keymap instead of assuming one, and keeps the xkb_state a seat
updates per key.  XKB keycodes are evdev plus 8 and are computed, never stored.")
  (:export
   ;; The keymap
   #:keymap
   #:keymap-error
   #:keymap-error-detail
   #:compile-keymap
   #:default-keymap
   #:unref-keymap
   #:keymap-text
   #:keymap-from-string
   #:make-keymap
   #:keymap-rules
   #:keymap-model
   #:keymap-layout
   #:keymap-variant
   #:keymap-options
   #:keymap-min-keycode
   #:keymap-max-keycode
   ;; Names and codes
   #:keycode
   #:xkb-keycode
   #:key-name-for-code
   #:keysym
   #:keysym-name
   #:keymap-syms
   #:key-repeats-p
   ;; Modifiers
   #:key-modifier-mask
   #:modifier-mask
   #:keymap-modifier-mask
   #:modifiers
   #:make-modifiers
   #:unref-modifiers
   #:modifiers-depressed
   #:modifiers-latched
   #:modifiers-locked
   #:modifiers-group
   #:modifiers-keysym
   #:modifiers-keysym-name
   #:update-modifiers
   #:+modifier-shift+
   #:+modifier-lock+
   #:+modifier-control+
   #:+modifier-mod1+
   #:+modifier-mod4+))

(defpackage #:cf.font
  (:use #:cl)
  (:documentation
   "A 5x7 bitmap font and its rasteriser (docs/framework.md §4).

The smallest thing that can draw text: 95 glyphs, one size, printable ASCII, no
library.  One font cell is one layout pixel and a raster is made at the output's
scale in premultiplied ARGB8888, so a glyph is SCALE x SCALE device pixels per cell
and text is crisp at scale 2 by being drawn bigger rather than by upscaling a small
picture.  CF.TEXT shapes window titles when Pango is present; this font is the
fallback when it is not, and the reference the headless tests compare against.")
  (:export
   #:+glyph-width+
   #:+glyph-height+
   #:+glyph-advance+
   #:+first-char-code+
   #:+last-char-code+
   #:+fallback-character+
   #:glyph-count
   #:glyph-cell-p
   #:glyph-row-mask
   #:text-width
   #:text-height
   #:truncate-text
   #:rasterize-text))

(defpackage #:cf.text
  (:use #:cl)
  (:local-nicknames (#:srv #:wayland.server))
  (:documentation
   "Shaped single-line text behind a cached image (docs/framework.md §4).

Pango lays out and shapes the string and PangoCairo rasterises it into an ARGB32
cairo image surface, which is copied out as premultiplied ARGB8888 -- the same
byte layout the renderer's images use -- and cached on (text, font, colour, scale,
maximum width) per process.  Fontconfig chooses the font, HarfBuzz shapes it and
FreeType rasterises the glyphs underneath; none of that is this module's code and
none of it needs to be.

Plain text only: a window title is a client's string, so it is laid out as text
and never as Pango markup.  A maximum width is an ellipsis at the end, not a
wrap, because a bar line is one line.  The 5x7 bitmap font in CF.FONT remains the
fallback: AVAILABLE-P is false when Pango cannot be loaded, and every function
here answers NIL so its caller can draw the bitmap instead.  Headless tests bind
*PANGO-ENABLED* to NIL for the same reason -- their pixels must not depend on
the host's fonts.")
  (:export
   #:*pango-enabled*
   #:available-p
   #:measure-text
   #:render-text
   #:clear-cache
   #:cache-size))

(defpackage #:cf.scene
  (:use #:cl)
  (:local-nicknames (#:render #:cf.render)
                    (#:font #:cf.font)
                    (#:text #:cf.text)
                    ;; SRV names the server's buffer objects: the scene keeps a copy of
                    ;; the damage a renderer reports, on the shm buffer itself
                    ;; (NOTE-BUFFER-DAMAGE), which the imported accessors do not reach.
                    (#:srv #:wayland.server))
  (:import-from #:wayland.server
                #:surface-current-buffer
                #:surface-current-x
                #:surface-current-y
                #:surface-input-region
                #:surface-mapped-p
                #:surface-opaque-region
                #:surface-buffer-scale
                #:surface-buffer-transform
                #:surface-image-description
                #:color-description-srgb
                #:surface-damage-since-frame
                #:resource-destroyed-p)
  (:documentation
   "The scene graph: a retained node tree per output, hit testing, and the draw list
a renderer consumes (docs/framework.md §4).

The root arranges what a compositor places.  The overlay is a second root drawn above
every window and below the cursor, never hit-tested, so a panel like the switcher can
cover the screen without becoming part of the desktop.  Positions are in the parent's
space, so a root child's position is output-local; a node's position plus its
surface's attach offset is where its pixels go, which keeps window placement the
compositor's and the attach offset the client's.

The scene is retained in layout coordinates and converted to the target's device
pixels once per frame, in SCENE-DRAW-LIST, dividing out a client's buffer scale on
the way: a scale-2 buffer on a scale-2 output is a 1:1 copy.  The tree is retained
rather than rebuilt per frame because rules, workspaces and overviews need a node to
exist between frames.

Policy stays outside: this package knows nothing about seats, toplevels or focus.")
  (:export
   ;; The scene and its two ends
   #:scene
   #:make-scene
   #:scene-width
   #:scene-height
   #:scene-root
   #:scene-overlay
   #:scene-add-overlay-node
   #:scene-clear-overlay
   #:scene-cursor
   #:scene-cursor-visible-p
   #:scene-cursor-image-hotspot-x
   #:scene-cursor-image-hotspot-y
   #:scene-cursor-override-p
   #:scene-cursor-drawn-elsewhere-p
   #:scene-cursor-surface
   #:scene-cursor-hotspot-x
   #:scene-cursor-hotspot-y
   #:scene-cursor-shape
   #:scene-cursor-shape-octets
   #:scene-cursor-shape-width
   #:scene-cursor-shape-height
   #:scene-cursor-shape-hotspot-x
   #:scene-cursor-shape-hotspot-y
   #:client-cursor-usable-p
   #:scene-add-node
   #:scene-place-node-below
   #:scene-place-node-above
   #:scene-remove-node
   #:scene-order-nodes
   #:scene-hit-test
   #:scene-scale
   #:scene-render
   #:scene-render-items
   #:scene-draw-list
   #:collect-draw-items
   #:scene-background-region
   #:scene-damage-between
   #:scene-consume-damage
   #:surface-layout-size
   #:draw-item
   #:draw-item-kind
   #:draw-item-node
   #:draw-item-surface
   #:draw-item-x
   #:draw-item-y
   #:draw-item-width
   #:draw-item-height
   #:draw-item-radius
   #:draw-item-thickness
   #:draw-item-blur
   #:draw-item-opacity
   #:draw-item-buffer
   ;; The sampler this item uses (:nearest or :bilinear), chosen for the output scale
   #:draw-item-filter
   #:draw-item-source-width
   #:draw-item-source-height
   #:draw-item-cursor-p
   #:draw-item-mesh
   #:draw-item-clip-rounded
   #:draw-item-color-transform
   #:draw-item-effect
   #:draw-item-effect-progress
   ;; The content damage a client reported for this frame's item, in device pixels
   #:draw-item-damage
   ;; Nodes
   #:scene-node
   #:node-parent
   #:node-x
   #:node-y
   #:node-position
   #:set-node-position
   #:set-node-size
   #:node-visible-p
   #:node-hit-test-p
   #:node-opacity
   #:node-scale-x
   #:node-scale-y
   #:node-width
   #:node-height
   #:node-raised
   #:tree-node
   #:node-children
   #:buffer-node
   #:make-buffer-node
   #:buffer-node-surface
   #:buffer-node-clip
   #:buffer-node-clip-radii
   #:rect-node
   #:make-rect-node
   #:rect-node-color
   #:rect-node-radius
   #:rect-node-thickness
   #:rect-node-blur
   #:shadow-node
   #:make-shadow-node
   #:shadow-node-colour
   #:shadow-node-radius
   #:shadow-node-blur
   #:image-node
   #:make-image-node
   #:image-node-octets
   #:image-node-source-size
   #:bitmap-node
   #:bitmap-node-octets
   #:bitmap-node-source-width
   #:bitmap-node-source-height
   #:snapshot-node
   #:make-snapshot-node
   #:make-mesh
   #:mesh-p
   #:mesh-columns
   #:mesh-rows
   #:mesh-points
   #:node-mesh
   #:node-clip-rect
   #:node-effect
   #:node-effect-progress
   #:buffer-drawable-p
   #:text-node
   #:make-text-node
   #:text-node-text
   #:text-node-colour
   #:text-node-font
   #:text-node-max-width
   #:text-node-raster
   ;; The built-in cursor
   #:+cursor-width+
   #:+cursor-height+
   #:make-cursor-image
   #:set-scene-cursor-image
   #:set-scene-cursor-shape-image))

(defpackage #:cf.grab
  (:use #:cl)
  (:local-nicknames (#:scene #:cf.scene)
                    (#:srv #:wayland.server))
  (:documentation
   "Grabs: an interaction that owns the pointer until it ends (docs/framework.md §5).

A grab is an object, not a modal flag, and it ends exactly once.  Move, resize and
popup are the three kinds here; move and resize are both started by a client's
validated xdg_toplevel request.

A grab knows about nodes and sizes and nothing about frames, seats or configure
events.  It reports those through two hooks: GRAB-CHANGED when the interaction
changed something that must be presented, and GRAB-RESIZE when the client should be
asked for a new size.  That split is what lets the package be tested with a scene and
no compositor at all.")
  (:export
   #:grab
   #:grab-node
   #:grab-owner
   #:grab-button-code
   #:grab-active-p
   #:grab-motion
   #:grab-button
   #:grab-key
   #:grab-changed
   #:grab-resize
   #:grab-ended
   #:grab-end
   #:move-grab
   #:begin-move-grab
   #:move-grab-start-x
   #:move-grab-start-y
   #:move-grab-origin-x
   #:move-grab-origin-y
   #:resize-grab
   #:begin-resize-grab
   #:resize-grab-edges
   #:resize-grab-anchor-right
   #:resize-grab-anchor-bottom
   #:grab-anchored
   #:place-anchored
   #:clamp-to-output
   #:clamp-node-to-output
   #:node-geometry
   #:resize-grab-max-size
   #:resize-grab-anchor-left
   #:resize-grab-anchor-top
   #:resize-grab-output-width
   #:resize-grab-output-height
   #:popup-grab
   #:begin-popup-grab
   #:popup-grab-popup
   #:popup-grab-swallowed
   #:move-grab-output-width
   #:move-grab-output-height
   #:resize-target-size
   #:resize-grab-requested-width
   #:resize-grab-requested-height
   #:resize-grab-seen-width
   #:resize-grab-seen-height
   #:+edge-top+
   #:+edge-bottom+
   #:+edge-left+
   #:+edge-right+))

(defpackage #:cf.keybindings
  (:use #:cl)
  (:documentation
   "Compositor keybindings, consulted before the focused client (docs/framework.md §5).

A binding is (modifiers, key name) -> a function, and a key a binding consumes never
reaches the client.  Matching is exact on the modifier mask at the moment of the
press, so a binding on Alt+Escape does not fire when Alt+Shift is held, which is what
makes a binding table predictable; a compositor that wants a binding to accept more
than one modifier set adds more bindings.")
  (:export
   #:keybinding
   #:keybinding-key
   #:keybinding-modifiers
   #:keybinding-function
   #:keybinding-description
   #:keybinding-table
   #:keybinding-table-bindings
   #:make-keybinding-table
   #:add-keybinding
   #:remove-keybinding
   #:binding-for
   #:dispatch-keybinding))

(defpackage #:cf.backend.headless.png
  (:use #:cl)
  (:documentation
   "PNG writing for readback: RGBA8, real CRC-32 and Adler-32, stored deflate blocks,
and one filter byte per scanline.

The smallest correct encoder, so a screenshot needs no compression library and no
external dependency, and any viewer and any test can read the result.  A screenshot is
a debugging artefact and a test fixture, not a compression benchmark: if PNG size ever
matters, a real deflate is a one-function change.")
  (:export #:write-png))

(defpackage #:cf.backend.drm
  (:use #:cl)
  (:local-nicknames (#:ffi #:wayland.ffi)
                    (#:render #:cf.render)
                    (#:pix #:cf.render.pixman)
                    (#:scene #:cf.scene))
  (:documentation
   "The DRM backend: a card, what is plugged into it, a mode, dumb buffers, and the
screen (docs/framework.md §2).

Two halves, cut where the kernel cuts them.  The first describes the card and changes
nothing on it: enumerating resources, connectors, encoders and CRTCs, picking a mode,
creating, mapping and exporting a dumb buffer, adding and removing a framebuffer.
All of that works on a card another process is presenting on, because none of it
scans anything out, which is what makes it safe to run as a probe.

The second half takes the screen: master, SETCRTC, page flips, atomic commits and
planes, and the events a flip is retired with, wrapped as a DRM-SCANOUT that saves the
CRTC's state when it opens and puts it back when it closes.  A card somebody else is
presenting on answers EBUSY to master, and that is the answer to respect rather than to
work around: taking the display is the caller's decision, and the caller has to keep
the state needed to give it back.

Each kernel call is a generic function in a small protocol, so a test can stand a
recording device in place of a card and see the arguments and the teardown order a real
card would have been given.")
  (:export
   ;; Conditions
   #:drm-error
   #:drm-error-operation
   #:drm-error-errno
   #:drm-error-path
   #:drm-error-not-master-p
   ;; The device
   #:drm-device
   #:open-drm-device
   #:open-drm-device-from-fd
   #:close-drm-device
   #:drm-device-open-p
   #:atomic-set
   #:format-atomic-commit-trail
   #:*atomic-commit-trail*
   #:*atomic-commit-watching*
   #:note-atomic-property
   #:drm-descriptor-open-p
   #:drm-device-path
   #:drm-device-number
   #:drm-render-node-path
   #:drm-render-node-number
   #:drm-device-fd
   #:drm-device-driver-name
   #:drm-device-version
   #:drm-device-version-major
   #:drm-device-version-minor
   #:drm-device-version-patchlevel
   #:drm-device-master-p
   #:drm-device-capabilities
   #:drm-device-flips
   #:drm-device-paths
   #:drm-driver-at
   ;; What the card says about itself
   #:drm-inventory
   #:drm-inventory-driver-name
   #:drm-inventory-driver-version
   #:drm-inventory-crtcs
   #:drm-inventory-connectors
   #:drm-inventory-encoders
   #:drm-inventory-framebuffers
   #:drm-inventory-min-width
   #:drm-inventory-max-width
   #:drm-inventory-min-height
   #:drm-inventory-max-height
   #:drm-inventory-connector
   #:drm-inventory-crtc
   #:drm-inventory-encoder
   #:drm-inventory-connected-connectors
   #:drm-mode
   #:drm-mode-name
   #:drm-mode-clock
   #:drm-mode-hdisplay
   #:drm-mode-hsync-start
   #:drm-mode-hsync-end
   #:drm-mode-htotal
   #:drm-mode-hskew
   #:drm-mode-vdisplay
   #:drm-mode-vsync-start
   #:drm-mode-vsync-end
   #:drm-mode-vtotal
   #:drm-mode-vscan
   #:drm-mode-vrefresh
   #:drm-mode-flags
   #:drm-mode-type
   #:drm-mode-refresh
   #:drm-mode-refresh-milli-hz
   #:drm-mode-preferred-p
   #:drm-mode-better-p
   #:drm-connection-status
   #:drm-connector
   #:drm-connector-id
   #:drm-connector-name
   #:drm-connector-type
   #:drm-connector-type-id
   #:drm-connector-status
   #:drm-connector-connected-p
   #:drm-connector-status-string
   #:drm-connector-mm-width
   #:drm-connector-mm-height
   #:drm-connector-encoder-id
   #:drm-connector-modes
   #:drm-connector-encoders
   #:drm-connector-preferred-mode
   #:drm-connector-type-name
   #:drm-connector-hotplug-key
   #:drm-inventory-hotplug-key
   #:drm-hotplug-key
   #:drm-pick-mode
   #:drm-encoder
   #:drm-encoder-id
   #:drm-encoder-type
   #:drm-encoder-crtc-id
   #:drm-encoder-possible-crtcs
   #:drm-encoder-possible-clones
   #:drm-crtc
   #:drm-crtc-id
   #:drm-crtc-buffer-id
   #:drm-crtc-x
   #:drm-crtc-y
   #:drm-crtc-width
   #:drm-crtc-height
   #:drm-crtc-mode-valid-p
   #:drm-crtc-mode
   ;; Dumb buffers
   #:dumb-buffer
   #:dumb-buffer-device
   #:dumb-buffer-width
   #:dumb-buffer-height
   #:dumb-buffer-bits-per-pixel
   #:dumb-buffer-handle
   #:dumb-buffer-pitch
   #:dumb-buffer-size
   #:dumb-buffer-mapping
   #:dumb-buffer-framebuffer-id
   #:dumb-buffer-fourcc
   #:dumb-buffer-dmabuf-fd
   #:drm-unexport-dmabuf
   #:drm-export-dmabuf
   #:dumb-buffer-mapped-p
   #:dumb-buffer-framebuffer-p
   #:dumb-buffer-minimum-size
   #:dumb-buffer-pointer
   #:dumb-buffer-pixel
   #:dumb-buffer-octets
   #:dumb-buffer-depth
   #:drm-create-dumb
   #:drm-map-dumb
   #:drm-unmap-dumb
   #:drm-add-framebuffer
   #:drm-add-framebuffer2
   #:drm-fb2-flags
   #:+drm-mode-fb-modifiers+
   #:drm-format-supported-p
   #:drm-parse-in-formats
   #:drm-plane-in-formats
   #:drm-property-blob-octets
   #:+drm-format-mod-invalid+
   #:drm-import-dmabuf
   #:drm-release-dmabuf-import
   ;; Synchronization objects: explicit sync's kernel calls
   #:drm-syncobj-timeline-supported-p
   #:drm-syncobj-create
   #:drm-syncobj-export-fd
   #:drm-syncobj-import-timeline
   #:drm-syncobj-destroy-timeline
   #:drm-syncobj-timeline-wait
   #:drm-syncobj-timeline-signal
   #:drm-syncobj-timeout-nsec
   #:+cap-syncobj+
   #:+cap-syncobj-timeline+
   #:+drm-format-mod-linear+
   #:drm-remove-framebuffer
   #:drm-destroy-dumb
   #:drm-inventory
   #:drm-claim-dumb
   #:drm-map-dumb-memory
   #:drm-unmap-dumb-memory
   #:drm-allocate-framebuffer
   #:drm-release-framebuffer
   #:drm-release-dumb
   #:+dumb-buffer-bits-per-pixel+
   #:+dumb-buffer-depth+
   #:+mode-type-preferred+
   ;; The screen
   #:drm-take-master
   #:drm-drop-master
   #:drm-refresh-master
   #:drm-crtc-state
   #:drm-crtc-connectors
   #:drm-set-mode
   #:drm-restore-crtc
   #:drm-page-flip
   #:drm-await-flip
   #:drm-next-event
   #:drm-virtual-driver-p
   #:drm-connector-crtcs
   #:drm-scanout-crtc
   #:drm-scanout
   #:drm-open-scanout
   #:drm-close-scanout
   #:drm-scanout-device
   #:drm-scanout-crtc-id
   #:drm-scanout-connector
   #:drm-scanout-mode
   #:drm-scanout-buffers
   #:drm-scanout-saved-state
   #:drm-scanout-saved-connectors
   #:drm-scanout-front
   #:drm-scanout-frames
   #:drm-scanout-master-p
   #:drm-scanout-restored-state
   #:drm-scanout-descriptor-closed
   #:drm-connector-current-crtc
   #:drm-scanout-in-formats
   #:drm-scanout-present-framebuffer
   #:drm-scanout-modifiers
   #:drm-scanout-master-loss
   #:drm-scanout-release-refusals
   #:drm-scanout-last-event
   #:drm-scanout-open-p
   #:drm-scanout-width
   #:drm-scanout-height
   #:drm-scanout-buffer
   #:drm-scanout-buffer-count
   #:drm-scanout-next-buffer
   #:drm-scanout-present
   #:drm-scanout-present-next
   #:drm-scanout-adaptive-sync-p
   #:drm-scanout-adaptive-sync-note
   #:drm-scanout-set-adaptive-sync
   #:drm-scanout-async-flip-available-p
   #:drm-vrr-property
   ;; Atomic KMS: properties, planes, and the pointer on a plane
   #:drm-device-atomic-p
   #:drm-atomic-available-p
   #:drm-forget-properties
   #:drm-object-properties
   #:drm-property-table
   #:drm-property-id
   #:drm-property-value
   #:drm-property-names
   #:drm-property-description
   #:drm-property-enum-value
   #:drm-plane
   #:drm-plane-id
   #:drm-plane-type
   #:drm-plane-possible-crtcs
   #:drm-plane-formats
   #:drm-plane-crtc-id
   #:drm-plane-fb-id
   #:drm-planes
   #:drm-plane-for-crtc
   #:drm-plane-type-keyword
   #:drm-fixed-16-16
   #:drm-atomic-request
   #:atomic-set
   #:atomic-set-connector
   #:atomic-set-crtc
   #:atomic-set-plane
   #:atomic-set-plane-rect
   #:atomic-commit
   #:drm-mode-blob
   #:drm-destroy-blob
   #:drm-atomic-set-mode
   #:drm-atomic-page-flip
   #:+atomic-test-only+
   #:+atomic-nonblock+
   #:+atomic-allow-modeset+
   #:+client-cap-atomic+
   #:+client-cap-universal-planes+
   #:+plane-type-overlay+
   #:+plane-type-primary+
   #:+plane-type-cursor+
   #:+cap-cursor-width+
   #:+cap-cursor-height+
   #:+drm-mode-object-crtc+
   #:+drm-mode-object-connector+
   #:+drm-mode-object-plane+
   #:drm-scanout-atomic-p
   #:drm-set-crtc-active
   #:drm-scanout-atomic-note
   #:drm-scanout-plane
   #:drm-scanout-cursor-plane
   #:drm-scanout-cursor-buffer
   #:drm-scanout-cursor-available-p
   #:drm-scanout-cursor-size
   #:drm-scanout-cursor-picture-max
   #:drm-scanout-cursor-buffer-changes
   #:drm-scanout-cursor-commit-seconds
   #:drm-scanout-cursor-commit-max-seconds
   #:drm-scanout-cursor-slow-commits
   #:drm-note-cursor-commit-time
   #:format-cursor-commit-wait
   #:format-cursor-legacy-refusal
   #:drm-scanout-set-cursor-bo
   #:drm-scanout-move-cursor
   #:drm-scanout-commit-cursor-atomic
   #:drm-cursor-hide-atomic
   #:drm-scanout-forget-cursor-screen
   #:drm-scanout-cursor-legacy-handle
   #:drm-scanout-cursor-legacy-width
   #:drm-scanout-cursor-legacy-height
   #:drm-scanout-cursor-legacy-x
   #:drm-scanout-cursor-legacy-y
   #:drm-scanout-cursor-legacy-failed-p
   #:drm-scanout-cursor-legacy-failure
   #:+cursor-commit-slow-seconds+
   #:drm-scanout-cursor-uploads
   #:drm-scanout-cursor-moves
   #:drm-scanout-cursor-shown-p
   #:drm-scanout-cursor-probed-p
   #:drm-scanout-cursor-written-width
   #:drm-scanout-cursor-written-height
   #:drm-scanout-cursor-cleared-p
   #:drm-scanout-cursor-clears
   #:drm-clear-cursor-buffer
   #:drm-note-cursor-image
   #:format-cursor-bisection
   #:format-cursor-sweep
   #:format-cursor-size-sweep
   #:format-cursor-scale-probe
   #:drm-cursor-plane-rect
   #:drm-cursor-buffer-fits-p
   #:drm-cursor-commit-picture
   #:drm-cursor-picture-size
   #:drm-cursor-capability-size
   #:+cursor-picture-floor+
   #:drm-scanout-ensure-cursor-picture
   #:drm-scanout-ensure-cursor-buffer
   #:drm-scanout-upload-cursor
   #:drm-scanout-upload-cursor-rows
   #:drm-scanout-commit-cursor
   #:drm-scanout-commit-cursor-framebuffer
   #:drm-scanout-hide-cursor
   #:drm-scanout-target
   #:drm-scanout-render
   ;; The kernel-call protocol
   #:drm-program-crtc
   #:drm-queue-page-flip
   #:drm-query-master
   #:drm-request-master
   #:drm-release-master
   #:drm-read-events
   #:drm-claim-dumb
   #:drm-map-dumb-memory
   #:drm-unmap-dumb-memory
   #:drm-allocate-framebuffer
   #:drm-release-framebuffer
   #:drm-release-dumb
   ;; Events and modes as the kernel spells them
   #:parse-drm-events
   #:drm-event-type
   #:write-mode-info
   ;; The CFFI struct SETCRTC is given a mode in; callers allocate one of these
   #:drm-mode-info
   #:read-mode-info
   #:+event-vblank+
   #:+event-flip-complete+
   #:+page-flip-event+
   ;; The kernel's own view of the card, through sysfs
   #:drm-sysfs-cards
   #:drm-sysfs-state
   #:drm-sysfs-driver-name))

(defpackage #:cf.syncobj
  (:use #:cl)
  (:local-nicknames (#:drm #:cf.backend.drm)
                    (#:render #:cf.render)
                    (#:srv #:wayland.server))
  (:documentation
   "Explicit synchronization's framework half: linux-drm-syncobj-v1 over DRM.

The protocol state machine lives in cl-wayland-server/src/sync-drm.lisp.  This
module binds its four backend generics to the DRM device's syncobj calls, marks
linux-dmabuf buffers as supporting explicit sync, and decides when a session
advertises wp_linux_drm_syncobj_manager_v1: only when the renderer already
offers linux-dmabuf (or the buffer type is unsupported and the global would
promise nothing) and the card advertises timeline syncobjs.  A headless or
nested session without a DRM descriptor does not advertise it.")
  (:export
   #:drm-syncobj-backend
   #:make-drm-syncobj-backend
   #:drm-syncobj-backend-device
   #:drm-syncobj-backend-device-function
   #:drm-syncobj-backend-current-device
   #:drm-syncobj-handle
   #:make-drm-syncobj-handle
   #:drm-syncobj-handle-p
   #:drm-syncobj-handle-device
   #:drm-syncobj-handle-handle
   #:ensure-syncobj-global
   #:display-offers-interface-p))

(defpackage #:cf.session
  (:use #:cl)
  (:local-nicknames (#:ffi #:wayland.ffi)
                    (#:srv #:wayland.server))
  (:documentation
   "The seat, through libseat (docs/framework.md §2).

A seat is an availability subscription, not a file.  logind or seatd calls enable_seat
and disable_seat, every device fd it handed out may be revoked when the VT goes away,
and a disable has to be acknowledged.  SESSION is that state machine.

The order is: close our devices, acknowledge the disable, then call the compositor's
hooks, so the compositor's state and the kernel's agree at every point in between.
The fd belongs to the connection rather than to a device, and dispatching on it is what
runs the callbacks, which is why OPEN-SESSION dispatches once before it returns.

The eight generics at the bottom of the module are the calls that need a real seat, so
a test can stand a recording session in their place.")
  (:export
   ;; Conditions
   #:session-error
   #:session-error-operation
   #:session-error-errno
   #:session-error-path
   #:session-not-enabled
   ;; The session
   #:session
   #:session-id
   #:session-name
   #:session-seat-name
   #:session-state
   #:session-state-string
   #:session-fd
   #:session-seat-pointer
   #:session-devices
   #:session-device-paths
   #:session-open-device-count
   #:session-enabled-p
   #:session-disabled-p
   #:session-closed-p
   #:session-enable-count
   #:session-disable-count
   #:session-dispatch-count
   #:session-failed-closes
   #:session-callback-errors
   #:session-on-enabled
   #:session-on-disabled
   ;; What a compositor does with it
   #:open-session
   #:add-session-enable-hook
   #:add-session-disable-hook
   #:remove-session-enable-hook
   #:remove-session-disable-hook
   #:close-session
   #:dispatch-session
   #:open-session-device
   #:close-session-device
   #:close-all-session-devices
   #:switch-session-to
   ;; The state machine, for tests and for a fake seat
   #:note-seat-enabled
   #:note-seat-disabled
   ;; The eight calls that need a real seat
   #:%open-seat
   #:%close-seat
   #:%acknowledge-disable
   #:%open-device
   #:%close-device
   #:%dispatch
   #:%switch-session
   #:%seat-fd))

(defpackage #:cf.backend.libinput
  (:use #:cl)
  (:local-nicknames (#:ffi #:wayland.ffi)
                    (#:input #:cf.input)
                    (#:session #:cf.session)
                    (#:reactor #:wayland.reactor)
                    (#:srv #:wayland.server))
  (:documentation
   "Devices into events, events into the seat (docs/framework.md §2).

libinput owns the heuristics and hands back one flat stream of events.  This package
translates them into what the seat wants -- keysym names, output coordinates, named
buttons -- and keeps the state that translation needs: where the pointer is and which
devices are open.  libinput calls back for a descriptor, which is where cf.session
plugs in, and it signals readiness on a pollable fd that has to be dispatched before
any event can be read.

The pure half -- classification, pointer accumulation, clamping, key naming -- is what
the unit tests drive; the context and the event pointers are the C half.  The legacy
LIBINPUT_EVENT_POINTER_AXIS is left undecoded because every scroll also arrives as a
SCROLL_* event, so reading both would scroll twice as fast as the finger moved.")
  (:export
   #:input-error
   #:input-error-operation
   #:input-error-detail
   #:input-driver
   #:input-driver-id
   #:input-driver-session
   #:input-driver-width
   #:input-driver-height
   #:input-driver-pointer-x
   #:input-driver-pointer-y
   #:input-driver-devices
   #:input-driver-device-names
   #:input-driver-event-count
   #:input-driver-key-count
   #:input-driver-motion-count
   #:input-driver-button-count
   #:input-driver-axis-count
   #:input-driver-gesture-count
   #:input-driver-tablet-tool-count
   #:input-driver-tablet-pad-count
   #:input-driver-ignored-count
   #:input-driver-unknown-key-count
   #:input-driver-device-added-count
   #:input-driver-device-removed-count
   #:input-driver-config-applied-count
   #:input-driver-open-count
   #:input-driver-open-fds
   #:input-driver-suspended-p
   #:input-driver-callback-errors
   #:input-driver-source
   #:input-driver-sink
   #:make-input-driver
   #:open-input
   #:close-input
   #:start-input
   #:stop-input
   #:suspend-input
   #:resume-input
   #:input-driver-open-fds
   #:suspend-input
   #:resume-input
   #:poll-input
   #:add-input-device
   #:input-fd
   #:compositor-sink
   #:deliver
   #:apply-raw-event
   #:read-event
   #:handle-event
   #:raw-event
   #:make-raw-event
   #:raw-event-type
   #:raw-event-kind
   #:raw-event-key
   #:raw-event-key-state
   #:raw-event-dx
   #:raw-event-dy
   #:raw-event-fingers
   #:raw-event-time
   #:raw-event-cancelled
   #:raw-event-scale
   #:raw-event-rotation
   #:raw-event-absolute-x
   #:raw-event-absolute-y
   #:raw-event-button
   #:raw-event-button-state
   #:raw-event-axis
   #:raw-event-value
   #:raw-event-device
   #:raw-event-tool
   #:raw-event-changed
   #:raw-event-proximity
   #:raw-event-tip
   #:raw-event-tool-button
   #:raw-event-tool-button-state
   #:raw-event-pressure
   #:raw-event-distance
   #:raw-event-tilt-x
   #:raw-event-tilt-y
   #:raw-event-slider
   #:raw-event-wheel-degrees
   #:raw-event-wheel-clicks
   #:raw-event-pad-button
   #:raw-event-pad-button-state
   #:raw-event-ring-number
   #:raw-event-ring-position
   #:raw-event-ring-source
   #:raw-event-strip-number
   #:raw-event-strip-position
   #:raw-event-strip-source
   #:raw-event-pad-key
   #:raw-event-pad-key-state
   #:raw-event-dial-number
   #:raw-event-dial-delta
   #:raw-event-pad-mode
   #:raw-event-pad-mode-group
   #:event-kind
   #:button-name
   #:key-state-keyword
   #:button-state-keyword
   #:gesture-of-event-kind
   #:axis-keyword
   #:tablet-tool-type-keyword
   #:tablet-pad-source-keyword
   #:clamp-coordinate
   #:accumulate-pointer
   #:natural-scroll-p
   #:accel-profile-mask
   #:driver-pointer-settings
   #:device-pointer-caps
   #:apply-device-pointer-settings
   #:apply-pointer-settings
   #:refresh-pointer-settings
   #:set-pointer-settings
   #:input-driver-device-pointers
   #:+event-device-added+
   #:+event-device-removed+
   #:+event-keyboard-key+
   #:+event-pointer-motion+
   #:+event-pointer-button+
   #:+event-pointer-scroll-wheel+
   #:+event-pointer-scroll-finger+
   #:+event-pointer-scroll-continuous+
   #:+event-gesture-swipe-begin+
   #:+event-gesture-swipe-update+
   #:+event-gesture-swipe-end+
   #:+event-gesture-pinch-begin+
   #:+event-gesture-pinch-update+
   #:+event-gesture-pinch-end+
   #:+event-gesture-hold-begin+
   #:+event-gesture-hold-end+
   #:+event-tablet-tool-axis+
   #:+event-tablet-tool-proximity+
   #:+event-tablet-tool-tip+
   #:+event-tablet-tool-button+
   #:+event-tablet-pad-button+
   #:+event-tablet-pad-ring+
   #:+event-tablet-pad-strip+
   #:+event-tablet-pad-key+
   #:+event-tablet-pad-dial+
   #:+cap-keyboard+
   #:+cap-pointer+
   #:+cap-touch+
   #:+cap-tablet-tool+
   #:+cap-tablet-pad+
   #:+cap-gesture+
   #:+accel-profile-flat+
   #:+accel-profile-adaptive+))

(defpackage #:cf.backend.xcursor
  (:use #:cl)
  (:documentation
   "Reading X cursor theme files, and resizing a cursor picture (docs/framework.md §2).

An Xcursor file is a container of one picture at several sizes.  This package turns the
one size a caller asks for into the premultiplied ARGB8888 octets the scene's cursor
wants, and finds the file for a name in a theme on disk.  Nothing here touches the
display: a cursor picture is data, so the whole of it is unit-tested against files the
tests write.")
  (:export
   #:xcursor-error
   #:xcursor-error-path
   #:xcursor-error-detail
   #:cursor-image
   #:cursor-image-nominal
   #:cursor-image-width
   #:cursor-image-height
   #:cursor-image-hotspot-x
   #:cursor-image-hotspot-y
   #:cursor-image-octets
   #:read-xcursor-file
   #:choose-cursor-image
   #:xcursor-file-image
   #:scale-cursor-image
   #:cursor-theme-directories
   #:cursor-theme-file))

(defpackage #:cf.dbus
  (:use #:cl)
  (:local-nicknames (#:ffi #:wayland.ffi)
                    (#:wire #:wayland.wire))
  (:documentation
   "The D-Bus wire protocol, as much of it as a session monitor needs.

A message is a header of fields, 8-byte padding, and a body; encoding is one writer
whose alignments are taken from the message's own start, and decoding is one reader over
one complete message.  A CONNECTION adds the socket, the EXTERNAL handshake, serial
matching for replies, and the input buffer that turns reads into whole messages.

Only little-endian, the four message types and the argument types a logind subscription
uses are implemented; anything else raises DBUS-ERROR naming it.")
  (:export
   ;; conditions
   #:dbus-error
   #:dbus-error-operation
   #:dbus-error-detail
   #:dbus-connection-error
   #:dbus-connection-closed
   #:dbus-call-error
   #:dbus-call-error-name
   #:dbus-call-error-message
   ;; message types, the values a header carries
   #:+method-call+
   #:+method-return+
   #:+error-message+
   #:+signal-message+
   ;; encoding and decoding
   #:encode-message
   #:decode-message
   #:dbus-message
   #:message-type
   #:message-flags
   #:message-serial
   #:message-fields
   #:message-field
   #:message-path
   #:message-interface
   #:message-member
   #:message-error-name
   #:message-reply-serial
   #:message-destination
   #:message-sender
   #:message-signature
   #:message-fds
   #:message-reader
   #:message-body-start
   #:message-body-end
   #:message-error-text
   #:message-reference
   ;; arguments
   #:reader-string
   #:reader-signature
   #:reader-uint32
   #:reader-boolean
   #:reader-fd
   ;; the connection
   #:dbus-connection
   #:connection-fd
   #:connection-unique-name
   #:connection-unix-fd-p
   #:next-serial
   #:send-octets
   #:drain-messages
   #:next-message
   #:call
   #:add-match
   #:authenticate
   #:connect
   #:connect-fd
   #:disconnect
   #:system-bus-address
   #:*system-bus-address*
   #:parse-address))

(defpackage #:cf.backend.headless
  (:use #:cl)
  (:local-nicknames (#:render #:cf.render)
                    (#:pix #:cf.render.pixman)
                    (#:png #:cf.backend.headless.png)
                    (#:input #:cf.input)
                    (#:scene #:cf.scene)
                    (#:grab #:cf.grab)
                    (#:kb #:cf.keybindings)
                    (#:dmabuf #:cf.dmabuf)
                    (#:srv #:wayland.server)
                    (#:dbus #:cf.dbus)
                    (#:ffi #:wayland.ffi)
                    (#:reactor #:wayland.reactor))
  (:import-from #:wayland
                #:wl-surface.enter
                #:wl-surface.leave
                #:wl-output.geometry
                #:wl-output.mode
                #:wl-output.scale
                #:wl-output.name
                #:wl-output.description
                #:wl-output.done)
  (:import-from #:cf.render
                #:target-octets-copy)
  ;; The layer shell's anchor bits, so the placement arithmetic names the protocol's
  ;; own values rather than four magic numbers.
  (:import-from #:wlr-layer-shell-unstable-v1
                #:+zwlr-layer-surface-v1-anchor-top+
                #:+zwlr-layer-surface-v1-anchor-bottom+
                #:+zwlr-layer-surface-v1-anchor-left+
                #:+zwlr-layer-surface-v1-anchor-right+)
  (:documentation
   "The headless backend: an in-memory target of a configured size, an idle-driven
frame clock, and the readback a golden test needs
(docs/memory-and-rendering.md §8.1).

CF-COMPOSITOR is a whole compositor, not just an output: it owns the display, the
globals, the scene, the seat and the frame loop.  A commit marks it dirty and one
render happens at the end of that reactor cycle, which is the presented moment for
frame callbacks.  A real output clock would replace the idle without changing the
renderer or the surfaces.

FRAME-PIXEL and FRAME-OCTETS read the target back and WRITE-FRAME-PNG writes it out;
the INJECT-* calls stand in for an input device.")
  (:export
   #:headless-compositor
   #:make-headless-compositor
   #:request-frame
   #:render-frame
   #:frame-pixel
   #:target-octets-copy
   #:compositor-display
   #:compositor-width
   #:compositor-height
   #:compositor-scale
   #:compositor-device-width
   #:compositor-device-height
   #:invalidate-output
   #:output-damage-bounds
   #:compositor-frame-change
   #:compositor-frame-copy
   #:compositor-frame-repairer
   #:compositor-client-damage
   #:compositor-client-damage-region
   #:compositor-draw-ms
   #:compositor-renderer
   #:compositor-background-bounds
   #:compositor-partial-frame-count
   #:compositor-presented-count
   #:frame-pixel-device
   #:frame-octets
   #:resize-compositor
   #:resize-output
   #:set-output-scale
   #:add-output-global
   #:remove-output-global
   #:make-headless-output
   #:update-output-events
   #:headless-output
   #:compositor-outputs
   #:compositor-primary-output
   #:output-compositor
   #:output-global
   #:output-name
   #:output-description
   #:output-color-description
   #:set-output-color-description
   #:output-adaptive-sync-p
   #:set-output-adaptive-sync
   #:output-adaptive-sync-hook
   #:output-frame-tearing-p
   #:output-vertical-retrace-p
   #:output-x
   #:output-y
   #:output-width
   #:output-height
   #:output-scale
   #:output-target
   #:output-last-items
   #:output-frame-history-p
   #:output-frame-preparer
   #:output-frame-presenter
   #:output-frame-repairer
   #:output-power-hook
   #:output-prepared-p
   #:output-damage-region
   #:output-usable-area
   #:output-placement-x
   #:output-placement-y
   #:output-resources
   #:output-primary-p
   #:output-device-width
   #:output-device-height
   #:output-device-rect
   #:output-contains-p
   #:output-at
   #:output-client-resource
   #:surface-output
   #:surface-entered-outputs
   #:surface-reaches-output-p
   #:surface-outputs
   #:enter-surface
   #:sync-surface-outputs
   #:surface-output-of
   #:output-for-new-window
   #:cf-output-state
   #:render-output-frame
   #:compositor-surfaces
   #:compositor-shells
   #:compositor-seat
   #:compositor-modifiers
   #:compositor-scene
   #:compositor-cursor-x
   #:compositor-cursor-y
   #:seat-pointer-cursor-image
   #:cursor-shape-image
   #:cursor-shape-image-for
   #:sync-cursor-image
   #:sync-hardware-cursor
   #:compositor-cursor-visible-p
   #:compositor-cursor-mover
   #:compositor-cursor-plane-p
   #:compositor-placement-x
   #:compositor-placement-y
   #:ensure-scene-node
   #:on-new-toplevel
   #:on-new-layer-surface
   #:initial-window-size
   #:on-new-popup
   #:on-new-lock-surface
   #:on-new-subsurface
   #:hide-session-for-lock
   #:show-session-after-unlock
   #:forget-lock-surfaces
   #:lock-surface-p
   #:lock-surface-node-visible-p
   #:compositor-session-lock
   #:compositor-locked-p
   #:compositor-session-lock-background
   #:compositor-blank-background
   #:compositor-idle-timeout
   #:compositor-idle-blank-timeout
   #:compositor-idle-since
   #:compositor-idle-blanked-p
   #:compositor-idle-lock-requested-p
   #:compositor-lock-restore-focus
   #:set-idle-policy
   #:idle-tick
   #:lock-session
   #:note-input-activity
   #:request-session-lock
   #:blank-outputs
   #:unblank-outputs
   ;; logind: the session's own sleep and lock signals
   #:logind-monitor
   #:logind-monitor-connection
   #:logind-monitor-compositor
   #:logind-monitor-session-path
   #:logind-monitor-disabled-p
   #:logind-monitor-inhibit-fd
   #:logind-monitor-sleep-held-until
   #:open-logind-monitor
   #:poll-logind-monitor
   #:close-logind-monitor
   #:release-sleep-inhibitor
   #:*sleep-inhibitor-grace-seconds*
   #:prepare-for-sleep
   #:logind-session-lock-requested
   #:logind-session-unlock-requested
   #:*logind-connector*
   #:arrange-layer-surfaces
   #:effective-layer
   #:effective-exclusive-zone
   #:layer-surface-hidden-p
   #:usable-area-changed
   #:compositor-usable-area
   #:layer-surface-placement
   #:layer-usable-area
   #:layer-surface-exclusive-edge
   #:stack-layer-surface
   #:shell-takes-keyboard-focus
   #:layer-exclusive-focus-held-p
   #:idle-inhibited-p
   #:on-surface-commit
   #:on-surface-pruned
   #:raise-window-with-popups
   #:sync-popup-positions
   #:popup-parent-geometry
   #:popup-compositor
   #:surface-compositor
   #:surface-under-cursor
   #:update-pointer
   #:on-pointer-button
   #:on-pointer-axis
   #:on-pointer-motion
   #:window-node-p
   #:surface-scene-node
   #:surface-ever-mapped-p
   #:snapshot-window
   #:surface-pointer-image-p
   #:compositor-grab
   #:compositor-focus-stack
   #:compositor-keybindings
   #:compositor-consumed-keys
   #:compositor-switcher
   #:compositor-input-method-contexts
   #:window-title
   #:switcher-key
   #:switcher-pointer-press
   #:focusable-window-p
   #:start-grab
   #:end-active-grab
   #:add-keybinding
   #:remove-keybinding
   #:handle-key
   #:stop-compositor
   #:cycle-views
   #:focus-surface
   #:show-and-focus-surface
   #:focus-stack-cycle
   #:focus-stack-window
   #:inject-key
   #:inject-pointer-motion
   #:inject-pointer-leave
   #:inject-pointer-button
   #:inject-pointer-axis
   #:inject-pointer-gesture
   #:inject-tablet-add
   #:inject-tablet-remove
   #:inject-tablet-tool-add
   #:inject-tablet-tool-remove
   #:inject-tablet-pad-add
   #:inject-tablet-pad-remove
   #:inject-tablet-tool-proximity-in
   #:inject-tablet-tool-proximity-out
   #:inject-tablet-tool-motion
   #:inject-tablet-tool-pressure
   #:inject-tablet-tool-distance
   #:inject-tablet-tool-tilt
   #:inject-tablet-tool-rotation
   #:inject-tablet-tool-slider
   #:inject-tablet-tool-wheel
   #:inject-tablet-tool-down
   #:inject-tablet-tool-up
   #:inject-tablet-tool-button
   #:inject-tablet-tool-frame
   #:inject-tablet-pad-enter
   #:inject-tablet-pad-leave
   #:inject-tablet-pad-button
   #:inject-tablet-pad-ring
   #:inject-tablet-pad-ring-stop
   #:inject-tablet-pad-strip
   #:inject-tablet-pad-strip-stop
   #:inject-tablet-pad-dial
   #:inject-tablet-pad-mode-switch
   #:handle-tablet-input
   #:compositor-target
   #:compositor-frame-count
   #:compositor-frame-preparer
   #:compositor-output-power
   #:compositor-keymap
   #:compositor-effective-keymap
   #:install-keymap
   #:compositor-pointer-settings
   #:call-output-power
   #:compositor-frame-presenter
   #:compositor-dirty-p
   #:write-frame-png
   #:cf-surface
   #:cf-compositor
   #:cf-output
   #:cf-output-compositor
   #:cf-output-primary-p))

(defpackage #:cf.backend.vt
  (:use #:cl)
  (:local-nicknames (#:ffi #:wayland.ffi)
                    (#:drm #:cf.backend.drm)
                    (#:headless #:cf.backend.headless)
                    (#:session #:cf.session)
                    (#:render #:cf.render)
                    (#:pix #:cf.render.pixman)
                    (#:srv #:wayland.server)
                    (#:scene #:cf.scene)
                    (#:syncobj #:cf.syncobj))
  (:documentation
   "The card a seat hands out: a DRM output that lives through a VT switch
(docs/framework.md §2).

On a VT the compositor never opens /dev/dri itself: libseat opens the card on its
behalf, hands over a descriptor, and revokes it when the VT goes away.  VT-OUTPUT is
the thing that survives that.  It remembers which card, connector and mode it
programmed, opens the descriptor through the session, takes the screen with
DRM-OPEN-SCANOUT, and gives both back on a disable, so a compositor's whole VT story
is registering this object.

It does not own the reactor and does not draw: the frame loop and the renderer are the
compositor's, and DRM-SCANOUT-RENDER is what draws into the buffer.  It presents one
frame at a time, remembers what each buffer may still be trusted to hold, answers a
hotplug or a resume as a question a compositor asks, and can log a line per frame to
the console.")
  (:export
   #:vt-output-set-power
   #:*dpms-setter*
   ;; Which card is the screen
   #:choose-card
   #:card-has-a-screen-p
   #:virtual-card-p
   ;; The output
   #:vt-output
   #:open-vt-output
   #:close-vt-output
   #:enable-vt-output
   #:disable-vt-output
   #:vt-output-enabled-p
   #:vt-output-screen-p
   #:vt-output-session
   #:vt-output-path
   #:vt-output-device
   #:vt-output-scanout
   #:vt-output-renderer
   #:vt-output-connector-name
   #:vt-output-connector-explicit-p
   #:vt-output-connector-key
   #:vt-output-share-source
   #:vt-output-crtc-id
   #:vt-output-mode
   #:vt-output-width
   #:vt-output-height
   #:vt-output-enable-count
   #:vt-output-disable-count
   #:vt-output-hotplug-count
   #:vt-output-cursor-errors
   #:vt-output-lost-frames
   #:vt-direct-scanout-candidate
   #:vt-buffer-description
   #:vt-output-gpu-ms
   #:vt-direct-scanout-decision
   #:vt-output-scannable-formats
   #:vt-output-cursor-buffer
   #:vt-output-cursor-framebuffer
   #:vt-output-direct-buffer
   #:vt-output-direct-framebuffer
   #:vt-output-direct-frames
   #:vt-output-direct-p
   #:vt-output-direct-refusal
   #:vt-output-direct-refusals
   #:vt-output-direct-import-note
   #:vt-output-direct-refused
   #:vt-output-direct-retired
   #:vt-release-retired-framebuffers
   #:vt-output-screen-recoveries
   #:vt-output-screen-loss-note
   #:vt-output-reprogram-note
   #:vt-output-direct-layout
   #:vt-note-screen-loss
   #:vt-output-present-composited
   #:vt-recover-screen
   #:+screen-recovery-limit+
   #:vt-output-present-frame
   #:vt-output-adaptive-sync-p
   #:set-vt-output-adaptive-sync
   #:vt-output-adaptive-sync-note
   #:vt-output-seat-closed-count
   #:vt-output-present
   ;; Hotplug, as a question rather than an event
   #:pump-vt-hotplug
   #:set-vt-output-mode
   #:blank-vt-output
   ;; Resume, noticed from the two clocks
   #:pump-vt-resume
   #:resume-gap
   #:vt-output-resume-count
   #:vt-output-sleep-gap
   ;; Drawing, one frame at a time
   #:vt-output-frame-target
   #:vt-output-cursor-mover
   #:make-vt-frame-hooks
   #:install-vt-frame-hooks
   #:vt-frame-repair-region
   #:+vt-repair-copy-ceiling+
   #:render-vt-output
   #:present-vt-output
   ;; What each buffer may still be trusted to hold
   #:vt-buffer-repaint-region
   #:record-vt-frame-damage
   #:forget-vt-frame-history
   #:vt-output-frame-sequence
   #:vt-output-current-frame
   ;; One line per frame, for a flicker read from the console (TINYWL_FRAME_LOG)
   #:vt-output-frame-log
   #:format-vt-frame-line
   ;; The seam a test replaces: a descriptor into a card
   #:open-vt-device))

(defpackage #:cf.backend.nested
  (:use #:cl)
  (:local-nicknames (#:wc #:wayland.client)
                    (#:srv #:wayland.server)
                    (#:render #:cf.render)
                    (#:pix #:cf.render.pixman)
                    (#:input #:cf.input)
                    (#:headless #:cf.backend.headless)
                    (#:reactor #:wayland.reactor)
                    (#:ffi #:wayland.ffi))
  (:documentation
   "The nested backend: this compositor running as a client of another compositor
(docs/framework.md §2).

The nested output is a parent wl_surface with shm buffers; the nested input devices
are the parent's wl_pointer and wl_keyboard; the parent's frame callback is our frame
clock.

Nothing new is rendered here: a nested session is a headless compositor whose frame
destination is a wl_shm buffer in the parent, so the inner compositor draws into a
mapping this package owns and the presentation step is attach, damage and commit.  Each
buffer remembers the frame its pixels were brought up to date with and the damage it
owes, because a buffer that comes back after two frames cannot be repaired from the
last frame's comparison alone.

Input crosses the other way: a parent pointer or key event becomes an injection in this
compositor's coordinates and key names.  Modifier state is recomputed from this
compositor's own key table rather than copied from the parent's masks, because those
masks belong to the parent's keymap and this compositor's clients are sent its own.")
  (:export
   #:nested-backend
   ;; The card a seat hands out
   #:vt-output
   #:open-vt-output
   #:close-vt-output
   #:vt-output-width
   #:vt-output-height
   #:vt-output-scanout
   #:vt-output-renderer
   #:vt-output-device
   #:make-vt-frame-hooks
   #:install-vt-frame-hooks
   #:vt-frame-repair-region
   #:start-nested
   #:stop-nested
   #:run-nested
   #:nested-dispatch
   #:nested-display
   #:nested-compositor
   #:nested-parent-compositor
   #:nested-surface
   #:nested-width
   #:nested-height
   #:nested-seat
   #:nested-seat-name
   #:nested-pointer
   #:nested-keyboard
   #:nested-wm-base
   #:nested-xdg-surface
   #:nested-toplevel
   #:nested-configured-p
   #:nested-mapped-p
   #:nested-awaiting-frame-p
   #:nested-closing-p
   #:nested-frame-count
   #:nested-pointer-event-count
   #:nested-key-count
   #:nested-parent-keymap-size))

(defpackage #:cf.switcher
  (:use #:cl)
  (:local-nicknames (#:scene #:cf.scene)
                    (#:font #:cf.font)
                    (#:headless #:cf.backend.headless)
                    (#:input #:cf.input)
                    (#:srv #:wayland.server))
  (:documentation
   "A visible Alt+Tab switcher: an overlay listing the focus stack, one row
highlighted, driven by keys held down (docs/framework.md §5).

The switcher is a view of the focus stack and a decision made at the end.  It touches
neither the stack nor the stacking order while it is open, and then makes one call --
focus and raise the row it was showing -- which is what FOCUS-STACK-CYCLE does, so the
visible and the invisible cycles agree.  It lives in the scene's overlay root, above
every window and below the cursor, never hit-tested, so no window policy has to learn
about it.

Each row is a snapshot of the window taken once when the overlay opens, because a live
thumbnail would depend on what the client happens to repaint and would not survive the
client going away mid-choice.  A compositor chooses the switcher by binding
START-SWITCHER; ADVANCE-SWITCHER lets its own policy move the selection.")
  (:export
   #:switcher
   #:start-switcher
   #:advance-switcher
   #:commit-switcher
   #:cancel-switcher
   #:switcher-open-p
   #:switcher-entries
   #:switcher-index
   #:switcher-selected
   #:switcher-titles
   #:switcher-snapshots
   #:switcher-layout
   #:thumbnail-size
   #:switcher-highlight
   #:switcher-modifier
   #:+switcher-panel-colour+
   #:+switcher-border-colour+
   #:+switcher-highlight-colour+
   #:+switcher-text-colour+
   #:+switcher-fallback-title+
   #:+switcher-thumbnail-width+
   #:+switcher-thumbnail-height+
   #:+switcher-thumbnail-gap+))

(defpackage #:cf
  (:nicknames #:cl-compositor-framework)
  (:import-from #:cf.backend.headless
                #:headless-compositor
                #:make-headless-compositor
                #:request-frame
                #:write-frame-png
                #:render-frame
                #:frame-pixel
                #:target-octets-copy
                #:compositor-display
                #:compositor-width
                #:compositor-height
                #:compositor-scale
                #:compositor-device-width
                #:compositor-device-height
                #:invalidate-output
                #:output-damage-bounds
                #:compositor-frame-change
                #:compositor-frame-copy
                #:compositor-frame-repairer
                #:compositor-client-damage
                #:compositor-client-damage-region
                #:compositor-renderer
                #:compositor-draw-ms
                #:compositor-background-bounds
                #:compositor-partial-frame-count
                #:compositor-presented-count
                #:frame-pixel-device
                #:frame-octets
                #:resize-compositor
                #:resize-output
                #:set-output-scale
                #:install-keymap
                #:compositor-keymap
                #:compositor-effective-keymap
                #:compositor-pointer-settings
                #:add-output-global
                #:remove-output-global
                #:make-headless-output
                #:update-output-events
                #:headless-output
                #:compositor-outputs
                #:compositor-primary-output
                #:output-compositor
                #:output-global
                #:output-name
                #:output-description
                #:output-color-description
                #:set-output-color-description
                #:output-adaptive-sync-p
                #:set-output-adaptive-sync
                #:output-adaptive-sync-hook
                #:output-frame-tearing-p
                #:output-vertical-retrace-p
                #:output-x
                #:output-y
                #:output-width
                #:output-height
                #:output-scale
                #:output-target
                #:output-last-items
                #:output-frame-history-p
                #:output-damage-region
                #:output-usable-area
                #:output-placement-x
                #:output-placement-y
                #:output-resources
                #:output-primary-p
                #:output-device-width
                #:output-device-height
                #:output-device-rect
                #:output-contains-p
                #:output-at
                #:output-client-resource
                #:surface-output
                #:surface-entered-outputs
                #:surface-reaches-output-p
                #:surface-outputs
                #:enter-surface
                #:sync-surface-outputs
                #:surface-output-of
                #:output-for-new-window
                #:cf-output-state
                #:render-output-frame
                #:compositor-surfaces
                #:compositor-shells
                #:compositor-seat
                #:compositor-modifiers
                #:compositor-scene
                #:compositor-cursor-x
                #:compositor-cursor-y
                #:seat-pointer-cursor-image
                #:cursor-shape-image
                #:cursor-shape-image-for
                #:sync-cursor-image
                #:compositor-cursor-visible-p
                #:compositor-cursor-mover
                #:compositor-cursor-plane-p
                #:sync-hardware-cursor
                #:compositor-placement-x
                #:compositor-placement-y
                #:ensure-scene-node
                #:on-new-toplevel
                #:on-new-layer-surface
                #:initial-window-size
                #:on-new-popup
                #:on-new-lock-surface
                #:hide-session-for-lock
                #:show-session-after-unlock
                #:forget-lock-surfaces
                #:lock-surface-p
                #:lock-surface-node-visible-p
                #:compositor-session-lock
                #:compositor-locked-p
                #:compositor-session-lock-background
                #:compositor-blank-background
                #:compositor-idle-timeout
                #:compositor-idle-blank-timeout
                #:compositor-idle-since
                #:compositor-idle-blanked-p
                #:compositor-idle-lock-requested-p
                #:compositor-lock-restore-focus
                #:set-idle-policy
                #:idle-tick
                #:lock-session
                #:note-input-activity
                #:request-session-lock
                #:blank-outputs
                #:unblank-outputs
                ;; logind: the session's own sleep and lock signals
                #:logind-monitor
                #:logind-monitor-connection
                #:logind-monitor-compositor
                #:logind-monitor-session-path
                #:logind-monitor-disabled-p
                #:logind-monitor-inhibit-fd
                #:logind-monitor-sleep-held-until
                #:open-logind-monitor
                #:poll-logind-monitor
                #:close-logind-monitor
                #:release-sleep-inhibitor
                #:*sleep-inhibitor-grace-seconds*
                #:prepare-for-sleep
                #:logind-session-lock-requested
                #:logind-session-unlock-requested
   #:*logind-connector*
                #:arrange-layer-surfaces
                #:effective-layer
                #:effective-exclusive-zone
                #:layer-surface-hidden-p
                #:usable-area-changed
                #:compositor-usable-area
                #:layer-surface-placement
                #:layer-usable-area
                #:layer-surface-exclusive-edge
                #:stack-layer-surface
                #:shell-takes-keyboard-focus
                #:layer-exclusive-focus-held-p
                #:idle-inhibited-p
                #:on-surface-commit
                #:on-surface-pruned
                #:raise-window-with-popups
                #:sync-popup-positions
                #:popup-parent-geometry
                #:popup-compositor
                #:surface-compositor
                #:surface-under-cursor
                #:update-pointer
                #:on-pointer-button
                #:on-pointer-axis
                #:on-pointer-motion
                #:window-node-p
                #:surface-scene-node
                #:surface-ever-mapped-p
                #:snapshot-window
                #:compositor-grab
                #:compositor-focus-stack
                #:compositor-keybindings
                #:compositor-consumed-keys
                #:compositor-switcher
                #:compositor-input-method-contexts
                #:window-title
                #:focusable-window-p
                #:switcher-key
                #:switcher-pointer-press
                #:start-grab
                #:end-active-grab
                #:add-keybinding
                #:remove-keybinding
                #:handle-key
                #:stop-compositor
                #:cycle-views
                #:focus-surface
                #:show-and-focus-surface
                #:focus-stack-cycle
                #:focus-stack-window
                #:inject-key
                #:inject-pointer-motion
                #:inject-pointer-leave
                #:inject-pointer-button
                #:inject-pointer-axis
                #:inject-pointer-gesture
                #:inject-tablet-add
                #:inject-tablet-remove
                #:inject-tablet-tool-add
                #:inject-tablet-tool-remove
                #:inject-tablet-pad-add
                #:inject-tablet-pad-remove
                #:inject-tablet-tool-proximity-in
                #:inject-tablet-tool-proximity-out
                #:inject-tablet-tool-motion
                #:inject-tablet-tool-pressure
                #:inject-tablet-tool-distance
                #:inject-tablet-tool-tilt
                #:inject-tablet-tool-rotation
                #:inject-tablet-tool-slider
                #:inject-tablet-tool-wheel
                #:inject-tablet-tool-down
                #:inject-tablet-tool-up
                #:inject-tablet-tool-button
                #:inject-tablet-tool-frame
                #:inject-tablet-pad-enter
                #:inject-tablet-pad-leave
                #:inject-tablet-pad-button
                #:inject-tablet-pad-ring
                #:inject-tablet-pad-ring-stop
                #:inject-tablet-pad-strip
                #:inject-tablet-pad-strip-stop
                #:inject-tablet-pad-dial
                #:inject-tablet-pad-mode-switch
                #:handle-tablet-input
                #:compositor-frame-count
                #:compositor-output-power
                #:call-output-power
                #:compositor-dirty-p
                #:cf-surface
                #:cf-compositor
                #:cf-output
                #:cf-output-compositor
                #:cf-output-primary-p)
  (:import-from #:cf.backend.nested
                #:nested-backend
                #:start-nested
                #:stop-nested
                #:run-nested
                #:nested-dispatch
                #:nested-display
                #:nested-compositor
                #:nested-frame-count
                #:nested-key-count
                #:nested-pointer-event-count
                #:nested-parent-keymap-size
                #:nested-closing-p
                #:nested-mapped-p)
  (:import-from #:cf.render
                #:renderer
                #:renderer-name
                #:reference-renderer
                #:render-target
                #:target-renderer
                #:target-width
                #:target-height
                #:target-stride
                #:make-target
                #:make-target-over-pointer
                #:destroy-target
                #:target-set-clip
                #:target-clear-clip
                #:fill-target
                #:fill-rect
                #:fill-rounded-rect
                #:fill-rounded-rect-mesh
                #:stroke-rounded-rect
                #:composite-buffer
                #:composite-bitmap
                #:composite-bitmap-mesh
                #:blur-backdrop
                #:fill-shadow-rect
                #:fill-shadow-mesh
                #:mesh-triangles
                #:mesh-bounds
                #:renderer-begin-pass
                #:make-region
                #:destroy-region
                #:region-empty-p
                #:region-bounds
                #:region-rectangles)
  (:import-from #:cf.render.pixman
                #:pixman-format-for-shm)
  (:import-from #:cf.backend.headless.png
                #:write-png)
  (:import-from #:cf.font
                #:rasterize-text
                #:text-width
                #:text-height
                #:truncate-text)
  (:import-from #:cf.switcher
                #:start-switcher
                #:advance-switcher
                #:commit-switcher
                #:cancel-switcher
                #:switcher-open-p
                #:switcher-entries
                #:switcher-index
                #:switcher-selected)
  (:import-from #:cf.backend.libinput
                #:start-input
                #:stop-input
                #:suspend-input
                #:resume-input
                #:refresh-pointer-settings
                #:set-pointer-settings
                #:input-driver-open-fds)
  (:import-from #:cf.backend.vt
                #:vt-output
                #:open-vt-output
                #:close-vt-output
                #:vt-output-width
                #:vt-output-height
                #:vt-output-scanout
                #:vt-output-device
                #:make-vt-frame-hooks
                #:install-vt-frame-hooks)
  (:documentation
   "The compositor framework: the package a compositor author writes against.

It re-exports the names a compositor needs from the modules: the headless compositor
with its frame clock and readback, the renderer seam with its renderers, targets,
regions and drawing calls, the font and the switcher, input control, the VT output and
the nested backend.  Everything else is reached through the module package that owns
it, and the CL-COMPOSITOR-FRAMEWORK nickname matches the name of the system that
defines it.")
  (:export
   ;; The headless compositor
   #:headless-compositor
   #:make-headless-compositor
   #:request-frame
   #:render-frame
   #:frame-pixel
   #:target-octets-copy
   #:compositor-display
   #:compositor-width
   #:compositor-height
   #:compositor-scale
   #:compositor-device-width
   #:compositor-device-height
   #:invalidate-output
   #:output-damage-bounds
   #:compositor-frame-change
   #:compositor-frame-copy
   #:compositor-frame-repairer
   #:compositor-client-damage
   #:compositor-draw-ms
   #:compositor-background-bounds
   #:compositor-partial-frame-count
   #:compositor-presented-count
   #:frame-pixel-device
   #:frame-octets
   #:resize-compositor
   #:resize-output
   #:set-output-scale
   #:install-keymap
   #:compositor-keymap
   #:compositor-effective-keymap
   #:compositor-pointer-settings
   #:add-output-global
   #:remove-output-global
   #:make-headless-output
   #:headless-output
   #:compositor-outputs
   #:compositor-primary-output
   #:output-compositor
   #:output-global
   #:output-name
   #:output-description
   #:output-color-description
   #:set-output-color-description
   #:output-adaptive-sync-p
   #:set-output-adaptive-sync
   #:output-adaptive-sync-hook
   #:output-frame-tearing-p
   #:output-vertical-retrace-p
   #:output-x
   #:output-y
   #:output-width
   #:output-height
   #:output-scale
   #:output-target
   #:output-last-items
   #:output-frame-history-p
   #:output-damage-region
   #:output-usable-area
   #:output-placement-x
   #:output-placement-y
   #:output-primary-p
   #:output-device-width
   #:output-device-height
   #:output-device-rect
   #:output-contains-p
   #:output-at
   #:output-client-resource
   #:output-resources
   #:surface-output
   #:surface-entered-outputs
   #:surface-reaches-output-p
   #:surface-outputs
   #:enter-surface
   #:sync-surface-outputs
   #:surface-output-of
   #:output-for-new-window
   #:cf-output-state
   #:update-output-events
   #:compositor-surfaces
   #:compositor-shells
   #:compositor-seat
   #:compositor-modifiers
   #:compositor-scene
   #:compositor-renderer
   #:compositor-cursor-x
   #:compositor-cursor-y
   #:seat-pointer-cursor-image
   #:cursor-shape-image
   #:cursor-shape-image-for
   #:sync-cursor-image
   #:sync-hardware-cursor
   #:compositor-cursor-visible-p
   #:compositor-cursor-mover
   #:compositor-cursor-plane-p
   #:compositor-placement-x
   #:compositor-placement-y
   #:ensure-scene-node
   #:on-new-toplevel
   #:on-new-layer-surface
   #:initial-window-size
   #:on-new-popup
                   #:on-new-lock-surface
                #:hide-session-for-lock
                #:show-session-after-unlock
                #:forget-lock-surfaces
                #:lock-surface-p
                #:lock-surface-node-visible-p
                #:compositor-session-lock
                #:compositor-locked-p
                #:compositor-session-lock-background
                #:compositor-blank-background
                #:compositor-idle-timeout
                #:compositor-idle-blank-timeout
                #:compositor-idle-since
                #:compositor-idle-blanked-p
                #:compositor-idle-lock-requested-p
                #:compositor-lock-restore-focus
                #:set-idle-policy
                #:idle-tick
                #:lock-session
                #:note-input-activity
                #:request-session-lock
                #:blank-outputs
                #:unblank-outputs
                ;; logind: the session's own sleep and lock signals
                #:logind-monitor
                #:logind-monitor-connection
                #:logind-monitor-compositor
                #:logind-monitor-session-path
                #:logind-monitor-disabled-p
                #:logind-monitor-inhibit-fd
                #:logind-monitor-sleep-held-until
                #:open-logind-monitor
                #:poll-logind-monitor
                #:close-logind-monitor
                #:release-sleep-inhibitor
                #:*sleep-inhibitor-grace-seconds*
                #:prepare-for-sleep
                #:logind-session-lock-requested
                #:logind-session-unlock-requested
   #:*logind-connector*
   #:arrange-layer-surfaces
   #:effective-layer
   #:effective-exclusive-zone
   #:layer-surface-hidden-p
   #:usable-area-changed
   #:compositor-usable-area
   #:layer-surface-placement
   #:layer-usable-area
   #:layer-surface-exclusive-edge
   #:stack-layer-surface
   #:shell-takes-keyboard-focus
   #:layer-exclusive-focus-held-p
   #:idle-inhibited-p
   #:on-surface-commit
   #:on-surface-pruned
   #:raise-window-with-popups
   #:sync-popup-positions
   #:popup-parent-geometry
   #:popup-compositor
   #:surface-compositor
   #:surface-under-cursor
   #:update-pointer
   #:on-pointer-button
   #:on-pointer-axis
   #:on-pointer-motion
   ;; The modal-overlay seam, asked before a grab or a binding: a compositor's own
   ;; overlay answers it, as the framework's switcher does.
   #:switcher-key
   #:window-node-p
   #:surface-scene-node
   #:surface-ever-mapped-p
   #:snapshot-window
   #:compositor-grab
   #:compositor-focus-stack
   #:compositor-keybindings
   #:compositor-consumed-keys
   #:start-grab
   #:end-active-grab
   #:add-keybinding
   #:remove-keybinding
   #:handle-key
   #:stop-compositor
   #:cycle-views
   #:focus-surface
   #:show-and-focus-surface
   #:focus-stack-cycle
   #:focus-stack-window
   #:inject-key
   #:inject-pointer-motion
   #:inject-pointer-leave
   #:inject-pointer-button
   #:inject-pointer-axis
   #:inject-pointer-gesture
   #:inject-tablet-add
   #:inject-tablet-remove
   #:inject-tablet-tool-add
   #:inject-tablet-tool-remove
   #:inject-tablet-pad-add
   #:inject-tablet-pad-remove
   #:inject-tablet-tool-proximity-in
   #:inject-tablet-tool-proximity-out
   #:inject-tablet-tool-motion
   #:inject-tablet-tool-pressure
   #:inject-tablet-tool-distance
   #:inject-tablet-tool-tilt
   #:inject-tablet-tool-rotation
   #:inject-tablet-tool-slider
   #:inject-tablet-tool-wheel
   #:inject-tablet-tool-down
   #:inject-tablet-tool-up
   #:inject-tablet-tool-button
   #:inject-tablet-tool-frame
   #:inject-tablet-pad-enter
   #:inject-tablet-pad-leave
   #:inject-tablet-pad-button
   #:inject-tablet-pad-ring
   #:inject-tablet-pad-ring-stop
   #:inject-tablet-pad-strip
   #:inject-tablet-pad-strip-stop
   #:inject-tablet-pad-dial
   #:inject-tablet-pad-mode-switch
   #:handle-tablet-input
   #:start-input
   #:stop-input
   #:suspend-input
   #:resume-input
   #:set-pointer-settings
   #:input-driver-open-fds
   #:compositor-frame-count
   #:compositor-output-power
   #:call-output-power
   #:write-png
   #:write-frame-png
   ;; The font and the switcher
   #:rasterize-text
   #:text-width
   #:text-height
   #:truncate-text
   #:window-title
   #:compositor-switcher
   #:compositor-input-method-contexts
   #:start-switcher
   #:advance-switcher
   #:commit-switcher
   #:cancel-switcher
   #:switcher-open-p
   #:switcher-entries
   #:switcher-index
   #:switcher-selected
   ;; The nested backend
   ;; The card a seat hands out
   #:vt-output
   #:open-vt-output
   #:close-vt-output
   #:vt-output-width
   #:vt-output-height
   #:vt-output-scanout
   #:vt-output-device
   #:make-vt-frame-hooks
   #:install-vt-frame-hooks
   #:vt-frame-repair-region
   #:start-nested
   #:stop-nested
   #:run-nested
   #:nested-dispatch
   #:nested-backend
   #:nested-display
   #:nested-compositor
   #:nested-frame-count
   #:nested-key-count
   #:nested-pointer-event-count
   #:nested-parent-keymap-size
   #:nested-closing-p
   #:nested-mapped-p
   ;; The renderer
   #:make-target
   #:make-target-over-pointer
   #:make-region
   #:destroy-region
   #:region-empty-p
   #:region-bounds
   #:region-rectangles
   #:destroy-target
   #:fill-target
   #:fill-rect
   #:fill-rounded-rect
   #:fill-rounded-rect-mesh
   #:stroke-rounded-rect
   #:composite-buffer
   #:composite-bitmap
   #:composite-bitmap-mesh
   #:blur-backdrop
   #:fill-shadow-rect
   #:fill-shadow-mesh
   #:pixman-format-for-shm
   ;; Protocol subclasses
   #:cf-surface
   #:cf-compositor
   #:cf-output
   #:cf-output-compositor
   #:cf-output-primary-p))
