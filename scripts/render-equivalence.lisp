;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The render-equivalence gate: the GPU draws the same frame pixman draws.
;;;;
;;;; Run by scripts/render-equivalence.sh, which compiles the scale client and the
;;;; damage client and sets XDG_RUNTIME_DIR, CL_EQUIV_CLIENT and CL_DAMAGE_CLIENT.  The
;;;; shape of the check is the reason the renderer interface exists: the same scene,
;;;; the same calls, two renderers, and the pixels compared.  Nothing here knows which
;;;; renderer it is driving -- that is the whole claim.
;;;;
;;;; Six cases, chosen because each one is a different way for a GPU renderer to be
;;;; wrong: a client's buffer at 1:1 (texture upload and premultiplied blending), the
;;;; same buffer magnified (sampling), a buffer-scale-2 client on a scale-2 output (the
;;;; filter must not fire at all), two quarter turns (the transform table), and a
;;;; scene with an opaque stack, a translucent veil and the software cursor (solid
;;;; fills, clipping, and the bitmap path).
;;;;
;;;; Three more address ways for the *cache* inside the renderer to be wrong rather
;;;; than for a frame it draws: a client that damages one small rectangle at a time
;;;; (the damage-shaped upload, checked on pixels and on upload counters), the same
;;;; turned a quarter (the surface-to-buffer conversion), and a client keeping more
;;;; buffers alive than the cache may hold (the bound, the evictions, and what coming
;;;; back costs).
;;;;
;;;; Every comparison is exact: byte for byte, including the alpha channel.  A GPU
;;;; whose blending rounds differently would fail, and that is deliberate -- a
;;;; tolerance is a decision for whoever finds the first case that needs one, and
;;;; `differs by one LSB on a blended edge' should be argued, not assumed.  The first
;;;; differing byte and its neighbourhood are printed for exactly that argument.

(asdf:load-system "cl-compositor-framework")

(in-package #:cl-user)

(defparameter *client* (uiop:getenv "CL_EQUIV_CLIENT"))
(defparameter *damage-client* (uiop:getenv "CL_DAMAGE_CLIENT"))
(defparameter *directory* nil)
(defparameter *compositor* nil)
(defparameter *gl* nil)
(defparameter *failures* 0)
(defparameter *checks* 0)

;; Scene colours in premultiplied 0xAARRGGBB; *BACKGROUND* is the one every frame starts
;; from.
(defparameter *background* #xFF000000)
(defparameter *red* #xFFFF0000)
(defparameter *green* #xFF00FF00)
(defparameter *blue* #xFF0000FF)
(defparameter *white* #xFFFFFFFF)

(defun record-check (ok description &optional detail)
  (incf *checks*)
  (if ok
      (format t "  ok   ~A~@[ — ~A~]~%" description detail)
      (progn
        (incf *failures*)
        (format t "  FAIL ~A~@[ — ~A~]~%" description detail))))

;;; ---------------------------------------------------------------------------
;;; Running one scene on one renderer
;;; ---------------------------------------------------------------------------

(defmacro with-compositor ((renderer width height &key (scale 1)) &body body)
  "Evaluate BODY with a fresh headless compositor bound in *COMPOSITOR*.

The compositor is WIDTH by HEIGHT, drawn by RENDERER at output scale SCALE.  Its
display is closed when BODY leaves, however it leaves."
  `(let ((*compositor*
           (cf:make-headless-compositor
            :width ,width :height ,height :scale ,scale
            :display-name "wayland-0"
            :runtime-dir *directory*
            :background *background*
            :renderer ,renderer)))
     (unwind-protect (locally ,@body)
       (wayland.server:close-display (cf:compositor-display *compositor*)))))

(defun pump-for (seconds)
  (let ((deadline (+ (get-internal-real-time)
                     (* seconds internal-time-units-per-second)))
        (display (cf:compositor-display *compositor*)))
    (loop until (> (get-internal-real-time) deadline)
          do (wayland.server:run-once display :timeout 0.01))))

