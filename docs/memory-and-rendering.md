# Memory and rendering — the shm-first design

The compositor's job is: get pixels from clients, put them on a screen, tell clients when to
draw again. Almost every architectural mistake in a compositor comes from deciding *where
those pixels live* too late. This document fixes that: **shared memory first, CPU
compositing as the reference, GPU as an optimization.**

---

## 1. Why shm first

1. `wl_shm` is the one buffer path every client must support. If it works, every client can
   draw, in every environment, on every driver.
2. It needs no EGL, no GBM, no dmabuf, no modifiers, no fences, no format negotiation
   beyond four formats. That removes ~80 % of the graphics-stack risk from the critical
   path.
3. The compositor gets a plain mmap'd window of pixels it can read, composite, diff and hash.
   Golden-image tests become trivial and run on machines without a GPU.
4. Real hardware is reachable with **dumb buffers** (`DRM_IOCTL_MODE_CREATE_DUMB`), which are
   also just mmap'd linear memory. A complete TTY compositor with zero GL is possible.
5. It is the fallback that makes every later GPU path safe: when dmabuf import fails, when a
   modifier is unsupported, when the GPU is busy or gone, the shm path still renders.

The trade is bandwidth (see §10), and it is a trade that can be reversed per-surface later
without changing the scene graph or the protocol layer.

## 2. Who owns what

| Memory | Created by | Mapped by | Freed by | Lifetime |
|---|---|---|---|---|
| `wl_shm_pool` | client (`memfd`/shm fd, passed via `SCM_RIGHTS`) | compositor (`mmap`, read-only; read-write for a screencopy copy, D171) | `wl_shm_pool.destroy` / client disconnect | per client |
| `wl_buffer` (shm) | client (`create_buffer`, offset into pool) | inherits the pool mapping | `wl_buffer.destroy` / pool destroy | until released |
| Framework buffers (cursor images, wallpaper, decorations) | compositor (`memfd_create`) | compositor | owner object's `release` | per owner |
| Render target (headless/nested) | compositor (`memfd_create`) | compositor | output destroy | per output |
| DRM dumb buffer | compositor (ioctl → handle → mmap) | compositor | output destroy (`RMFB`, `DESTROY_DUMB`) | per output |
| Keymap | compositor (`memfd_create` from a generated string, D28) | client (read-only) | closed by the server once the write that carried it succeeded (SCM_RIGHTS has duplicated it) | one-shot |
| Swapchain / dmabuf (phase 5) | compositor (GBM) | GPU | output destroy | per output |

Rules:

- **No foreign memory is GC-managed.** Every mapping has an owner object with an explicit
  `release`. Finalizers exist only as leak detectors that log (see `architecture.md` §7).
- Every mmap is paired with exactly one munmap on one idempotent path.
- fds are always `CLOEXEC`; we never assume a client's fd was.

## 3. Pools and buffers

```lisp
;; on wl_shm.create_pool(fd, size) and wl_shm_pool.create_buffer(...)
(defstruct shm-pool
  (fd -1)            ; our dup of the client's fd, CLOEXEC
  (size 0 :type (unsigned-byte 64))
  (mapping nil)      ; sap or nil
  (refcount 0))
```

Mechanics:

- The pool's fd is received via `SCM_RIGHTS`, immediately `dup`'d if it must survive the
  message, and `mmap`'d `PROT_READ` `MAP_SHARED`. The client keeps writing; we read.
- A screen capture is the one request that writes into a client's pixels, so a second
  mapping of the same file, `PROT_READ|PROT_WRITE` `MAP_SHARED`, is made on demand for a
  `wlr_screencopy` copy and cached on the pool (D171). It is dropped when the pool is
  resized or released, because a mapping shorter than a grown pool would let a buffer
  created after the resize point past its end. A file that refuses a writable mapping is a
  `failed` event on the frame, not an error in the compositor.
- `wl_shm_pool.resize` grows the mapping (`mremap` or unmap+mmap); shrinking is not allowed
  by the protocol. The mapping is only ever remapped when no buffer subrange is in flight,
  or buffers are re-validated afterwards.
- Buffers are `(offset, width, height, stride, format)` subranges. Validation is 64-bit
  arithmetic and is not negotiable:

```
stride >= width * bytes-per-pixel(format)      ; and stride % 4 == 0 in practice
offset + stride * (height - 1) + width * bpp <= pool.size
width, height > 0 and <= 16384 (configurable)
format in our advertised wl_shm.format list
offset % 4 == 0
```

  Anything else is `wl_shm.error(invalid-stride | invalid-fd | invalid-format)`, and the
  client is disconnected. This is the boundary where a malicious client would otherwise
  read our memory or crash us.
- **Pool and buffer lifetime** (phase 2a, implemented): `wl_shm_pool.destroy` may happen
  immediately after `create_buffer` — the protocol says a buffer keeps its pool alive — so the
  *buffers* own the mapping in practice. Destroying the pool closes its descriptor at once and
  leaves the mapping to the last buffer; destroying the last buffer unmaps it. Destroying a
  surface releases its buffer, so a client that never destroys a buffer explicitly still gets
  its release when the surface goes. The earlier idea of destroying a pool's buffers with the
  pool was wrong and was caught by the first real client: it destroyed the pool after creating
  its buffer and then attached a buffer we had already destroyed.
- **A dma-buf buffer has the same retention rule** (D264): a client may destroy its
  `wl_buffer` resource after attaching it while the surface still shows the pixels (Xwayland
  does this for every window update), so `dmabuf-buffer` counts retained surfaces like
  `shm-buffer`. The renderer's EGL imports and the plane descriptors stay alive until the
  resource is destroyed and the last surface replaces the buffer or dies; `buffer-usable-p`
  and `buffer-drawable-p` both answer from that retained state, never from the resource id.
