;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The damage history measured on a card: does a buffer repaint only what changed
;;;; since *that* buffer was last scanned out?
;;;;
;;;; Run by scripts/damage-probe.sh, from a text console whose login owns the seat.
;;;; Exit status: 0 pass, 1 fail, 77 skip.
;;;;
;;;; A single rendered frame is always full, so one frame cannot answer this question.
;;;; The probe takes the card the way the gates do (a seat, one open, never a second
;;;; descriptor), installs the VT frame hooks the desktop installs, and flips a
;;;; sequence of frames while the pointer moves.  Per frame it prints the buffer, the
;;;; damage box the compositor reported, whether the frame flipped, and the buffer's
;;;; place in the history.  Then it writes a sentinel into the buffer the next frame
;;;; will draw into -- the one *not* on screen -- and reads pixels back out afterwards:
;;;; a dumb buffer on a real card is still host memory, so the pixel claim is checkable
;;;; here and not only against a fake card.
;;;;
;;;; The sequence is the argument:
;;;;
;;;;   1-2   neither buffer has a past, so both are painted whole
;;;;   3     the pointer moves; the box reaches back to where it was, and is not the mode
;;;;   4-5   small moves; each draws into a buffer two frames old, and stays small --
;;;;         the two-buffer rotation is not degrading to full every frame
;;;;   6     the pointer stops: this frame is NOT empty, because its buffer missed
;;;;         frame 5's change and owes exactly that, and nothing more
;;;;   7     idle again: owes nothing, changed nothing, so it is drawn and not flipped,
;;;;         but it still takes a frame number
;;;;   8     the sentinel frame: the damage box is repainted whole, the rest of the
;;;;         buffer is not
;;;;
;;;; A card is taken only when it is virtual, or named in CL_DRM_MODESET_CARD with
;;;; CL_DRM_MODESET_ALLOW=1; a seat another compositor owns is a SKIP, not a failure.

(asdf:load-system "cl-compositor-framework")