(defun wait-for-mapped-surface (&key (seconds 20))
  "Pump until a client's buffer is committed and mapped, giving up after SECONDS.

Returns true as soon as some surface is mapped and has a current buffer, and NIL when
the deadline passes first.

The frame has to be rendered *while the client is on screen*.  A gate that runs the
client to completion and then renders compares a frame with no client in it -- 40,000
pixels of background against 40,000 pixels of background -- and passes while the GPU
draws red and blue the wrong way round."
  (let ((deadline (+ (get-internal-real-time)
                     (* seconds internal-time-units-per-second)))
        (display (cf:compositor-display *compositor*)))
    (loop
      (when (some (lambda (surface)
                    (and (wayland.server:surface-mapped-p surface)
                         (wayland.server:surface-current-buffer surface)))
                  (cf:compositor-surfaces *compositor*))
        (return t))
      (when (> (get-internal-real-time) deadline)
        (return nil))
      (wayland.server:run-once display :timeout 0.01))))

(defun finish-client (process &key (status nil))
  "Pump until PROCESS exits, then return an exit code.

Returns STATUS when it is non-NIL and PROCESS's own exit code otherwise, and NIL after
killing PROCESS when it is still alive ten seconds later."
  (let ((deadline (+ (get-internal-real-time)
                     (* 10 internal-time-units-per-second))))
    (loop
      (unless (sb-ext:process-alive-p process)
        (return (or status (sb-ext:process-exit-code process))))
      (when (> (get-internal-real-time) deadline)
        (sb-ext:process-kill process 15)
        (return nil))
      (wayland.server:run-once (cf:compositor-display *compositor*) :timeout 0.01))))

(defun frame-from (renderer width height body &key (scale 1))
  "Return the octets of the frame BODY draws on RENDERER.

The compositor is WIDTH by HEIGHT with output scale SCALE; BODY fills it with a scene,
whose invalidated output is rendered once before its octets are read."
  (with-compositor (renderer width height :scale scale)
    (funcall body)
    (cf:invalidate-output *compositor*)
    (cf:render-frame *compositor*)
    (cf:frame-octets *compositor*)))

(defun client-frame-from (renderer width height arguments &key (scale 1))
  "Return the octets of the frame RENDERER draws while the scale client is on screen.

WIDTH and HEIGHT are the output size and SCALE its scale; ARGUMENTS are passed to the
client named by *CLIENT*.  The client is left running until the frame is drawn: it
commits one buffer and waits for its frame callback, which the render sends, and only
then exits -- so the pixels returned are the client's, and a case that quietly
photographs an empty screen cannot pass as a comparison."
  (with-compositor (renderer width height :scale scale)
    (setf (cf:compositor-cursor-visible-p *compositor*) nil)
    (let ((process (sb-ext:run-program *client* arguments :wait nil :output t :error t)))
      (unwind-protect
           (progn
             (unless (wait-for-mapped-surface)
               (error "the scale client never mapped a surface"))
             (cf:invalidate-output *compositor*)
             (cf:render-frame *compositor*)
             (let ((octets (cf:frame-octets *compositor*))
                   (status (finish-client process)))
               (unless (and status (zerop status))
                 (error "the scale client did not present a frame (exit ~A)" status))
               octets))
        (when (sb-ext:process-alive-p process)
          (sb-ext:process-kill process 15))))))

;;; ---------------------------------------------------------------------------
;;; Comparing two frames
;;; ---------------------------------------------------------------------------

(defun first-difference (a b)
  "Return the first index at which A and B differ, or NIL when neither differs in the
other's length."
  (loop for index below (min (length a) (length b))
        when (/= (aref a index) (aref b index))
          return index))

(defun describe-difference (a b index)
  "Describe the difference between A and B at the byte named by INDEX.

Returns a string holding the differing byte's index and pixel number, that pixel's word
in each frame, how many bytes differ in total, and the bytes around it."
  (let* ((pixel-start (- index (mod index 4)))
         (word-a (loop for offset below 4
                       for byte = (aref a (+ pixel-start offset))
                       for shift = (* 8 offset)
                       sum (ash byte shift)))
         (word-b (loop for offset below 4
                       for byte = (aref b (+ pixel-start offset))
                       for shift = (* 8 offset)
                       sum (ash byte shift)))
         (total (loop for i below (min (length a) (length b))
                      count (/= (aref a i) (aref b i)))))
    (format nil "first at byte ~D (pixel ~D): pixman #x~8,'0X, gl #x~8,'0X; ~D of ~D bytes differ~%         around it: pixman ~S~%                    gl     ~S"
            index (floor pixel-start 4) word-a word-b total (length a)
            (subseq a (max 0 (- pixel-start 4)) (min (length a) (+ pixel-start 16)))
            (subseq b (max 0 (- pixel-start 4)) (min (length b) (+ pixel-start 16))))))