- `wl_buffer.release` is sent when the compositor is finished with the buffer for a frame.
  Release must never happen for a buffer that is still referenced by a queued frame, and must
  happen promptly or clients stall. Since phase 3 the release happens at **presentation**: the
  renderer copies the buffer into the target, then releases it, then fires the frame callbacks
  (D25). A buffer replaced by a later commit before it was presented is released at that
  commit, so a burst of commits in one batch cannot strand one. Phase 2a released only at the
  next commit, which is a claim about our scheduling rather than the protocol's, and
  `weston-simple-shm` deadlocked on it after two frames.
- Claiming matters as much as releasing: `wl_surface.attach` with a non-nil buffer sets
  `released-p` to NIL (`claim-shm-buffer`), which is what makes the release a real event rather
  than a no-op. Before that fix every release was silently skipped, including the phase-2a
  one.
- Buffer reuse without release is the single most common client-vs-compositor bug; the test
  suite has explicit cases (`attach` while still in use, `attach` then immediate `destroy`,
  commit with no buffer, damage-only commit).
- **Pool growth** (`wl_shm_pool.resize`, D30): the new range is mapped before the old one is
  dropped, so a failure changes nothing, and the file's size is checked with `lseek` first --
  mmap succeeds past the end of a file and the mistake would arrive later as SIGBUS. Existing
  buffers keep working because they hold the pool, and their pointers are derived from the
  pool's current mapping rather than cached.
- **Regions** (D29, corrected by D31.5): copied when `set_opaque_region`/`set_input_region` is
  *handled*, not when the surface commits. A client may destroy the `wl_region` the moment it
  has set it -- weston's clients do -- so the rectangles are taken at request time and both
  pending slots hold the copy. Snapshotting at commit read a destroyed region's empty
  rectangle list, which quietly made `weston-eventdemo`'s window input-transparent.
- **The cursor image** (D31.6) is a 16x16 arrow generated from a character table into a plain
  octet vector, held by an `image-node`. It is composited with `PIXMAN_OP_OVER` from a pixman
  image over that vector, pinned for the call; the node keeps no pixman object between frames,
  so there is nothing to invalidate when the scene changes.

## 4. The SIGBUS problem (honest version)

`wl_shm` gives the client an fd it can `ftruncate` at any time. If the client shrinks its
file after we mapped it, touching the truncated pages raises `SIGBUS`, and a compositor that
dies on `SIGBUS` has a trivially exploitable crash.

What we do:

1. Validate at pool creation and at every buffer creation/commit (§3).
2. Keep the pool size we were told and re-check on commit; a `resize` updates it.
3. When the pool fd is a `memfd` created with `MFD_ALLOW_SEALING`, opportunistically add
   `F_SEAL_SHRINK` — but only if the client has not used `wl_shm_pool.resize`, because
   sealing shrink would break legitimate growth.
4. Residual risk is accepted and documented, as it is in wlroots/sway. Full mitigation is a
   candidate for the Rust shim: a small `memcpy`-under-`sigsetjmp` helper that turns a fault
   during a copy into an error return. Not worth doing until phase 6.

## 5. Formats