(in-package #:cl-user)

;;; ---------------------------------------------------------------------------
;;; The probe's own vocabulary (the same shape as scripts/drm-tinywl-gate.lisp)
;;; ---------------------------------------------------------------------------

(defparameter *checks* 0)
(defparameter *failures* 0)

(defparameter *compositor* nil
  "The compositor the frame helpers report from; bound once the output is up.")

(defun check (value description &rest arguments)
  (incf *checks*)
  (if value
      (format t "  ok   ~A~%" (apply #'format nil description arguments))
      (progn
        (incf *failures*)
        (format t "  FAIL ~A~%" (apply #'format nil description arguments)))))

(defun note (description &rest arguments)
  (format t "       ~A~%" (apply #'format nil description arguments)))

(defun skip (description &rest arguments)
  (format t "damage-probe: skip ~A~%" (apply #'format nil description arguments))
  (uiop:quit 77))

(defun finish ()
  (format t "~&damage-probe: ~D checks, ~D failed~%" *checks* *failures*)
  (uiop:quit (if (plusp *failures*) 1 0)))

(defun fd-count ()
  (length (uiop:directory-files #p"/proc/self/fd/")))

(defun box-area (box)
  (if (consp box) (* (third box) (fourth box)) most-positive-fixnum))

(defun box-inside-p (inner outer)
  "Reports whether box INNER lies wholly within box OUTER.

Both boxes are (X Y WIDTH HEIGHT) lists.  Returns true only when INNER is a box and its
right and bottom edges do not pass OUTER's; when either argument is not a box, false."
  (and (consp inner) (consp outer)
       (<= (first outer) (first inner))
       (<= (second outer) (second inner))
       (<= (+ (first inner) (third inner)) (+ (first outer) (third outer)))
       (<= (+ (second inner) (fourth inner)) (+ (second outer) (fourth outer)))))

(defun box-description (box)
  (cond ((eq box :full) ":full")
        ((null box) "nothing")
        (t (format nil "(~D ~D ~D ~D)" (first box) (second box)
                   (third box) (fourth box)))))

(defun count-colour (buffer x y width height colour)
  "Counts the pixels in a box that hold COLOUR.

BUFFER is a dumb buffer, X and Y are the box's top left, WIDTH and HEIGHT its size,
and COLOUR an ARGB value.  Returns the count, which is a claim the pixels make rather
than one the code makes."
  (loop for py from y below (+ y height)
        sum (loop for px from x below (+ x width)
                  count (= colour (cf.backend.drm:dumb-buffer-pixel buffer px py)))))

(defun partial ()
  (cf:compositor-partial-frame-count *compositor*))

;;; ---------------------------------------------------------------------------
;;; Which card, and taking it through the seat
;;; ---------------------------------------------------------------------------

(defun card-of (path)
  (string-right-trim "/" (file-namestring path)))

(defun choose-card ()
  "Returns the first card this probe is willing to take, and its driver.

The result is a list of the card's device path and its driver name; when no card
qualifies, the probe exits with status 77.

The same two-setting rule the DRM gates use: a virtual driver is a yes, and anything
else needs the card named in CL_DRM_MODESET_CARD and CL_DRM_MODESET_ALLOW set to 1,
because taking somebody's screen must take two deliberate acts."
  (let ((paths (cf.backend.drm:drm-device-paths))
        (named (uiop:getenv "CL_DRM_MODESET_CARD"))
        (allowed (equal (uiop:getenv "CL_DRM_MODESET_ALLOW") "1"))
        (candidates '()))
    (dolist (path paths)
      (let ((driver (handler-case (cf.backend.drm:drm-driver-at path)
                      (cf.backend.drm:drm-error () nil))))
        (when (and driver
                   (or (cf.backend.drm:drm-virtual-driver-p driver)
                       (and allowed (equal named path))))
          (push (list path driver) candidates))))
    (unless candidates
      (skip "no card this probe may take~@[ (cards: ~{~A~^, ~})~]; load vkms, or name a card with CL_DRM_MODESET_CARD=/dev/dri/cardN and CL_DRM_MODESET_ALLOW=1"
            (mapcar #'card-of paths)))
    (first candidates)))

(defun seat-errno (condition)
  (and (typep condition 'cf.session:session-error)
       (cf.session:session-error-errno condition)))

(defun open-seat ()
  (handler-case
      (let ((session (cf.session:open-session :name "seat0")))
        (unless (cf.session:session-enabled-p session)
          (cf.session:close-session session)
          (skip "the seat opened but is not enabled (state ~A): run this from a text console whose login owns the seat"
                (cf.session:session-state-string session)))
        session)
    (cf.session:session-error (condition)
      (skip "the seat was refused (errno ~A): run this from a console session logind may hand the seat to"
            (seat-errno condition)))))

(defun open-seat-device (session path)
  "Returns the seat's descriptor for PATH, adopted without opening the path again.

SESSION is the open seat and PATH is the card's device path.  Returns (values DEVICE
ID): DEVICE is the DRM device opened over the descriptor the seat holds, and ID is the
seat's handle for it.  The handle is given back when the adoption fails, so a failure
leaves the seat as it was."
  (multiple-value-bind (fd id) (cf.session:open-session-device session path)
    (handler-case
        (values (cf.backend.drm:open-drm-device-from-fd fd :path path) id)
      (error (condition)
        (ignore-errors (cf.session:close-session-device session id))
        (error condition)))))

;;; ---------------------------------------------------------------------------
;;; Frames
;;; ---------------------------------------------------------------------------

(defun report-frame (output scanout label)
  "Draws and presents one frame, and reports what the compositor answered.

OUTPUT is the VT output and SCANOUT its scanout; LABEL names the frame in the printed
line.  The buffer is read from the scanout *before* the render, because that is the one
the VT preparer will pick (it calls DRM-SCANOUT-NEXT-BUFFER itself), and because
CF:RENDER-FRAME answers the pixman target it drew through, not the buffer behind it.

Returns (values DAMAGE-BOUNDS TARGET FLIPPED-P): DAMAGE-BOUNDS is the box the
compositor reported, :FULL when the frame is full, or NIL when it reported no damage;
TARGET is the pixman target the frame drew through; and FLIPPED-P says whether the
scanout's flip count moved."
  (let* ((number (1+ (cf:compositor-frame-count *compositor*)))
         (buffer (cf.backend.drm:drm-scanout-next-buffer scanout))
         (flips-before (cf.backend.drm:drm-scanout-frames scanout))
         (target (cf:render-frame *compositor*))
         (bounds (cf:output-damage-bounds *compositor*))
         (flips (cf.backend.drm:drm-scanout-frames scanout)))
    (note "frame ~D (~A): buffer ~A, damage ~A, ~:[drawn, not flipped~;flipped~], flips ~D, sequence ~D, partial ~D"
          number label
          (cf.backend.drm:dumb-buffer-framebuffer-id buffer)
          (box-description bounds)
          (/= flips-before flips) flips
          (cf.backend.vt:vt-output-frame-sequence output)
          (partial))
    (values bounds target (/= flips-before flips))))

(defun measure-rotation (output scanout width height)
  "Runs the frames that answer the damage question on this card.

OUTPUT is the VT output and SCANOUT its scanout; WIDTH and HEIGHT are the mode.  The
pointer moves between frames through the compositor's injection hook, and each frame is
drawn, presented and checked.  The return value is not used."
  (let ((x (floor width 8))
        (y (floor height 8))
        (last-bounds nil))
    ;; 1-2: neither buffer has a past, so both are painted whole.
    (multiple-value-bind (b1 t1) (report-frame output scanout "nothing moved yet")
      (check (eq b1 :full) "the first frame paints its buffer whole (~A)" (box-description b1))
      (check t1 "and it was presented")
      (check (= 0 (partial)) "no partial frame yet"))
    (multiple-value-bind (b2) (report-frame output scanout "still nothing moved")
      (check (eq b2 :full)
             "the second frame paints the other buffer whole too (~A), because it has never been drawn"
             (box-description b2)))

    ;; 3: the pointer moves for the first time.  The box reaches back to where it
    ;; was, and is not the whole output.
    (cf:inject-pointer-motion *compositor* x y)
    (let ((before (partial)))
      (multiple-value-bind (b3 t3) (report-frame output scanout "pointer moved")
        (check (= (1+ before) (partial)) "the third frame is counted as partial")
        (check (consp b3) "and its damage is a box, not the whole output: ~A"
               (box-description b3))
        (check (< (box-area b3) (* width height))
               "the box is smaller than the mode (~D of ~D pixels)"
               (box-area b3) (* width height))
        (check t3 "and it was presented")
        (setf last-bounds b3)))

    ;; 4-5: small moves.  On a two-buffer rotation each of these draws into a buffer
    ;; two frames old; a box a few cursor widths wide is the whole claim.
    (dotimes (i 2)
      (cf:inject-pointer-motion *compositor* (+ x (* 20 (1+ i))) y)
      (let ((before (partial)))
        (multiple-value-bind (bounds) (report-frame output scanout "pointer moved a little")
          (check (= (1+ before) (partial)) "a small move is counted as partial")
          (check (and (consp bounds) (< (box-area bounds) (* width 256)))
                 "and repaints only a small box (~A, ~D pixels)"
                 (box-description bounds) (box-area bounds))
          (setf last-bounds bounds))))

    ;; 6: the pointer stops.  This frame is NOT empty: it draws into the buffer that
    ;; was last shown two frames ago, so it owes that frame's change -- the union of
    ;; the box the cursor left and the box it arrived in, and no more.  That
    ;; obligation is the difference between a partial repaint and a full one.
    (let ((before (partial)))
      (multiple-value-bind (b6 t6 flipped) (report-frame output scanout "pointer stopped")
        (declare (ignore t6))
        (check flipped "an idle frame still flips when this buffer missed the last change")
        (check (and (consp b6) (box-inside-p b6 last-bounds)
                    (< (box-area b6) (box-area last-bounds)))
               "and it repaints only the change it missed (~A), not the merged box it was shown (~A)"
               (box-description b6) (box-description last-bounds))
        (check (= (1+ before) (partial)) "and it is counted as partial")))

    ;; 7: idle again.  The buffer missed an unchanged frame, owes nothing and changes
    ;; nothing: drawing is cheap, a flip is a vblank's wait.
    (let ((sequence (cf.backend.vt:vt-output-frame-sequence output)))
      (multiple-value-bind (b7 target flipped) (report-frame output scanout "still stopped")
        (declare (ignore target))
        (check (not flipped) "a frame with nothing owed and nothing changed is not flipped")
        (check (null b7) "and it has no damage at all (~A)" (box-description b7))
        (check (= (1+ sequence) (cf.backend.vt:vt-output-frame-sequence output))
               "but it took a frame number (sequence ~D -> ~D)"
               sequence (cf.backend.vt:vt-output-frame-sequence output))))))

(defun measure-sentinel (output scanout width height)
  "Fills the buffer the next frame will draw into, then checks what the frame leaves.

OUTPUT is the VT output and SCANOUT its scanout; WIDTH and HEIGHT are the mode.  A dumb
buffer on a real card is still host memory, so the sentinel is readable here; the
buffer filled is the one *not* on screen, so nothing flickers.  The return value is
not used."
  (let* ((x (floor width 8))
         (y (floor height 8))
         (buffer (cf.backend.drm:drm-scanout-next-buffer scanout))
         (sentinel #xFF5A5A5A)
         (old-x (+ x 40))
         (new-x (+ x 60))
         (before (partial)))
    (cf.render:fill-target (cf.backend.vt:vt-output-frame-target output buffer)
                                  sentinel)
    (cf:inject-pointer-motion *compositor* new-x y)
    (let ((flips-before (cf.backend.drm:drm-scanout-frames scanout)))
      (cf:render-frame *compositor*)
      (note "frame ~D (sentinel): buffer ~A, damage ~A, flips ~D"
            (cf:compositor-frame-count *compositor*)
            (cf.backend.drm:dumb-buffer-framebuffer-id buffer)
            (box-description (cf:output-damage-bounds *compositor*))
            (cf.backend.drm:drm-scanout-frames scanout))
      (check (= (1+ flips-before) (cf.backend.drm:drm-scanout-frames scanout))
             "a moved pointer does flip")
      (check (= (1+ before) (partial)) "and the frame is partial")
      (check (= sentinel (cf.backend.drm:dumb-buffer-pixel buffer 10 (- height 10)))
             "a pixel nobody damaged still holds what it held (~X at (10 ~D))"
             sentinel (- height 10))
      ;; Both boxes are inside the damage, so both are filled with the background:
      ;; no sentinel survives where the cursor was, and none where it went.
      (check (zerop (count-colour buffer old-x y 16 16 sentinel))
             "the box the cursor left is repainted, not left as the sentinel")
      (check (zerop (count-colour buffer new-x y 16 16 sentinel))
             "and so is the box it arrived in: the whole damage box, nothing more"))))

;;; ---------------------------------------------------------------------------
;;; The run
;;; ---------------------------------------------------------------------------

(defun restore (path output saved crtc-id)
  "Gives the screen back, then checks that it went back the way it was found.

PATH is the card's device path, OUTPUT the VT output being closed, SAVED the CRTC state
read before the probe took the card, and CRTC-ID the CRTC to read afterwards.

The descriptor baseline is taken *here*, the way the VT gate takes it: what this checks
is that closing the output gives back what the output held.  Counting from before the
seat was opened would count the seat's and the display's sockets as a leak, and they
are still open at this point on purpose."
  (let ((before (fd-count)))
    (cf.backend.vt:close-vt-output output)
    (check (not (cf.backend.vt:vt-output-enabled-p output))
           "closing the output gave the screen back")
    (let ((after (handler-case (cf.backend.drm:open-drm-device path)
                   (cf.backend.drm:drm-error () nil))))
      (when after
        (unwind-protect
             (let ((state (cf.backend.drm:drm-crtc-state after crtc-id)))
               (check (= (cf.backend.drm:drm-crtc-buffer-id saved)
                         (cf.backend.drm:drm-crtc-buffer-id state))
                      "the CRTC's framebuffer is the one that was there before")
               (check (eq (cf.backend.drm:drm-crtc-mode-valid-p saved)
                          (cf.backend.drm:drm-crtc-mode-valid-p state))
                      "and its mode is on or off as it was"))
          (cf.backend.drm:close-drm-device after))))
    (check (<= (fd-count) before)
           "no descriptor was left behind (~D open before closing the output, ~D after)"
           before (fd-count))))

(defun run (path driver)
  (let ((session (open-seat))
        (output nil)
        (compositor nil)
        (saved nil)
        (crtc-id nil)
        (directory (format nil "/tmp/damage-probe-~D/" (get-universal-time))))
    (ensure-directories-exist directory)
    (note "seat ~A is ~A; card ~A, driver ~A"
          (cf.session:session-name session)
          (cf.session:session-state-string session)
          path driver)
    (unwind-protect
         (handler-case
             (progn
               (multiple-value-bind (device device-id) (open-seat-device session path)
                 (setf output (cf.backend.vt:open-vt-output session :path path
                                                            :device device
                                                            :device-id device-id)))
               (check (cf.backend.vt:vt-output-enabled-p output)
                      "the seat opened ~A and the output came up with it" path)
               (check (= 1 (cf.session:session-open-device-count session))
                      "one open of the card, and the seat did it")
               (let* ((width (cf.backend.vt:vt-output-width output))
                      (height (cf.backend.vt:vt-output-height output))
                      (scanout (cf.backend.vt:vt-output-scanout output)))
                 (setf saved (cf.backend.drm:drm-scanout-saved-state scanout)
                       crtc-id (cf.backend.drm:drm-scanout-crtc-id scanout))
                 (note "mode ~Dx~D on ~A, pitch ~D bytes"
                       width height (cf.backend.vt:vt-output-connector-name output)
                       (cf.backend.drm:dumb-buffer-pitch
                        (cf.backend.drm:drm-scanout-next-buffer scanout)))
                 (check (= 2 (cf.backend.drm:drm-scanout-buffer-count scanout))
                        "two buffers, so the frame on screen is never redrawn")
                 (setf compositor (cf:make-headless-compositor
                                   :width width :height height
                                   :display-name (format nil "damage-probe-~D"
                                                         (get-universal-time))
                                   :runtime-dir directory)
                       *compositor* compositor)
                 (cf.backend.vt:install-vt-frame-hooks compositor output)
                 (measure-rotation output scanout width height)
                 (measure-sentinel output scanout width height)
                 (note "partial frames measured on ~A: ~D" path (partial)))
               (restore path output saved crtc-id)
               (setf output nil))
           (error (condition)
             (check nil "the probe failed: ~A" condition)))
      (when output
        (ignore-errors (cf.backend.vt:close-vt-output output)))
      (ignore-errors (cf.session:close-session session))
      (when compositor
        (ignore-errors (wayland.server:close-display
                        (cf:compositor-display compositor))))
      (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))
    (finish)))

(let ((card (choose-card)))
  (run (first card) (second card)))