(defun compare-frames (name reference gpu)
  "Record whether REFERENCE and GPU, frames of the same size, agree byte for byte.

NAME prefixes the check's description, and a failure reports the first differing byte
and the bytes around it."
  (let ((index (first-difference reference gpu)))
    (record-check (and (null index) (= (length reference) (length gpu)))
                  (format nil "~A: the GPU's frame equals pixman's" name)
                  (if index
                      (describe-difference reference gpu index)
                      (format nil "~D bytes, all equal" (length reference))))))

(defun compare (name width height body &key (scale 1))
  "Draw BODY's scene on the reference renderer and on *GL*, and compare the frames.

The compositor is WIDTH by HEIGHT with output scale SCALE, and NAME names the check.
The two frames are compared byte for byte."
  (compare-frames name
                  (frame-from nil width height body :scale scale)
                  (frame-from *gl* width height body :scale scale)))

;;; ---------------------------------------------------------------------------
;;; The cases
;;; ---------------------------------------------------------------------------

(defun count-word (octets word)
  "Return how many pixels of OCTETS hold WORD, a premultiplied 0xAARRGGBB value."
  (loop for index below (length octets) by 4
        count (= word (logior (aref octets index)
                              (ash (aref octets (1+ index)) 8)
                              (ash (aref octets (+ index 2)) 16)
                              (ash (aref octets (+ index 3)) 24)))))