Advertised (`wl_shm.format`), in this order (mimicking libwayland's ordering):

| Wayland format | pixman format | Notes |
|---|---|---|
| `argb8888` | `PIXMAN_a8r8g8b8` | premultiplied; the default for toolkits |
| `xrgb8888` | `PIXMAN_x8r8g8b8` | opaque; most video players, terminals |
| `abgr8888` | `PIXMAN_a8b8g8r8` | phase 5 |
| `xbgr8888` | `PIXMAN_x8b8g8r8` | phase 5 |
| `rgb565` | `PIXMAN_r5g6b5` | phase 5, low-bandwidth clients |
| `bgr888`, `rgb888` | `PIXMAN_b8g8r8`, `PIXMAN_r8g8b8` | phase 5 |

Phase 2a advertises exactly the first two, in this order: the renderer implements those two,
and advertising formats a compositor cannot draw would be a lie a client cannot see. The
pixman codes are pixman's `PIXMAN_FORMAT(bpp, type, a, r, g, b)` macro spelled out
(`0x20028888` for a8r8g8b8), with the arithmetic in the source so it can be checked against
the header.

Wayland buffer alpha is **premultiplied**; un-premultiplication happens only in the colour
transform, where the transfer curves are defined on straight channels, and the result is
re-premultiplied before compositing.  Colour space is sRGB by default; `wp_color_manager_v1`
(D259) lets a client declare its surface's encoding and lets a compositor describe an
output's.  When the two descriptions differ, the seam builds a `color-transform`: a
primaries matrix from CIE 1931 xy through XYZ, the source and output transfer curves, and
the two luminance ranges anchored at reference white.  Both renderers implement the same
equations; equal descriptions produce no transform and keep the byte-identical fast path.

## 6. The renderer interface

Everything draws through one interface, `cf.render` (D69), so the pixman and GLES2
implementations are interchangeable and separately testable.  The sketch this section
carried before phase 5 (`begin`/`end`/`render-buffer`/`read-pixels` on a renderer)
was a guess about what a compositor needs; what it needs turned out to be a *target*
rather than a frame, so that is what landed:

```lisp
;; a renderer: what a target is made from, and what it costs to own
(defclass renderer () ((name …) (description …)))
(defclass render-target () ((renderer …) (width …) (height …) (stride …)))

;; creation, generic on the renderer
(defgeneric make-render-target (renderer width height))
(defgeneric make-render-target-over-mapping (renderer pointer width height &key stride))
(defun make-target (width height &key (renderer (reference-renderer))))  ; the reference one

;; drawing, generic on the target
(defgeneric fill-target (target argb))
(defgeneric fill-rect (target x y width height argb))
(defgeneric fill-rounded-rect (target x y width height radius argb))
(defgeneric stroke-rounded-rect (target x y width height radius thickness argb))
(defgeneric composite-buffer (target buffer &key x y width height transform filter opacity
                                                          clip-rounded color-transform))
(defgeneric composite-bitmap (target octets width height &key x y dest-width dest-height))
(defgeneric blur-backdrop (target x y width height radius blur))
(defgeneric fill-shadow-rect (target x y width height radius blur argb &key opacity))
(defgeneric apply-effect (target name x y width height &key progress))
(defgeneric target-set-clip (target region))
(defgeneric target-clear-clip (target))
(defgeneric destroy-target (target))
(defgeneric target-octets-copy (target))

;; geometry both renderers must agree about
(defun buffer-display-size (buffer-width buffer-height transform))
(defun transform-matrix (buffer-width buffer-height display-width display-height transform))

;; what a client buffer is, whoever allocated it (D77)
(defgeneric buffer-pixel-width (buffer))
(defgeneric buffer-pixel-height (buffer))
(defgeneric buffer-opaque-p (buffer))
(defgeneric buffer-drawable-p (buffer))
(defgeneric dmabuf-buffer-import (renderer buffer))         ; once per renderer
(defgeneric release-dmabuf-buffer-import (renderer buffer))
(defgeneric renderer-dmabuf-p (renderer))                   ; may this session advertise it?
(defgeneric renderer-dmabuf-formats (renderer))             ; the driver's own answer
```

Semantics:

`fill-rounded-rect` and `stroke-rounded-rect` are a corner radius and a border band: the
first fills the shape, the second paints the band between it and the same shape inset by
the thickness, which is a frame's border with round corners. A radius of zero is
`fill-rect` exactly, on both renderers, so chrome that asks for no rounding keeps the
pixels it had. The reference renderer caches a coverage mask per (width, height, radius,
thickness) on the renderer -- a repaint composites a cached mask, a resize pays for one
mask -- and it builds that mask band by band rather than pixel by pixel: the coverage of
a pixel is a function of its distance to the outline, that distance is zero for every
pixel between the corners, so a whole row or column of a side has one coverage and only
the four corner squares are asked one pixel at a time (D228).  The GPU renderer computes
the same shape's signed distance per fragment.

`composite-buffer`'s `clip-rounded` is a device-space rounded clip `(X Y WIDTH HEIGHT TL
TR BR BL)` with per-corner device-pixel radii; the buffer is drawn only inside it.  Pixman
composites the buffer through a cached per-corner coverage mask in the draw's coordinates,
so a moving window reuses its mask; GLES2 draws through the clipped-texture program, which
carries the destination-local position as a varying and evaluates the same per-corner
rounded distance per fragment.  Both renderers blend OVER with the mask so a clipped
client's corners show the frame's background through them (D257).

`composite-buffer`'s `color-transform`, when present, is the seam's `color-transform`
value built from the surface's `wp_image_description_v1` and the output's description
(D259).  Pixman draws the source at destination size into a scratch image, maps each pixel
with `transform-argb-pixel` -- the CPU reference for transfer decode, primaries matrix,
reference-white anchoring and output encode -- and composites the mapped image through the
same opacity and rounded-clip paths.  GLES2 selects the colour-texture program, which
applies the same transfer functions, 3x3 primaries matrix and luminance clamp per fragment
and supports the same rounded clip.  A description equal to the output's produces NIL, so
the ordinary sRGB frame takes the old path.

- **A target is one drawable surface**, not a frame: an in-memory image (headless), a
  mapping somebody else owns (a nested session's parent buffer, a DRM dumb buffer), and
  later a framebuffer object over an imported dma-buf.  Presenting is the backend's, not
  the renderer's — the same target call serves a PNG, a parent's buffer and a page flip,
  which is what made phase 4's scanout one call (D58).
- **Coordinates are device pixels**, after `scale` and `transform`; the renderer never
  knows about layout coordinates (D49).  `transform` is a `wl_output.transform` value and
  `filter` is `:nearest` or `:bilinear`: the matrices live in the seam so that both
  renderers apply the same eight.
- **A clip is a region**, the same region type as damage and the opaque area; pixman
  clips with it and a GL renderer scissors with it.
- **`buffer-drawable-p` is the renderer's own answer, and it may never be stricter than
  the scene's** (D232).  The scene builds a draw item for a buffer that
  `wayland.server:buffer-usable-p` calls usable — which includes a `wl_buffer` the client
  destroyed while a surface still shows it, because the protocol keeps those pixels — and
  an item's opaque rectangle is what removes the background from everything it covers.  A
  renderer that refused such a buffer while the item still claimed its rectangle painted
  nothing there *and* suppressed the background, which is a hole in the screen that no
  repaint repairs: the GPU path did exactly that for a wallpaper surface showing a
  one-pixel buffer, and every strip a window vacated kept the previous frame's pixels
  until something hid the surface.  So the shm method asks the server's question and then
  that the size is positive and the pool still mapped; a renderer that cannot draw a
  buffer the scene believed in is a bug in one of the two answers, never a reason to skip
  the pixels.
- **The renderer is part of the target**, so every drawing call dispatches on the thing
  being drawn into.  A target also remembers its renderer, so a session with two
  renderers cannot mix them by accident.
- **`target-octets-copy` is the readback** — for screenshots, thumbnails and tests, never
  on the render path.  The pixman renderer's output is the definition of correct, which
  is why golden-image tests compare against it rather than against a checked-in PNG.
- **Named effects are a registry in the seam** (D258).  `define-effect` registers a
  name with a GLSL ES 1.00 fragment shader and an optional CPU pixel function of
  `(u v progress width height)` returning a source UV; `find-effect` and `effect-names`
  resolve it, and `apply-effect` transforms a rectangle the frame has already drawn through
  the target's clip at progress 0..1.  The shipped presets are `:pixelate`, `:wave`,
  `:ripple` and `:swirl` (plus the identity `:none`), with matching CPU and GLSL arithmetic.
  Pixman copies the rectangle out and samples it through the pixel function.  GLES2 copies
  it into one reusable scratch target, compiles the effect's program lazily per renderer,
  and draws it back with the shader's `texel_size`, `size`, `uv_origin`, `uv_scale` and
  `progress` uniforms; a shader that fails to compile is logged once and leaves the
  picture unchanged.  An effect with only a shader has no CPU half and pixman leaves the
  picture unchanged.
- **Effects are part of the seam** (D251).  `blur-backdrop` blurs the already-drawn
  target under a rounded shape and `fill-shadow-rect` draws a shadow around a rounded
  rectangle; `opacity` scales every drawing call for a node whose subtree is fading.  Both
  renderers use the same nine-tap separable kernel (`blur-kernel` in `cf.render`): pixman
  computes it in Lisp and composites through a cached coverage mask, while GLES2 copies
  the backdrop into an offscreen target, blurs it horizontally and vertically through two
  framebuffer objects, and composites it back through a rounded-mask shader.  A shadow in
  GLES2 is the rounded signed distance evaluated per fragment; in pixman it is a cached
  coverage mask with the same falloff.  Blur damage is expanded to the whole shape plus
  the kernel's reach, so a change behind a frosted frame repaints fresh source pixels
  instead of blurring the previous frame's blurred result.
- **A node's scale is resolved before the renderer** (D252).  `collect-draw-items`
  multiplies a node's scale through its descendants and into the destination rectangle,
  bitmap size and text size, and drops an opaque region for a scaled buffer because a
  resampled surface does not hide exactly its old rectangle; the draw-item signature
  carries the scaled width and height, so an animating frame repaints without any new
  renderer primitive.
- **A mesh is a grid primitive, not a renderer special case** (D253).  `cf.render` gains
  `composite-bitmap-mesh` and `fill-shadow-mesh`: a row-major grid of `(x y u v)` points
  triangulated by the shared `mesh-triangles` table, with a bitmap or shadow warped over it.
  The pixman renderer rasterises the same triangles on the CPU with barycentric
  interpolation seen from the destination image, the shared `mesh-triangles` table, and a
  top-left fill rule; GLES2 draws the triangles through the texture and shadow shaders with
  the mesh points in client arrays.  A shadow mesh interpolates rest-space footprint
  coordinates, so its signed-distance falloff bends with the lattice.  `cf.scene` stores a
  mesh on bitmap and shadow nodes, transforms it into draw items, and carries it in the
  draw-item signature.  Drag physics now draws one snapshot node over the whole content and
  samples the same lattice field for the shadow, removing the snapshot when the sheet
  settles.  A node's clip rectangle (`node-clip-rect`) is resolved per item and intersected
  in `scene-clip-regions`, which is how a workspace reveal wipes the new group in without a
  shader or a snapshot.
- **Two implementations, one picture** (D70).  `cf.render.pixman` reads a buffer in place;
  `cf.render.gles2` uploads it as a texture into a framebuffer object and draws a quad
  through the same transform matrix.  The upload is `GL_BGRA`, because that is what a
  client's pixel already is: a wl_shm pixel is a little-endian `0xAARRGGBB` word, so its
  first byte in memory is blue, and uploading it as `GL_RGBA` puts blue in the red channel
  (D76 — the screen had red and blue exchanged for four slices, and the gate that was
  meant to catch it was comparing empty frames).  What differs is where the y axis points
  (GL is bottom-up), what a readback returns (rows bottom-up, bytes R,G,B,A), and that a clip
  region becomes one scissor rectangle per rectangle rather than one pixman clip.  Each of
  those is a place a mirror image ships silently, so each is a test, and the frames are
  compared byte for byte: `scripts/render-equivalence.sh` (gate clause 27) draws a client's
  buffer at five geometries, a scene with a veil and a cursor, and a client that damages one
  small rectangle at a time on both renderers and finds them identical.
- **A client's shared memory is uploaded once, and then only where it changed** (D81).
  `cf.render.gles2` keeps one texture per `wl_shm` buffer per context, and a draw uploads
  the damage the client named — in buffer pixels, converted from surface coordinates
  through the same `TRANSFORM-MATRIX` table the draw uses — so a full repaint of a window
  nobody repainted reads no client memory at all.  The damage is unioned into one region on
  the buffer with a generation count; a renderer's copy at that generation reads nothing, a
  copy behind reads the region, and the region is cleared only when *every* context's copy
  has caught up, so a second renderer cannot be handed an empty list and draw the pixels
  from before.  GLES2 has no `GL_UNPACK_ROW_LENGTH`, so a rectangle that is not the buffer's
  full width — or a buffer whose stride is padded — goes a row at a time with
  `glTexSubImage2D`, which is also why a padded stride is read correctly.  The scratch
  texture stays for what is transient (the cursor bitmap, a switcher thumbnail); the
  renderer counts what it reads from client memory (`upload-count`, `upload-bytes`), because
  the cache is a claim about not reading.
- **That cache has a bound, and giving a texture back is the same operation as a buffer
  dying** (D82).  A texture that lives until its buffer dies is an allocation whose size
  the client chooses — a toolkit that allocates a pool per resize, a player rotating half
  a dozen large buffers — so each context keeps at most `*SHM-CACHE-BUDGET*` bytes (64 MiB
  by default, an argument to `make-gles2-renderer`) of client textures.  Age is a *pass of
  drawing*: the seam's `RENDERER-BEGIN-PASS` is called once per `SCENE-RENDER-ITEMS`, the
  renderer counts passes, and every upload stamps its cache with the pass it served.  When
  a pass starts over budget, `SHM-CACHE-VICTIMS` picks the least-recently-drawn entries
  first — a pure function of entries, budget and pass, tested without a GPU — and
  `RELEASE-BUFFER-TEXTURE` frees them, which is exactly what a destroyed buffer's hook
  calls, so a texture has one way to die.  The pass that is starting and the one before it
  are exempt: a buffer drawn last frame is on screen, and re-reading visible buffers every
  frame is the cost the cache exists to remove.  What makes eviction correct rather than
  hopeful is D81's own invariant — a buffer with no texture uploads whole — so a buffer
  that comes back after being given away costs one full read and is then tracked by damage
  again.  The bound bounds what is kept for buffers *not* being drawn; a visible set larger
  than the budget holds more than the budget, which is the honest statement of a working
  set and is why the gate checks held bytes against `budget + one buffer`.
- **A target may be the scanout buffer itself** (D71).  `make-target-from-dmabuf` imports a
  libdrm dumb buffer (linear modifier) as a texture through an EGLImage, so a VT session
  draws into the memory the CRTC reads with nothing copied; `flush-target` is what makes
  "the frame is in memory" true before the flip, and `target-flip-y` records whether clip
  +1 is the frame's top (a target the renderer reads back) or its bottom (a target the
  display reads).  Client `linux-dmabuf` buffers are the same import with the client's own
  format and modifier (D77): `cf.dmabuf` validates the params object against the XML's
  error codes and the renderer's import is made **once**, at the request that creates the
  buffer — an `EGLImage` plus a texture cached on the `dmabuf-buffer`, freed when the
  buffer or the context dies.  Sampling order is the import's job rather than ours:
  `EGL_EXT_image_dma_buf_import` defines the texture's RGBA components from the DRM
  fourcc, so a BGR-ordered buffer and an RGB-ordered one sample as the same colour, which
  is the one place this path cannot repeat D76's mistake.  A buffer can have more *memory*
  planes than its fourcc has components — an AMD tiled XRGB8888 allocation keeps its DCC
  metadata in a second plane at a later offset — and every plane goes to EGL in order; the
  plane FD keys are `0x3272, 0x3275, 0x3278, 0x3440`, not an arithmetic sequence, and
  getting that wrong is `EGL_BAD_PARAMETER` (D78).
- **A target may be copied into another one** (D74).  `copy-target-region` takes a region
  of one target to the same place in another, as a copy rather than a composite: pixman
  composites with `SRC`, GL draws the source's texture with the clip set to the region and
  with the quad built the other way up — `:flip-y nil` and texture coordinates 0..1, so
  destination row *R* samples source row *R* — because a *target's* first row in memory is
  not a *buffer's* first row (an owned target's row 0 is the frame's bottom).  The pair
  must agree about `target-flip-y`, and a renderer whose pair disagrees answers `NIL`
  rather than copy the frame upside down.  This is what a two-buffer backend repairs a
  missed frame with: the other buffer holds exactly that frame, with pixels that were
  committed when they were painted, so no client's live buffer is read outside its commit.
  The region it is asked for is the debt minus what the frame will paint (D75), so the
  repair never re-copies pixels the same frame is about to write.

## 7. The pixman renderer

```lisp
(defun %image (buffer)
  (pixman_image_create_bits (pixman-format (buffer-format buffer))
                            (buffer-width buffer) (buffer-height buffer)
                            (sap+ (pool-mapping (buffer-pool buffer)) (buffer-offset buffer))
                            (buffer-stride buffer)))