(defun client-case (name width height &key (scale 1) arguments)
  "Compare the scale client's buffer as both renderers draw it, and show that it is there.

WIDTH and HEIGHT are the output size and SCALE its scale; ARGUMENTS are passed to the
client.  The client's own quadrants are red and blue, so a frame that contains neither
is a frame without the client in it, and a comparison of two such frames proves
nothing.  That is checked first, every time, because it is exactly how this gate passed
while the colours were wrong."
  (let ((reference (client-frame-from nil width height arguments :scale scale)))
    (record-check (and (plusp (count-word reference #xFFFF0000))
                       (plusp (count-word reference #xFF0000FF)))
                  (format nil "~A: the client's red and blue are in the frame" name)
                  (format nil "red ~D px, blue ~D px"
                          (count-word reference #xFFFF0000)
                          (count-word reference #xFF0000FF)))
    (compare-frames name reference
                    (client-frame-from *gl* width height arguments :scale scale))))

(defun the-client-cases ()
  (format t "~%1. a client buffer at 1:1 (texture upload, premultiplied blending)~%")
  (client-case "client at scale 1" 200 200 :arguments (list "--attach" "0,0"))

  (format t "~%2. the same buffer magnified on a scale-2 output (sampling)~%")
  (client-case "client magnified 2x" 200 200 :scale 2 :arguments (list "--attach" "0,0"))

  (format t "~%3. a buffer-scale-2 client on a scale-2 output (1:1, no filter)~%")
  (client-case "client at buffer scale 2" 200 200 :scale 2
               :arguments (list "--scale" "2" "--attach" "0,0"))

  (format t "~%4. transform 90 (the transform table)~%")
  (client-case "client turned 90" 200 200
               :arguments (list "--transform" "1" "--attach" "0,0"))

  (format t "~%5. transform 180~%")
  (client-case "client turned 180" 200 200
               :arguments (list "--transform" "2" "--attach" "0,0")))

(defun the-scene-case ()
  (format t "~%6. a scene: opaque stack, translucent veil, and the software cursor~%")
  (compare "scene with a veil and a cursor" 120 90
           (lambda ()
             (let ((scene (cf:compositor-scene *compositor*)))
               (cf.scene:scene-add-node scene
                                        (cf.scene:make-rect-node 100 70 #xFF00FF00)
                                        :x 10 :y 10)
               (cf.scene:scene-add-node scene
                                        (cf.scene:make-rect-node 40 30 #xFF0000FF)
                                        :x 40 :y 40)
               (cf.scene:scene-add-node scene
                                        (cf.scene:make-rect-node 20 20 #x80808080)
                                        :x 70 :y 5)
               ;; The cursor is a bitmap rather than a buffer: the other drawing
               ;; path, and the one where premultiplied alpha has to survive.
               (setf (cf:compositor-cursor-visible-p *compositor*) t)
               (cf.scene:set-node-position
                (cf.scene:scene-cursor (cf:compositor-scene *compositor*)) 33 22)))))

;;; ---------------------------------------------------------------------------
;;; The copy repair
;;; ---------------------------------------------------------------------------
;;
;; Two buffers alternate, so the second one is repaired by copying the first.  The
;; claim to pin is that the copy is *exactly* the frame it stands for: a copy that
;; flipped a row, or sampled the wrong corner, would produce a frame that no
;; comparison of full repaints would ever catch, because nothing else draws that way.
(defun repaired-and-painted (renderer width height)
  "Return two octet vectors: a frame repaired by copying, and the same frame painted whole.

RENDERER draws the targets, or the reference renderer when it is NIL; WIDTH and HEIGHT
are the target size.  Neither renderer draws a scene here -- this is about the copy
itself -- so the frames are a background and two rectangles, with a translucent veil
painted *over the copied pixels*, because blending over a copied frame is the one thing
a wrong copy would turn into a subtly wrong colour rather than a visibly wrong corner."
  (let* ((renderer (or renderer (cf.render:reference-renderer)))
         (a (cf.render:make-target width height :renderer renderer))
         (b (cf.render:make-target width height :renderer renderer))
         (c (cf.render:make-target width height :renderer renderer))
        (whole (cf.render:make-region :width width :height height)))
    (unwind-protect
         (progn
           (flet ((paint (target)
                    (cf.render:fill-target target *background*)
                    (cf.render:fill-rect target 8 8 60 40 #xFF00FF00)
                    (cf.render:fill-rect target 40 30 40 30 #xFF0000FF))
                  (veil (target)
                    (cf.render:fill-rect target 20 20 50 50 #x80808080)))
             (paint a)
             (cf.render:copy-target-region a b whole)
             (veil b)
             (paint c)
             (veil c))
           (values (cf.render:target-octets-copy b)
                   (cf.render:target-octets-copy c)))
      (cf.render:destroy-target a)
      (cf.render:destroy-target b)
      (cf.render:destroy-target c)
      (cf.render:destroy-region whole))))

(defun the-copy-case ()
  (format t "~%7. a buffer repaired by copying the other, against a full repaint (D74)~%")
  (let ((width 120) (height 90))
    (multiple-value-bind (pixman-copied pixman-painted)
        (repaired-and-painted nil width height)
      (multiple-value-bind (gpu-copied gpu-painted)
          (repaired-and-painted *gl* width height)
        (let ((index (first-difference pixman-copied pixman-painted)))
          (record-check (null index)
                        "pixman: a copied frame equals the same frame painted whole"
                        (if index
                            (describe-difference pixman-copied pixman-painted index)
                            (format nil "~D bytes, all equal" (length pixman-copied)))))
        (let ((index (first-difference gpu-copied gpu-painted)))
          (record-check (null index)
                        "the GPU: a copied frame equals the same frame painted whole"
                        (if index
                            (describe-difference gpu-copied gpu-painted index)
                            (format nil "~D bytes, all equal" (length gpu-copied)))))
        (let ((index (first-difference pixman-copied gpu-copied)))
          (record-check (null index)
                        "and the GPU's copied frame equals pixman's"
                        (if index
                            (describe-difference pixman-copied gpu-copied index)
                            (format nil "~D bytes, all equal" (length pixman-copied)))))))))

;;; ---------------------------------------------------------------------------
;;; The per-buffer texture cache
;;; ---------------------------------------------------------------------------
;;
;; Two claims, and each needs its own evidence.  The *pixels*: a full repaint drawn
;; from a texture uploaded three commits ago has to equal the frame pixman draws by
;; reading the client's mapping now.  The *reading*: a renderer that keeps the texture
;; must not read the client's memory for pixels the client did not change, and that is
;; countable, so the upload counters are the other half.  A gate that checked only
;; pixels would pass with a cache that re-uploaded everything; a gate that checked only
;; the counters would pass with a cache that uploaded the wrong pixels.
;;
;; The frames are the compositor's own: a commit marks the output dirty and the reactor
;; draws a frame at the end of the cycle, so this gate pumps rather than calling
;; RENDER-FRAME and reads the counters afterwards.  That is also the shape a real
;; session has, which makes the numbers quoted in the evidence the numbers a session
;; produces.

(defparameter *damage-changes* 3
  "How many rectangles CL_DAMAGE_CLIENT changes after its first frame (its own table).")

(defun upload-statistics (renderer)
  "Return the calls and octets RENDERER has read from client memory.

Only the GPU renderer counts them; any other RENDERER returns zero for both."
  (if (typep renderer 'cf.render.gles2:gles2-renderer)
      (values (cf.render.gles2:gles2-renderer-upload-count renderer)
              (cf.render.gles2:gles2-renderer-upload-bytes renderer))
      (values 0 0)))

(defun reset-upload-statistics (renderer)
  (when (typep renderer 'cf.render.gles2:gles2-renderer)
    (setf (cf.render.gles2:gles2-renderer-upload-count renderer) 0
          (cf.render.gles2:gles2-renderer-upload-bytes renderer) 0)))

(defun pump-until (predicate what &key (seconds 30))
  "Pump the display until PREDICATE answers true, or signal an error after SECONDS.

WHAT names the awaited event, and the error says that it never happened."
  (let ((deadline (+ (get-internal-real-time)
                     (* seconds internal-time-units-per-second))))
    (loop
      (when (funcall predicate)
        (return t))
      (when (> (get-internal-real-time) deadline)
        (error "~A never happened" what))
      (wayland.server:run-once (cf:compositor-display *compositor*) :timeout 0.01))))

(defun next-client-line (process what)
  "Return the next line PROCESS has printed, pumping the display meanwhile.

WHAT names the line being waited for, for the error when it never comes.  The client
prints a line and then commits, and prints the next one only after the frame callback
for that commit has arrived -- so a line is also a statement that the previous frame was
presented.  Waiting on the pipe rather than on a predicate about compositor state is
what makes this gate's steps distinguishable: a commit's damage is created and paid
inside one reactor cycle, and a predicate would never see it."
  (pump-until (lambda () (listen (sb-ext:process-output process))) what)
  (read-line (sb-ext:process-output process) nil nil))

(defun damage-client-run (renderer width height &key (transform 0))
  "Run the damage client on RENDERER and return the frame, with what reading it cost.

WIDTH and HEIGHT are the output size; TRANSFORM turns the client's buffer, so the damage
it sends is stated in surface coordinates that are not the buffer's -- the conversion a
renderer has to make to know which of its copy's pixels are stale.

The client paints the whole buffer, then three small rectangles, then parks -- a commit
that changes nothing and waits for one more frame.  Every frame between is drawn by the
compositor's own frame clock, so the counters count what a session would really read.
The last frame is forced to be a *full repaint*: it paints every pixel of the client's
window out of the texture the renderer kept, which is the claim, and it must read
nothing at all.

Returns (values OCTETS TOTAL-CALLS TOTAL-BYTES FINAL-CALLS FINAL-BYTES)."
  (unless *damage-client*
    (error "no CL_DAMAGE_CLIENT; the driver script compiles it"))
  (with-compositor (renderer width height)
    (setf (cf:compositor-cursor-visible-p *compositor*) nil)
    (reset-upload-statistics renderer)
    (let ((process (sb-ext:run-program *damage-client*
                                       (list "--transform" (princ-to-string transform))
                                       :wait nil
                                       :output :stream :error :output)))
      (unwind-protect
           (progn
             (unless (wait-for-mapped-surface)
               (error "the damage client never mapped a surface"))
             ;; One line per painted frame, in the client's own order; the last says it
             ;; has parked.  The count is checked, because a client that painted fewer
             ;; frames than it was asked for would make the counters below easy to pass.
             (let ((painted 0))
               (loop
                 for line = (next-client-line process "the client's next frame")
                 do (cond
                      ((null line)
                       (error "the damage client stopped talking before it parked"))
                      ((search "parked" line)
                       (unless (= painted (1+ *damage-changes*))
                         (error "the damage client painted ~D frames, not ~D"
                                painted (1+ *damage-changes*)))
                       (return t))
                      ((search "damage-client: frame" line)
                       (incf painted))
                      (t
                       (error "the damage client said ~S instead of painting a frame"
                              line)))))
             (multiple-value-bind (total-calls total-bytes) (upload-statistics renderer)
               ;; The frame this forces is the one the client is waiting for: full
               ;; repaint, nothing damaged since the texture was last brought up to date.
               (reset-upload-statistics renderer)
               (let ((before (cf:compositor-frame-count *compositor*)))
                 (cf:invalidate-output *compositor*)
                 (pump-until (lambda ()
                               (> (cf:compositor-frame-count *compositor*) before))
                             "the forced full repaint")
                 ;; Read before the client goes: the disconnect removes its window, and
                 ;; the frame after that is a picture of a screen the client has left.
                 (multiple-value-bind (final-calls final-bytes) (upload-statistics renderer)
                   (let ((octets (cf:frame-octets *compositor*))
                         (status (finish-client process)))
                     ;; The client exits 0 only after the frame callback this repaint
                     ;; fires, so this is also the statement that the frame above was
                     ;; presented while the client was still waiting for it.
                     (unless (and status (zerop status))
                       (error "the damage client did not finish (exit ~A)" status))
                     (values octets total-calls total-bytes final-calls final-bytes))))))
        (when (sb-ext:process-alive-p process)
          (sb-ext:process-kill process 15))))))

(defun check-damage-sequence (name transform)
  "Run both renderers through the damage client turned by TRANSFORM, and check both claims.

NAME names the checks; TRANSFORM is the client's transform, so that the second run
exercises the surface-to-buffer conversion."
  (let ((change-bytes (+ (* 10 6 4) (* 12 7 4) (* 9 9 4)))
        (change-calls (+ 6 7 9))
        (whole-buffer (* 64 48 4)))
    (multiple-value-bind (reference-octets reference-calls reference-bytes)
        (damage-client-run nil 200 200 :transform transform)
      (declare (ignore reference-calls reference-bytes))
      (multiple-value-bind (gpu-octets total-calls total-bytes final-calls final-bytes)
          (damage-client-run *gl* 200 200 :transform transform)
        (compare-frames (format nil "~A: the final full repaint" name)
                        reference-octets gpu-octets)
        ;; Anti-vacuity, the same rule as the client cases: the frames being compared
        ;; have to contain the client's pixels and the changes it made, or they are two
        ;; pictures of an empty screen that agree with each other.
        (record-check (and (= 60 (count-word reference-octets #xFFFF00FF))
                           (= 84 (count-word reference-octets #xFF00FFFF))
                           (= 81 (count-word reference-octets #xFFFFFF00)))
                      (format nil "~A: all three changed rectangles are in the frame" name)
                      (format nil "magenta ~D px, cyan ~D px, yellow ~D px"
                              (count-word reference-octets #xFFFF00FF)
                              (count-word reference-octets #xFF00FFFF)
                              (count-word reference-octets #xFFFFFF00)))
        ;; The cache's claim, from the renderer that counts what it read.
        (record-check (= total-bytes (+ whole-buffer change-bytes))
                      (format nil "~A: reads the buffer once, then only what the client damaged"
                              name)
                      (format nil "~D octets: ~D whole buffer + ~D for the rectangles"
                              total-bytes whole-buffer change-bytes))
        (record-check (= total-calls (+ 1 change-calls))
                      (format nil "~A: one call plus one per damaged row" name)
                      (format nil "~D calls" total-calls))
        (record-check (and (zerop final-calls) (zerop final-bytes))
                      (format nil "~A: a full repaint of an unchanged buffer reads nothing"
                              name)
                      (format nil "~D call(s), ~D octets, every pixel of the window painted"
                              final-calls final-bytes))))))

(defun the-cache-case ()
  (format t "~%8. a client's buffer: one texture, uploaded only where it damaged (D81)~%")
  ;; Untransformed, then turned a quarter: the client's damage is stated in surface
  ;; coordinates either way, and only the second run exercises the conversion that a
  ;; renderer has to make before it may trust its copy.
  (check-damage-sequence "untransformed" 0)
  (check-damage-sequence "turned 90" 1))

;;; ---------------------------------------------------------------------------
;;; What the cache gives back
;;; ---------------------------------------------------------------------------
;;
;; The cache lives until its buffer dies, and a client that keeps a pool of buffers --
;; more than double buffering, a pool per resize, a video player rotating a handful of
;; large buffers -- grows it for as long as it draws.  The bound is a byte budget and
;; the policy is least-recently-drawn over passes of drawing, with the pass that is
;; starting and the one before it exempt.  Three claims, and none of them implies the
;; others:
;;
;;   * the pixels: a buffer that was given back and comes back again is re-read whole,
;;     so its frame is the picture -- compared byte for byte against the reference
;;     renderer reading the same mappings;
;;   * the bound: the bytes and entry count the renderer holds, sampled after every
;;     frame, never exceed the budget plus one buffer -- the buffer the pass that just
;;     ran allocated, which the next pass's sweep takes away;
;;   * that the bound was *reached*: evictions happened.  Without this a cache that
;;     never evicted would pass the first two by not being exercised, which is the
;;     anti-vacuity lesson in another costume.

(defparameter *damage-buffer-bytes* (* 64 48 4)
  "One buffer of the damage client: 64x48 ARGB8888, what a cache entry costs it.")

(defparameter *damage-cycle-buffers* 8
  "How many buffers the eviction case keeps alive: more than the budget may hold.")

(defparameter *damage-cycle-budget* (* 3 *damage-buffer-bytes*)
  "The cache budget the eviction case runs with: three of the client's buffers.

Small on purpose.  Reaching the 64 MiB default would take five hundred of these buffers,
and a gate that allocates five hundred buffers to make a policy run is a gate that takes
minutes to say what three buffers say exactly.")

(defun cache-statistics (renderer)
  "Return the bytes held, entries kept and textures given back by RENDERER's cache.

Only the GPU renderer caches; any other RENDERER returns zero for all three."
  (if (typep renderer 'cf.render.gles2:gles2-renderer)
      (values (cf.render.gles2:gles2-renderer-shm-cache-bytes renderer)
              (cf.render.gles2:gles2-renderer-shm-cache-count renderer)
              (cf.render.gles2:gles2-renderer-shm-cache-evictions renderer))
      (values 0 0 0)))

(defun damage-client-cycle-run (renderer width height buffers)
  "Run the damage client cycling BUFFERS buffers on RENDERER and return the frame.

WIDTH and HEIGHT are the output size, and the cache's cost comes back with the frame.
The client goes through a whole-buffer frame per buffer and then the three changed
rectangles, each into the buffer it damages, and parks.  After every frame the cache's
cost is sampled, so the peaks returned are peaks and not a final reading that a sweep
has already tidied up.

Returns (values OCTETS MAX-BYTES MAX-ENTRIES EVICTIONS FINAL-CALLS FINAL-BYTES)."
  (unless *damage-client*
    (error "no CL_DAMAGE_CLIENT; the driver script compiles it"))
  (with-compositor (renderer width height)
    (setf (cf:compositor-cursor-visible-p *compositor*) nil)
    (reset-upload-statistics renderer)
    (let ((process (sb-ext:run-program *damage-client*
                                       (list "--buffers" (princ-to-string buffers))
                                       :wait nil :output :stream :error :output))
          (max-bytes 0)
          (max-entries 0))
      (unwind-protect
           (progn
             (unless (wait-for-mapped-surface)
               (error "the damage client never mapped a surface"))
             (let ((painted 0))
               (loop
                 for line = (next-client-line process "the client's next frame")
                 do (cond
                      ((null line)
                       (error "the damage client stopped talking before it parked"))
                      ((search "parked" line)
                       (unless (= painted (+ buffers *damage-changes*))
                         (error "the damage client painted ~D frames, not ~D"
                                painted (+ buffers *damage-changes*)))
                       (return t))
                      ((search "damage-client: frame" line)
                       (incf painted))
                      (t
                       (error "the damage client said ~S instead of painting a frame"
                              line)))
                    ;; What the cache cost at the end of the pass that frame was
                    ;; drawn in: the peak, because the next pass's sweep is what
                    ;; brings it down again.
                    (multiple-value-bind (bytes entries) (cache-statistics renderer)
                      (setf max-bytes (max max-bytes bytes)
                            max-entries (max max-entries entries)))))
             ;; The parked commit names no damage, so this is the full repaint the
             ;; client is waiting for: every pixel of the window out of a texture the
             ;; cache may have given back and taken again.
             (reset-upload-statistics renderer)
             (let ((before (cf:compositor-frame-count *compositor*)))
               (cf:invalidate-output *compositor*)
               (pump-until (lambda ()
                             (> (cf:compositor-frame-count *compositor*) before))
                           "the forced full repaint"))
             (multiple-value-bind (final-calls final-bytes) (upload-statistics renderer)
               (let ((octets (cf:frame-octets *compositor*))
                     (evictions (nth-value 2 (cache-statistics renderer)))
                     (status (finish-client process)))
                 (unless (and status (zerop status))
                   (error "the damage client did not finish (exit ~A)" status))
                 (values octets max-bytes max-entries evictions
                         final-calls final-bytes))))
        (when (sb-ext:process-alive-p process)
          (sb-ext:process-kill process 15))))))

(defun check-cache-eviction ()
  "Check eight buffers under a three-buffer budget: the bound, the pixels, and the re-read."
  (let* ((buffer-bytes *damage-buffer-bytes*)
         (budget *damage-cycle-budget*)
         (buffers *damage-cycle-buffers*)
         (renderer (cf.render.gles2:make-gles2-renderer :shm-cache-budget budget)))
    (unwind-protect
         (multiple-value-bind (reference-octets)
             (damage-client-cycle-run nil 200 200 buffers)
           (multiple-value-bind (gpu-octets max-bytes max-entries evictions
                                 final-calls final-bytes)
               (damage-client-cycle-run renderer 200 200 buffers)
             (compare-frames "eviction: the final full repaint"
                             reference-octets gpu-octets)
             ;; Anti-vacuity, as in the cache case: the frame being compared has to
             ;; contain the client's pixels.  The last change went into the last buffer
             ;; the client attached, so the yellow rectangle is the one in the picture.
             (record-check (= 81 (count-word reference-octets #xFFFFFF00))
                           "eviction: the last changed rectangle is in the frame"
                           (format nil "yellow ~D px, magenta ~D, cyan ~D"
                                   (count-word reference-octets #xFFFFFF00)
                                   (count-word reference-octets #xFFFF00FF)
                                   (count-word reference-octets #xFF00FFFF)))
             (record-check (<= max-bytes (+ budget buffer-bytes))
                           "eviction: the cache never held more than its budget plus one buffer"
                           (format nil "~D bytes at most, budget ~D + ~D for the new one; ~D buffers would be ~D"
                                   max-bytes budget buffer-bytes buffers
                                   (* buffers buffer-bytes)))
             (record-check (<= max-entries (1+ (floor budget buffer-bytes)))
                           "eviction: and never more entries than the budget allows"
                           (format nil "~D entries at most, ~D buffers cycled"
                                   max-entries buffers))
             (record-check (plusp evictions)
                           "eviction: the budget was reached and textures were given back"
                           (format nil "~D evictions" evictions))
             (record-check (and (zerop final-calls) (zerop final-bytes))
                           "eviction: the buffer drawn last is read once, then not at all"
                           (format nil "~D call(s), ~D octets for the forced full repaint"
                                   final-calls final-bytes))))
      (cf.render.gles2:close-gles2-renderer renderer))))

(defun the-eviction-case ()
  (format t "~%9. a cache with a bound: what it gives back, and what it re-reads (D82)~%")
  (check-cache-eviction))

(defun main ()
  ;; The socket goes where the client will look for it: the driver script's
  ;; XDG_RUNTIME_DIR, which it also hands to the child.
  (setf *directory* (uiop:getenv "XDG_RUNTIME_DIR"))
  (unless (and *directory* (plusp (length *directory*)))
    (format t "  FAIL no XDG_RUNTIME_DIR; the driver script provides one~%")
    (uiop:quit 1))
  (format t "render-equivalence: the GPU's frame against pixman's (phase 5, D70)~%")
  (handler-case (setf *gl* (cf.render.gles2:make-gles2-renderer))
    (cf.render.gles2:gles2-error (condition)
      (format t "  SKIP no GPU renderer on this machine: ~A~%"
              (cf.render.gles2:gles2-error-detail condition))
      (uiop:quit 77))
    (error (condition)
      (format t "  FAIL opening the GPU renderer signalled ~A: ~A~%"
              (type-of condition) condition)
      (uiop:quit 1)))
  (unwind-protect
       (handler-case
           (progn (the-client-cases)
                  (the-scene-case)
                  (the-copy-case)
                  (the-cache-case)
                  (the-eviction-case))
         (error (condition)
           (format t "  FAIL the comparison itself failed: ~A~%" condition)
           (incf *failures*)))
    (cf.render.gles2:close-gles2-renderer *gl*))
  (format t "  ---- ~D checks, ~D failed~%" *checks* *failures*)
  (uiop:quit (if (and (zerop *failures*) (plusp *checks*)) 0 1)))

(main)