(defun render-buffer (renderer buffer &key x y clip alpha …)
  (let ((src (%image buffer)))
    (pixman_image_set_clip_region32 (target-image renderer) clip)
    (pixman_image_composite32 +pixman-op-over+ src nil (target-image renderer)
                               0 0  0 0  x y  width height)))
```

Phase 2a implemented the target and `composite-buffer` from that sketch (and a
`render-surface` that drew one surface at its committed position, since removed: the scene is
the one drawing path, and a second one that ignored damage and scale was a trap):
`PIXMAN_OP_SRC` for `xrgb8888` into a cleared target and `PIXMAN_OP_OVER` for `argb8888`, the
conversion `0xAARRGGBB` ↔ `PIXMAN_a8r8g8b8`, and readback through the target's octet vector.
Phase 2b added the rest of the sketch: a **region** wrapper (`make-region`, `region-add`,
`region-union`/`-intersect`/`-subtract`, `region-rectangles`) used for damage and clipping, the
target's clip region (`target-set-clip`), **scaling and the eight buffer transforms**
(`buffer-display-size`, `transform-matrix`, and `:width`/`:height`/`:transform` on
`composite-buffer`), and **buffer age** for the nested path (D48, D49, D50).

One pixman wart is load-bearing and measured rather than assumed: `pixman_image_fill_boxes`
with a translucent `pixman_color_t` writes a *straight* alpha pixel and composites it as if it
were premultiplied, so 50% white over green comes out opaque white. Opaque fills (every
background and border) take that path; translucent ones are a repeated one-pixel premultiplied
image composited with `OVER`, which blends exactly.

Notes that matter for correctness and speed:

- `PIXMAN_OP_SRC` for the first opaque surface into a cleared target, `PIXMAN_OP_OVER`
  otherwise. Choosing `OVER` everywhere is measurably slower and occasionally wrong with
  opaque formats.
- Scaling: `pixman_image_set_transform` + `pixman_image_set_filter`. Which filter is the
  scene's decision (`scale-filter`), not the renderer's: nearest when the output scale is a
  whole number, bilinear when it is fractional. A whole ratio is a pixel copy and stays
  sharp; 2x down to 3/2 has no shared pixel grid, and nearest there drops or duplicates
  rows.
- Rotated outputs: composite into an intermediate target in output-local space, then
  transform once into the scanout buffer. Per-surface rotation is a slow path and is not
  implemented.
- Buffer age: track which target slot each buffer's contents came from; if
  `buffer-age <= slots`, only repaint the damage accumulated since that frame. With two
  slots, oldest-useful age is 2.
- Damage: a pixman region per frame, unioned from surface damage, moved/reshaped surfaces,
  and output-level invalidation. Full repaint on mode change, scale change, or age
  invalidation.
- Draw order: background → bottom layer → toplevels (back to front) → top layer → overlay
  layer → cursor, with per-item effects applied in place: a blurred rectangle's backdrop is
  blurred before its fill and a shadow is drawn as a soft shape under its frame (D251).

Measured expectations on the development machine (Renoir, DDR4-3200):

| Workload | Est. CPU/frame |
|---|---|
| 1080p, one fullscreen opaque client, damage-scissored | 0.5-1.5 ms |
| 1080p, five overlapping ARGB windows | 2-4 ms |
| 4K, one fullscreen opaque client | 2-4 ms |
| 4K, five overlapping ARGB windows | 8-14 ms |

So: 1080p is comfortable; 4K is usable but leaves little headroom; blur at 4K on CPU is not
viable. That is exactly why the next section is ordered DRM-dumb-first and GL-second.

## 8. Output paths

### 8.1 Headless

Render into a memfd-backed shm target, then either measure time and drop it, or write a PNG
on demand. This is the CI workhorse: no display, no privileges, deterministic pixels.

Phase 2a implements it with the frame clock as a reactor *idle*: a commit marks the compositor
dirty and one render happens at the end of that cycle. A commit-driven idle is the right shape
for a headless output with no vblank; the timer/vblank clock replaces it without touching the
renderer or the surface objects. Rendering flushes the connections it produced events for:
frame callbacks are queued by the render, after the read loop already flushed, and an event
nobody writes is an event the client waits for forever.

The target's pixels are in **foreign memory** (`cffi:foreign-alloc`), not in a Lisp vector.
Phase 2a used a vector because it is easy to read back and to pin; phase 3e found that pixman
holds the address for the image's whole life while SBCL's GC may move a vector that has been
handed out as a SAP, and the failure mode was silent — a full GC between creating a target and
drawing turned every frame into background with no error anywhere (D35, and
`a-target-survives-a-full-gc` in `tests/unit/scene.lisp`). Foreign memory cannot move, and
readback copies (`target-octets-copy`).


### 8.2 Nested (compositor inside a compositor)

Our compositor is a Wayland *client* of the parent (using `cl-wayland-client`): it creates
`wl_shm` pools for its outputs, renders into them, then `wl_surface.attach`/`commit`. Input
arrives as `wl_pointer`/`wl_keyboard` events from the parent's seat. This is how `cl-tinywl`
is developed before touching DRM, and it exercises both protocol directions at once.

Phase 3e implements it with **no copy per frame**: a client pool is a memfd plus a read-write
mapping, a buffer is a rectangle of that mapping, and the pixman target is created *over the
mapping* (`make-target-over-pointer`). The renderer writes the frame where the parent will read
it. The consequences worth knowing:

- **Readback needs a copy.** `target-octets` is NIL for a mapped target, and
  `target-octets-copy` makes a vector on demand — used by the PNG writer and by nothing on the
  render path.
- **Two buffers, and a frame is deferred rather than queued.** A buffer stays the parent's until
  it sends `wl_buffer.release`; a frame that finds both busy leaves the output dirty and is
  re-requested on the release. Queueing instead would build an unbounded backlog behind a slow
  parent.
- **The parent's frame callback is the clock.** At most one frame is in flight, so a nested
  session cannot outrun the parent, and no timer is needed.
- **The target is drawn before it is announced.** The parent composites our shm buffer at a
  moment of its own choosing, so the presenter (attach + damage + commit) runs after
  `scene:scene-render`, never before it: committing a cleared target announces an empty frame and
  the window in the parent flickers or stays half-drawn (D38).
- **Damage is what the frame painted.** The presenter is given the frame's damage (a region
  in device pixels, or `:full`) and sends it to the parent as `wl_surface.damage` rectangles in
  surface coordinates. A slot the parent has not seen, or one whose pixels are unknown because a
  frame painted everything while it was not being drawn, is damaged whole; anything else is the
  union of the frames it missed, accumulated per slot so an empty frame adds nothing (D50,
  D133).
- **A frame with no pixels sends nothing.** The presenter is still called, so the slot is
  returned and the frame is recorded, but nothing is attached or committed: an unchanged buffer
  is already what the parent shows. Skipping that call entirely used to deadlock the session by
  keeping both buffers busy (D50).
- **Scale is a number, and the parent is told it.** A nested output at scale *N* advertises
  `wl_output.scale` *N*, sets `wl_surface.set_buffer_scale` on the parent surface, and allocates
  its parent buffers in device pixels — layout size times *N* — so a client that drew at the
  output's scale is presented 1:1 (D49).

### 8.3 DRM/KMS with dumb buffers (phases 4-6)

No EGL. libdrm's helpers keep this small — the whole path is roughly these calls:

| Step | libdrm call | Notes |
|---|---|---|
| open device | `open("/dev/dri/cardN", O_RDWR\|O_NONBLOCK)` | via libseat's `open_device` for session handling |
| enumerate | `drmModeGetResources`, `drmModeGetConnector`, `drmModeGetEncoder`, `drmModeGetCrtc` | pick connected connector + its current/new CRTC, preferred mode |
| allocate | `drmModeCreateDumbBuffer(fd, w, h, 32, 0, &handle, &pitch, &size)` | pitch is driver-chosen; do not assume width×4 |
| map | `drmModeMapDumbBuffer(fd, handle, &offset)` then `mmap(size)` | our scanout memory, the same shape as a nested target |
| register | `drmModeAddFB(fd, w, h, depth=24, bpp=32, pitch, handle, &fb_id)` | |
| set mode | `drmModeSetCrtc(fd, crtc, fb_id, 0, 0, &connector, 1, &mode)` | once per output |
| present | `drmModePageFlip(fd, crtc, fb_id, DRM_MODE_PAGE_FLIP_EVENT, user_data)` | non-blocking |
| wait | `read(drm_fd)` → `drm_event_vblank` | gives vblank timestamp for frame callbacks |
| teardown | `drmModeRmFB`, `DESTROY_DUMB`, `munmap` | idempotent |

Frame pacing: double or triple buffer, flip on the previous flip's completion, and send
`wl_surface.frame` callbacks from the vblank timestamp — not when rendering finishes. This
single detail is the difference between smooth and stuttery output, and it is why page-flip
completion is the output's clock rather than a timer.

Known limitations that phase 5 removes: no overlay planes, no dmabuf, no direct scanout.
The hardware cursor plane and atomic commits landed in 5f (D83, §8.4); on a driver without
atomic commits the pointer is composited into the scanout buffer, which is what this table
describes.  Tearing control and VRR landed in phase 7 (D260): `drm-scanout-present` takes
`:async-p` for an asynchronous flip and `drm-scanout-set-adaptive-sync` programs the
connector's `VRR_ENABLED` property through the atomic path.  Explicit sync landed in phase 7
(D261): `drm.lisp` wraps libdrm's `drmSyncobjCreate/Destroy/HandleToFD/FDToHandle/TimelineWait/TimelineSignal`
through CFFI, `cf.syncobj` turns them into the server's backend contract, and a frame waits
on a committed acquire point before sampling a dma-buf and signals the release point after
the buffer is released.  HDR cone signalling is still the open half of D259.

### 8.4 EGL and atomic KMS (phase 5)

A surfaceless EGL context and a render target over a dma-buf we already own (D69: a
libdrm dumb buffer imports and renders exactly like a GBM bo, so there is no swapchain
of GBM buffers and no libgbm); `eglSwapBuffersWithDamageKHR` for a GBM surface if one
is ever needed. Everything behind the same renderer interface, with an automatic fallback
to the dumb-buffer path if context creation or import fails.

The atomic path (5f, D83) replaces the last four rows of §8.3's table when the driver has
it. There is no atomic API to learn so much as a change of shape: an object is described by
*named properties* and one commit sets any subset of them, all or nothing.

| Step | libdrm call | Notes |
|---|---|---|
| ask | `drmSetClientCap(fd, DRM_CLIENT_CAP_ATOMIC, 1)` | the only form the question has; **0 means yes** |
| planes | `drmSetClientCap(UNIVERSAL_PLANES)`, `drmModeGetPlaneResources`, `drmModeGetPlane` | a plane's kind is its own `type` property, not its position |
| properties | `drmModeObjectGetProperties`, `drmModeGetProperty` | per object and *type*; a mode is a blob (`drmModeCreatePropertyBlob`) |
| set mode | `drmModeAtomicAlloc`, `...AddProperty`, `drmModeAtomicCommit(TEST_ONLY)`, then `(...|ALLOW_MODESET)` | connector `CRTC_ID`; CRTC `ACTIVE`, `MODE_ID`; plane `CRTC_ID`, `FB_ID`, `SRC_*` (16.16), `CRTC_*` (pixels) |
| present | `drmModeAtomicCommit(PAGE_FLIP_EVENT\|NONBLOCK)` with the plane's `FB_ID` | one property; no `ALLOW_MODESET`, so a flip cannot quietly become a modeset |
| wait | the same `read(drm_fd)` event with the same counter | |
| restore | the saved state, or `SETCRTC` when the atomic path was never usable | why the fallback keeps its reason |

The cursor plane is the one place the *depth* of a dumb buffer matters: `ADDFB` picks the
format from the depth and the bits-per-pixel, so a scanout buffer is 24/32 (XRGB8888, the
fourth byte padding) and a cursor buffer is 32/32 (ARGB8888, the fourth byte the pointer's
transparency). Its size is the driver's `DRM_CAP_CURSOR_WIDTH/HEIGHT` -- a maximum, and a
client's image is shown through `SRC_*` (a subrectangle of the buffer) and `CRTC_W/H` (the
size on screen), which is how output scale and a client's buffer scale are expressed
without resampling anything. A pointer motion then costs one commit and no frame, which
is the whole point: the frame log says `cursor=plane` for those frames. Those commits
**block** where a flip does not: the kernel refuses a nonblocking commit that would get ahead
of the previous one on the same plane (EBUSY), and a cursor plane sees exactly that traffic --
show, move, hide, faster than a commit completes. Disabling it clears everything that makes it
enabled (`CRTC_ID`, `FB_ID` and both rectangles), because a plane with no framebuffer that
still names a CRTC and a rectangle is EINVAL.

## 9. Readback

Screenshots, `wlr-screencopy`, and the test harness all use `read-pixels`:

- Pixman renderer: composite the requested region into a staging shm buffer and copy out.
  Phase 2a's smaller version: the target *is* the buffer, `frame-pixel` reads one pixel for
  assertions, and `write-png` writes the whole thing (stored deflate blocks, RGBA8, real
  CRC-32 and Adler-32 — no compression library, because a screenshot is evidence).
- GL renderer: `glReadPixels` (slow, acceptable for a screenshot) or a blit + shm download.
- DRM: read from the scanout buffer mapping directly if it is still the displayed one;
  otherwise render a fresh frame into a staging buffer.

Screenshots must never require a roundtrip through the compositor's own Wayland connection.

## 10. Bandwidth, and when CPU compositing stops being enough

A 1920×1080 ARGB frame is 8.3 MB; 3840×2160 is 33.2 MB. A single full-frame copy is
bandwidth-bound: ~0.5-1 ms at 1080p, ~2-4 ms at 4K on this machine. Compositing *n*
overlapping windows adds roughly *n* × the overlapping area, which is why damage tracking
and opaque-region optimisation matter more than micro-optimising the blitter.

The mitigation ladder, in the order it will be needed:

1. Damage regions + buffer age (do this first; it is worth 5-10× on typical desktops).
2. Opaque-region culling: skip pixels covered by an opaque surface above them.
3. Skip redundant frames when nothing changed and no client asked for a callback.
4. `PIXMAN_OP_SRC` for bottom-most opaque surfaces.
5. Move to the GL renderer for the composited scene, keeping shm for clients that only
   produce shm buffers (texture upload from the mapping, which is a fast path on integrated
   GPUs sharing memory).
6. Direct scanout for fullscreen clients (bypasses compositing entirely).
7. Blur/effects only with the GL renderer, and only at a reduced resolution.

## 11. GC discipline

The renderer and the input path are the two places where a GC pause is visible. Rules:

- No allocation per frame per surface. Reuse per-renderer scratch regions, matrices and
  clip arrays.
- `dynamic-extent` for argument vectors and temporary structs; `with-pinned-objects` only
  where CFFI needs it (small, rare).
- **Never let C keep a pointer to a Lisp object beyond a call.** Pixels that pixman reads or
  writes live in foreign memory or in a `wl_shm` mapping (D35); the only Lisp vectors handed
  to C are copied-from/into within the same `with-pointer-to-vector-data` block.
- Damage regions are preallocated `pixman_region32_t` per output and per surface, cleared
  rather than re-created. Phase 2b does this for the compositor's damage region and for the
  scene's clip arithmetic (a pooled set of scratch regions, one index per draw item); what still
  conses is the draw list itself, one item per node per frame, which is the honest remaining cost
  until there is a frame-budget test to hold it to (§10's first rung).
- **A text node's raster is cached, not rebuilt.** The one thing that would allocate a bitmap per
  frame is text: `text-node-raster` keeps the octets and regenerates them only when the text, the
  colour, the font, the maximum width or the scale changes, so a switcher redrawing its titles
  every frame allocates nothing for them (D51). Rasterising is at the *output's* scale, one font
  cell per scale-by-scale block, so the picture is never resampled either — the difference
  between 10x14 device pixels per glyph and a 5x7 glyph stretched. `cf.text` does the same for
  shaped text (D164): a Pango layout rendered through cairo into an ARGB image, cached on (text,
  font, colour, scale, maximum width), with a bounded memo per process that `clear-cache` empties
  when the configuration's font may have changed and when the session stops. Titles change when a
  title changes, not when a frame is drawn.
- **A row's picture is a snapshot, and the snapshot is the cheap option.** A live thumbnail would
  mean resampling a client's buffer into a small rectangle every frame it draws, plus a draw item
  whose signature changes whenever the client does — the panel repainting with the window. A
  snapshot (`cf:snapshot-window`, D52) allocates one small target *per window per opening*, on
  the session's own renderer so that a dma-buf has a picture at all (D242), draws the window's
  surface tree into it -- sub-surfaces included, from the same draw items a frame uses (D245) --
  downsamples with bilinear, copies the result out into an octet vector, and frees the target;
  drawing it afterwards is a 1:1 copy at the device size it was taken at, so a frame with an
  overlay open allocates nothing at all. The vectors belong to the switcher and die with it.
- Hot-path functions are compiled with `(optimize (speed 3) (safety 1))` and are periodically
  checked for new consing with `sb-ext:get-bytes-consed` around a scripted interaction.
- Benchmarks in `tests/perf/` assert: bytes consed per frame, per pointer motion, and per
  commit are all **zero** in steady state, and the build fails on regression.
