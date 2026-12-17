;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; A DRM output on a card the seat opens, which lives through a VT switch: the output
;;;; object, enable and disable, hotplug, resume, direct scanout, the cursor plane, and
;;;; one log line per frame.
;;;;
;;;; On a VT the compositor never opens /dev/dri/cardN itself.  While a seat owns the
;;;; session the descriptor libseat handed out is the only handle that outlives a VT
;;;; switch, and a second opener is not the process that keeps DRM master.  So the
;;;; descriptor is opened through the seat and closed through the seat: the seat closes
;;;; what the seat opened, and a second close(2) on a number the kernel has since
;;;; reused would close somebody else's file.
;;;;
;;;; Enabling and disabling are callbacks rather than calls, so VT-OUTPUT registers
;;;; itself with the session and comes back from every switch without the compositor
;;;; touching it.  What was programmed -- connector, CRTC and mode -- is remembered
;;;; across a switch, so a re-enable puts back the same screen instead of whatever the
;;;; card prefers now.  The module owns no reactor source and no frame loop: a
;;;; compositor asks for a target, draws, and presents.

(in-package #:cf.backend.vt)

;;; ---------------------------------------------------------------------------
;;; The output
;;; ---------------------------------------------------------------------------

(defclass vt-output ()
  ((session :initarg :session :reader vt-output-session)
   (path :initarg :path :reader vt-output-path)
   ;; What was programmed, remembered across a switch so a re-enable puts back the
   ;; same screen rather than whatever the card happens to prefer now.
   (connector-name :initarg :connector :initform nil :accessor vt-output-connector-name)
   (crtc-id :initarg :crtc-id :initform nil :accessor vt-output-crtc-id)
   (mode :initarg :mode :initform nil :accessor vt-output-mode)
   ;; Whether a person named the connector or the card chose one.  The two deserve
   ;; different answers when a cable moves: a named connector is waited for, an
   ;; automatic one follows whatever is connected now.
   (connector-explicit-p :initarg :connector-explicit-p :initform nil
                         :accessor vt-output-connector-explicit-p)
   ;; What the card said about that connector when the screen was last programmed, so
   ;; a poll can tell whether the cable moved without keeping a whole inventory.
   (connector-key :initform nil :accessor vt-output-connector-key)
   ;; The output whose descriptor this one borrows, when one card drives several
   ;; connectors.  A seat grants DRM master to one descriptor per activation, so a
   ;; second screen on the same card must use the first one's rather than open the card
   ;; again -- and it must not close what it did not open.
   (share-source :initarg :share :initform nil :accessor vt-output-share-source)
   (buffer-count :initarg :buffer-count :initform 2 :reader vt-output-buffer-count)
   ;; What is held while the seat is enabled.
   (device :initarg :device :initform nil :accessor vt-output-device)
   (device-id :initarg :device-id :initform nil :accessor vt-output-device-id)
   (scanout :initform nil :accessor vt-output-scanout)
   ;; Variable refresh rate requested for this screen, remembered across a VT
   ;; switch so a re-enable programs the connector the same way, and the last
   ;; refusal in words so a config reload does not repeat it every frame.
   (adaptive-sync-p :initform nil :accessor vt-output-adaptive-sync-p)
   (adaptive-sync-note :initform nil :accessor vt-output-adaptive-sync-note)
   ;; One render target per scanout buffer, made on first use and kept until the
   ;; output is disabled: a target borrows a buffer's mapping, so making one per
   ;; frame would be a pixman image per frame for nothing.
   (targets :initform (make-hash-table :test #'eq) :reader vt-output-targets)
   ;; What the frames are drawn with: the reference renderer when NIL, or a GPU
   ;; renderer, whose targets are the same scanout buffers imported through dma-buf.
   (renderer :initarg :renderer :initform nil :reader vt-output-renderer)
   ;; Monotonic seconds of the first logged frame: the log is read next to a person
   ;; watching a screen, and "it flashed just now" needs a timestamp to meet.
   (frame-log-start :initform nil :accessor vt-output-frame-log-start)
   ;; Frames, and what each buffer may still be trusted to hold.  SEQUENCE counts
   ;; frames prepared, whether or not they reached the card -- a frame that painted
   ;; nothing still happened, and a buffer drawn in it is up to date even though
   ;; nothing changed.  BUFFER-FRAMES is the frame each buffer's pixels were last
   ;; brought up to date with, so "is this frame newer than that buffer?" is a
   ;; comparison.  BUFFER-REPAINTS holds one VT-BUFFER-DEBT per buffer: the union of
   ;; the changes of every frame after that one, accumulated frame by frame rather
   ;; than derived from a shared two-frame history, so a frame that changed nothing
   ;; adds nothing and an old frame is never forgotten.
   (sequence :initform 0 :accessor vt-output-frame-sequence)
   (current-frame :initform nil :accessor vt-output-current-frame)
   (buffer-frames :initform (make-hash-table :test #'eq)
                  :reader vt-output-buffer-frames)
   (buffer-repaints :initform (make-hash-table :test #'eq)
                    :reader vt-output-buffer-repaints)
   (width :initform 0 :accessor vt-output-width)
   (height :initform 0 :accessor vt-output-height)
   ;; The hooks, kept so CLOSE-VT-OUTPUT can remove the two it added.
   (enable-hook :initform nil :accessor vt-output-enable-hook)
   (disable-hook :initform nil :accessor vt-output-disable-hook)
   (enables :initform 0 :accessor vt-output-enable-count)
   (disables :initform 0 :accessor vt-output-disable-count)
   ;; How many times a cable changing made this output act.  A poll that finds nothing
   ;; does not count.
   (hotplugs :initform 0 :accessor vt-output-hotplug-count)
   ;; Cursor-plane commits the kernel refused.  A counter rather than a log line
   ;; because the symptom is a pointer drawn into the frame instead of by the plane
   ;; (`cursor=frame' in the frame log), and the question a hardware run asks is
   ;; whether that was one transient refusal or every motion.
   (cursor-errors :initform 0 :accessor vt-output-cursor-errors)
   ;; Whether the reason a pointer stays with the frame -- rather than being shown by
   ;; the plane -- has been logged already.  A pointer the plane cannot be given is a
   ;; decision rather than a refusal, and a decision nobody can read is a pointer
   ;; nobody can explain.
   (cursor-explained-p :initform nil :accessor vt-output-cursor-explained-p)
   ;; The octet vector a pointer is scaled into when its image is not the size it
   ;; appears at.  Kept on the output and grown, because the pointer path runs per
   ;; motion.
   (cursor-scratch :initform nil :accessor vt-output-cursor-scratch)
   ;; Frames that were drawn and never reached the screen because the card stopped
   ;; being ours between the draw and the flip -- a VT switch, in practice, which the
   ;; kernel does before the seat says so.  A counter rather than a log line for
   ;; the same reason the ones above are: the soak's question is whether a run lost any
   ;; frames at all, and `sequence - flips' in the statistics line is the same signal a
   ;; page-flip stall makes.
   (lost-frames :initform 0 :accessor vt-output-lost-frames)
   ;; Disables where the seat had already closed the card's descriptor, so the
   ;; teardown had nothing left to put back.  On this hardware it should equal
   ;; DISABLES: the seat closes the devices before the disable hook runs.  A counter
   ;; rather than a log line for the same reason the ones above are one -- the question
   ;; is whether the closed-descriptor path was the ordinary one or the rare one.
   (seat-closed :initform 0 :accessor vt-output-seat-closed-count)
   ;; Direct scanout: the client buffer the screen is showing, the
   ;; framebuffer id that names it to the CRTC, the import that made the id (and which
   ;; must be dropped when the buffer goes), whether the frame just presented was
   ;; direct, and how many have been.  Kept per output because the plane belongs to the
   ;; CRTC: a second output would have its own.
   (direct-buffer :initform nil :accessor vt-output-direct-buffer)
   (direct-framebuffer :initform nil :accessor vt-output-direct-framebuffer)
   (direct-import :initform nil :accessor vt-output-direct-import)
   ;; Framebuffers (and their imports) that named a client's buffer and may still be
   ;; what the plane is scanning: released only after a flip has replaced them.
   ;; Releasing one while it is on screen makes the kernel clear the plane, and then
   ;; every later flip is EINVAL until a modeset -- measured on card1, where four
   ;; refusals followed, the cursor plane's among them.
   (direct-retired :initform '() :accessor vt-output-direct-retired)
   ;; The dma-buf cursor: the client image the plane is showing, the framebuffer
   ;; that names it and the import that made the framebuffer.  Separate from the direct
   ;; scanout slots on purpose -- the pointer and the screen can be different clients'
   ;; memory at the same time, and one must not evict the other.
   (cursor-buffer :initform nil :accessor vt-output-cursor-buffer)
   (cursor-framebuffer :initform nil :accessor vt-output-cursor-framebuffer)
   (cursor-import :initform nil :accessor vt-output-cursor-import)
   (direct-p :initform nil :accessor vt-output-direct-p)
   (direct-frames :initform 0 :accessor vt-output-direct-frames)
   ;; Why the last frame could not go straight to the plane, and how many different
   ;; reasons this run has reported.  The reason a person reads is in the log;
   ;; these two are what makes it once per kind rather than per frame, and they are
   ;; readable, because a refusal nobody can count is a refusal nobody can fix.
   (direct-refusal :initform nil :accessor vt-output-direct-refusal)
   (direct-refusals :initform 0 :accessor vt-output-direct-refusals)
   ;; Why the last attempt to name a client's buffer to the plane failed, in the card's
   ;; own words, or NIL.  A buffer the plane's table accepted can still be refused when
   ;; it is named, and that has to be a composited frame, not the end of the
   ;; session; the presenter turns this into one logged refusal.
   (direct-import-note :initform nil :accessor vt-output-direct-import-note)
   ;; The client buffers whose *commit* the plane refused.  A *list*, newest first, and
   ;; not one slot: a client hands us two or three buffers in rotation, so remembering
   ;; only the last refusal means each frame retries the other one -- measured on card1,
   ;; where a two-buffer swapchain produced 1982 refusals and never fell back to
   ;; compositing.  A buffer the card will not scan is a property of that memory;
   ;; a buffer the client has not shown us yet is a fresh question.
   (direct-refused :initform '() :accessor vt-output-direct-refused)
   ;; How many times a refused flip has been repaired with a modeset in this run.  A
   ;; repair that keeps being needed is a repair that is not working, and three is
   ;; enough to know.
   (screen-recoveries :initform 0 :accessor vt-output-screen-recoveries)
   ;; The first frame the screen refused to take, in the card's words: logged once, so a
   ;; frozen screen is one line a person can act on rather than two thousand.
   (screen-loss-note :initform nil :accessor vt-output-screen-loss-note)
   ;; How many polls in a row the connector this screen is on has answered that it is not
   ;; there.  A probe that fails its EDID read answers ``gone'' and the kernel's next one
   ;; answers ``here''; taking the first at its word costs the screen, and a person sees a
   ;; working desktop blink black for a second.  One poll of grace is a second of a stale
   ;; picture, which is what plugging a cable back in looks like anyway.
   (missing-polls :initform 0 :accessor vt-output-missing-polls)
   ;; Why programming this screen again was last refused, in the card's words, or NIL
   ;; while it is fine.  The hotplug poll retries once a second, so the note is kept and
   ;; compared rather than logged: a screen that cannot come back is one line, not one a
   ;; second, and not -- as it was -- nothing at all.
   (reprogram-note :initform nil :accessor vt-output-reprogram-note)
   ;; The layout of the last client buffer that went to the plane (fourcc, modifier,
   ;; width, height), kept after its framebuffer is released so a refused flip can say
   ;; what the screen was showing when it was refused.
   (direct-layout :initform nil :accessor vt-output-direct-layout)
   ;; The machine's two clocks as they were at the last iteration, so a gap between
   ;; them -- the time the machine was suspended -- can be noticed at all.
   (last-boottime :initform nil :accessor vt-output-last-boottime)
   (last-monotonic :initform nil :accessor vt-output-last-monotonic)
   (sleep-gap :initform 0 :accessor vt-output-sleep-gap)
   (resumes :initform 0 :accessor vt-output-resume-count)
   ;; A per-frame line into a stream, for a person diagnosing the screen from the
   ;; console (TINYWL_FRAME_LOG).  NIL is the default and writes nothing; the shape
   ;; of the line is FORMAT-VT-FRAME-LINE's, and it is what a flicker report is
   ;; read with.
   (frame-log :initform nil :accessor vt-output-frame-log)
   (frame-log-last-flip :initform nil :accessor vt-output-frame-log-last-flip)
   ;; What the preparer was asked to answer for the frame being drawn, so the
   ;; presenter can write it down: which buffer, and what that buffer had to owe.
   (current-buffer :initform nil :accessor vt-output-current-buffer)
   (current-required :initform nil :accessor vt-output-current-required)
   ;; The same answer as a *region* rather than a box, because the repair subtracts what
   ;; the frame is about to paint from it and that question needs rectangles: two debts
   ;; with one box are not the same debt.
   (current-required-region :initform nil :accessor vt-output-current-required-region)
   ;; The part of that debt this frame repaired by *copying* from the other scanout
   ;; buffer instead of painting it: a region, or NIL when the frame owed
   ;; nothing it could copy.  The region belongs to this output -- it is either the
   ;; repaint region of the buffer being drawn or COPY-SCRATCH -- so the frame log can
   ;; ask it for an area without owning anything.
   (current-copied :initform nil :accessor vt-output-current-copied)
   (copy-scratch :initform nil :accessor vt-output-copy-scratch))
  (:documentation
   "One screen, on a card the seat opens, that comes back by itself.

VT-OUTPUT-ENABLED-P is VT-OUTPUT-SCANOUT not being NIL: there is no third state in
which the output is half on.  The enable and disable counts are evidence -- a VT switch
increments the disable count and then the enable count, so a log can say how many
switches a session survived.

The session outlives the output and not the other way round, which is why this class is
not a subclass of anything and why CLOSE-VT-OUTPUT removes the hooks it added."))

(defun vt-output-enabled-p (output)
  (and (vt-output-scanout output) t))

(defun vt-output-screen-p (output)
  "True when OUTPUT has a screen programmed on it now.

The question VT-OUTPUT-ENABLED-P answers, phrased for the hotplug path, where the
alternative to a screen is a card still held with no screen on it -- a cable that was
pulled.  The two functions return the same answer; the name says which state the caller
has in mind."
  (and (vt-output-scanout output) t))

(defun vt-output-current-connector (output inventory)
  "The connector OUTPUT should be showing on, given what INVENTORY says now.

Returns a connector object, or NIL when there is none to program.  A connector named
explicitly is waited for: while it is gone the answer is NIL and the screen stays given
back until it returns.  One chosen automatically follows the card -- the remembered
connector while it is still connected, and otherwise the first connected one, which is
what OPEN-VT-OUTPUT would choose today."
  (let* ((name (vt-output-connector-name output))
         (remembered (and name (drm:drm-inventory-connector inventory name))))
    (cond
      ;; A status of :unknown is an EDID read the kernel has started and not finished, and
      ;; every VT switch back starts one.  That is not a cable going away: answering NIL
      ;; for it would give the screen back for a question that is about to be answered,
      ;; and the next poll is a second away (D239).
      ((and remembered (eq :unknown (drm:drm-connector-status remembered)))
       remembered)
      ((vt-output-connector-explicit-p output)
       (and remembered (drm:drm-connector-connected-p remembered) remembered))
      ((and remembered (drm:drm-connector-connected-p remembered)) remembered)
      (t (first (drm:drm-inventory-connected-connectors inventory))))))

;;; ---------------------------------------------------------------------------
;;; A descriptor into a card
;;; ---------------------------------------------------------------------------
;;
;; The one call that needs a real seat and a real card, as a generic, for the same
;; reason cf.session's eight are generics: the tests below drive the whole enable and
;; disable machine with a recording session and a card with no kernel behind it.

(defgeneric open-vt-device (output session path)
  (:documentation
   "Open PATH through SESSION on behalf of OUTPUT; returns (values DEVICE DEVICE-ID).

DEVICE is a DRM device that adopted the seat's descriptor and DEVICE-ID is the seat's
handle for it.  The default method is the honest one: the seat opens the descriptor,
DRM-OPEN-DEVICE-FROM-FD adopts it without opening the path a second time, and a failure
puts the descriptor back to the seat rather than leaving the seat believing a device is
open that is not."))

(defmethod open-vt-device ((output vt-output) session path)
  (multiple-value-bind (fd id) (session:open-session-device session path)
    (handler-case
        (values (drm:open-drm-device-from-fd fd :path path) id)
      (error (condition)
        ;; DRM-OPEN-DEVICE-FROM-FD has already closed the descriptor it was handed;
        ;; what is left is to tell the seat, whose bookkeeping still has it open.
        (ignore-errors (session:close-session-device session id))
        (error condition)))))

(defun close-vt-device (output)
  "Give OUTPUT's descriptor back to the seat, and forget the device.

The seat closes what the seat opened.  When the seat is already disabled it has
closed the device itself -- a disable revokes every descriptor it handed out -- so
this only drops the device's claim to the number: a second close(2) on a number the
kernel has since reused would close somebody else's file.  That distinction is why
the slot is cleared by hand rather than by CLOSE-DRM-DEVICE.  An output that borrows
another's descriptor clears its own slots and touches nothing else: the output that
opened the card is the one that gives it back."
  (let ((device (vt-output-device output))
        (id (vt-output-device-id output))
        (session (vt-output-session output))
        (shared (vt-output-share-source output)))
    (setf (vt-output-device output) nil
          (vt-output-device-id output) nil)
    (unless shared
      (when (and id session (session:session-enabled-p session))
        (ignore-errors (session:close-session-device session id)))
      (when device
        (setf (drm:drm-device-fd device) nil)
        (drm:close-drm-device device)))
    (values)))

;;; ---------------------------------------------------------------------------
;;; Enable and disable: the two things a VT switch does to a compositor
;;; ---------------------------------------------------------------------------

(defun revalidate-vt-screen (output device)
  "Forget a remembered connector or mode this card no longer offers.

OUTPUT is the output and DEVICE the card, opened and ready to be asked.  A cable pulled
and put back can be the same monitor in the same socket, a different monitor in it, or
the same monitor in another port.  A remembered mode is kept only while the connector
still lists it, so a new monitor is programmed with its own preferred mode instead of
one it does not have; an automatic connector that is gone is forgotten altogether,
because the card, not the person, chose it."
  (let* ((inventory (drm:drm-inventory device))
         (name (vt-output-connector-name output))
         (connector (and name (drm:drm-inventory-connector inventory name))))
    (cond
      ((null connector)
       (unless (vt-output-connector-explicit-p output)
         (setf (vt-output-connector-name output) nil
               (vt-output-crtc-id output) nil
               (vt-output-mode output) nil)))
      ((not (drm:drm-connector-connected-p connector))
       ;; The name stays: whether to wait or move on is PUMP-VT-HOTPLUG's decision.
       nil)
      (t
       (let ((mode (vt-output-mode output)))
         (when (and mode
                    (not (find (drm:drm-mode-name mode)
                               (drm:drm-connector-modes connector)
                               :key #'drm:drm-mode-name :test #'string=)))
           (setf (vt-output-mode output) nil)))))))

(defun set-vt-output-adaptive-sync (output enabled-p)
  "Enable (ENABLED-P true) or disable variable refresh on OUTPUT's screen.

The request is remembered on OUTPUT so a VT switch or a mode change programs the
same state again.  On a screen that is currently enabled the connector's VRR_ENABLED
property is programmed; a driver without the property or without atomic commits is
a capability this session does without, logged once and recorded as the refusal.
Returns OUTPUT."
  (let ((enabled (and enabled-p t)))
    (setf (vt-output-adaptive-sync-p output) enabled)
    (let ((scanout (vt-output-scanout output)))
      (when scanout
        (unless (drm:drm-scanout-set-adaptive-sync scanout enabled)
          (when enabled
            (let ((note (or (drm:drm-scanout-adaptive-sync-note scanout)
                            "the card refused the request")))
              (unless (equal note (vt-output-adaptive-sync-note output))
                (setf (vt-output-adaptive-sync-note output) note)
                (srv:log-message
                 :warn "vt: adaptive sync on ~A was refused: ~A"
                 (or (vt-output-connector-name output) "the screen") note)))))))
    output))

(defun enable-vt-output (output &key quiet-p)
  "Take the card through the seat and program OUTPUT's screen on it; return OUTPUT.

Doing this twice is not an error -- an enable callback that arrives after the
compositor already enabled by hand is the seat being correct, not the compositor
being wrong -- so an enabled output returns itself.

QUIET-P (default NIL) says that a missing connector is a state to stay in rather than
an error to raise.  The two callers that are not a person's command -- the seat's
enable hook and a poll that found the cable back -- pass it, so that `no connector this
output may program' leaves the output screenless with the descriptor held.

A failure anywhere after the descriptor arrived puts the descriptor back and
re-signals: the screen is not half taken, and the seat is not asked to close what
the compositor still holds."
  (when (vt-output-enabled-p output)
    (return-from enable-vt-output output))
  (let ((session (vt-output-session output)))
    ;; A device handed to OPEN-VT-OUTPUT is used as it is.  That is not a
    ;; convenience: on a VT the seat grants DRM master to one descriptor per
    ;; activation, so opening the card a second time to *check* it takes master away
    ;; from the descriptor that wants it (measured: a probe's descriptor was master
    ;; and the output's was refused EACCES a moment later).  An output that borrows
    ;; another's descriptor is the same rule with a second screen: the card is opened
    ;; once per seat activation, not once per connector.
    (multiple-value-bind (device id)
        (cond
          ((vt-output-device output)
           (values (vt-output-device output) (vt-output-device-id output)))
          ((vt-output-share-source output)
           (let ((source (vt-output-share-source output)))
             (unless (vt-output-device source)
               (enable-vt-output source :quiet-p t))
             (values (vt-output-device source) (vt-output-device-id source))))
          (t
           (open-vt-device output session (vt-output-path output))))
      ;; A sharing output whose card is not open has nothing to program on, and holds
      ;; no descriptor to keep: the next enable asks the source again.
      (unless device
        (return-from enable-vt-output output))
      (setf (vt-output-device output) device
            (vt-output-device-id output) id)
      ;; A poll that found no cable, or a seat enable after a switch during which the
      ;; cable was pulled: stay screenless with the descriptor held, which is the state
      ;; PUMP-VT-HOTPLUG leaves the output in and the state it can ask its way out of.
      (when (and quiet-p
                 (null (vt-output-current-connector
                        output (drm:drm-inventory device))))
        (return-from enable-vt-output output))
      (handler-case
          (progn
            (revalidate-vt-screen output device)
            (let ((scanout (drm:drm-open-scanout
                            device
                            :connector (vt-output-connector-name output)
                            :crtc-id (vt-output-crtc-id output)
                            :mode (vt-output-mode output)
                            :buffer-count (vt-output-buffer-count output))))
              (setf (vt-output-scanout output) scanout
                    (vt-output-connector-name output)
                    (drm:drm-connector-name (drm:drm-scanout-connector scanout))
                    (vt-output-crtc-id output) (drm:drm-scanout-crtc-id scanout)
                    (vt-output-mode output) (drm:drm-scanout-mode scanout)
                    (vt-output-width output) (drm:drm-scanout-width scanout)
                    (vt-output-height output) (drm:drm-scanout-height scanout)
                    ;; What the cable looked like when this screen was programmed: the
                    ;; poll's next answer is compared against it, not against the card's
                    ;; opinion at some later moment.
                    (vt-output-connector-key output)
                    (drm:drm-connector-hotplug-key
                     (drm:drm-scanout-connector scanout)))
              ;; A new scanout starts with the connector's current VRR state; the
              ;; output's remembered request is put back before the first frame.
              (setf (vt-output-adaptive-sync-note output) nil)
              (when (vt-output-adaptive-sync-p output)
                (set-vt-output-adaptive-sync output t))
              (incf (vt-output-enable-count output))
              ;; A screen that came back is not the one that failed a second ago, and the
              ;; next failure has to be able to say so.
              (setf (vt-output-reprogram-note output) nil)
              output))
        (error (condition)
          (close-vt-device output)
          (error condition))))))

(defun forget-vt-frame-history (output)
  "Forget every buffer and every recorded frame on OUTPUT; return no values.

A disable destroys the scanout's buffers, so their frame numbers name memory that
no longer exists: a re-enable gets fresh buffers, and a fresh buffer is one nobody
has painted, which is :FULL and not a stale claim about pixels."
  (clrhash (vt-output-buffer-frames output))
  (clrhash (vt-output-buffer-repaints output))
  ;; The cursor plane's own state is not ours across a switch: the next commit has to
  ;; set its picture and its position rather than trust what it remembered, and a card
  ;; that refused the asynchronous ioctls while somebody else owned the screen is asked
  ;; again.
  (let ((scanout (vt-output-scanout output)))
    (when scanout
      (drm:drm-scanout-forget-cursor-screen scanout)))
  (setf (vt-output-frame-sequence output) 0
        (vt-output-current-frame output) nil
        (vt-output-current-buffer output) nil
        (vt-output-current-required output) nil
        (vt-output-current-required-region output) nil
        (vt-output-current-copied output) nil)
  ;; A flip clock that counted across a VT switch would report the gap since the last
  ;; frame before somebody else had the screen as this frame's period.
  (setf (vt-output-frame-log-last-flip output) nil)
  (values))

(defun forget-vt-screen-contents (output)
  "Forget which frame each buffer holds, keeping the frame count: the screen is stale.

A frame that was drawn and never shown -- a flip lost to a card that stopped being
ours between the draw and the flip -- leaves the display showing whatever the
previous flip put there, while the buffer this frame went into holds pixels the
display never took.  The buffer history no longer describes the screen, so it is
forgotten: the next frame paints whole and presents, which is the same answer a resume
gets and for the same reason.

Only the two buffer tables go: the frame sequence and the current frame are this
session's count of what it *prepared*, and a session that lost a frame did prepare it."
  (clrhash (vt-output-buffer-frames output))
  (clrhash (vt-output-buffer-repaints output))
  (values))

(defun disable-vt-output (output)
  "Give OUTPUT's screen back to the card and its descriptor back to the seat.

Idempotent: an output with no screen and no device has nothing to give back.  Closing
the scanout restores the CRTC's saved state, destroys the buffers and drops master, and
the descriptor stays open until that is done, which is why the two are one function and
why the device is closed even if the restore signalled."
  (let ((scanout (vt-output-scanout output)))
    (when (or scanout (vt-output-device output))
      (incf (vt-output-disable-count output))
      ;; Nothing will flip again, so there is nothing to wait for: the framebuffer that
      ;; named a client's buffer goes back now, and the one it replaced with it.
      (release-vt-direct-framebuffer output :defer nil)
      (setf (vt-output-scanout output) nil)
      (discard-frame-targets output)
      (forget-vt-frame-history output)
      (unwind-protect
           (when scanout
             ;; The cursor's framebuffer before the scanout goes: a framebuffer left
             ;; naming a client's memory outlives the import that made it.
             (release-vt-cursor-framebuffer output)
             (drm:drm-close-scanout scanout)
             ;; The seat closes the devices it handed out before this hook runs, so
             ;; the card's descriptor is usually already gone when the teardown
             ;; starts.  Counted, because "the teardown had nothing to do" is the
             ;; healthy answer on this path and a log should say so.
             (when (drm:drm-scanout-descriptor-closed scanout)
               (incf (vt-output-seat-closed-count output))))
        (close-vt-device output))))
  (values))

;;; ---------------------------------------------------------------------------
;;; Hotplug
;;; ---------------------------------------------------------------------------

(defun blank-vt-output (output)
  "Give OUTPUT's screen back and keep the card: a cable was pulled, a VT was not left.

DISABLE-VT-OUTPUT closes the descriptor because a VT switch revokes it anyway.  Here
the descriptor is the only way to ask whether the cable came back, and reopening it
through the seat once a second would be a logind round trip per poll; so the scanout
goes back (CRTC restored, buffers destroyed), the frame history goes with the buffers,
and the descriptor stays.

Returns no values."
  (let ((scanout (vt-output-scanout output)))
    (when scanout
      (setf (vt-output-scanout output) nil)
      (discard-frame-targets output)
      (forget-vt-frame-history output)
      (drm:drm-close-scanout scanout))
    (values)))

(defun adopt-vt-connector (output connector)
  "Remember CONNECTOR as the screen's socket, unless it already is.

A connector that is not the one remembered is a different socket (the automatic
choice moved), so the CRTC and the mode remembered against the old one no longer
apply and are forgotten with it."
  (let ((name (drm:drm-connector-name connector)))
    (unless (and (vt-output-connector-name output)
                 (string= name (vt-output-connector-name output)))
      (setf (vt-output-connector-name output) name
            (vt-output-crtc-id output) nil
            (vt-output-mode output) nil))))

(defun set-vt-output-mode (output width height)
  "Program OUTPUT's connector at exactly WIDTH x HEIGHT, and return true when it did.

The mode is one the connector offers, matched by its size; a size the monitor does not
have leaves the screen as it is and answers NIL, because a configuration that names a
mode this monitor does not offer is a mistake to report rather than a reason to refuse the
session.  The screen is given back and programmed again -- the path a different monitor
takes -- so the CRTC, the buffers and the frame history all follow the new mode, and the
descriptor stays open.  An output with no card answers NIL."
  (let* ((device (vt-output-device output))
         (name (vt-output-connector-name output))
         (inventory (and device (drm:drm-inventory device)))
         (connector (and inventory name (drm:drm-inventory-connector inventory name)))
         (mode (and connector
                     (find-if (lambda (mode)
                                (and (= width (drm:drm-mode-hdisplay mode))
                                     (= height (drm:drm-mode-vdisplay mode))))
                              (drm:drm-connector-modes connector)))))
    (cond
      ((null mode) nil)
      ((and (vt-output-mode output)
            (drm:drm-mode-name mode)
            (string= (drm:drm-mode-name mode)
                     (drm:drm-mode-name (vt-output-mode output)))
            (vt-output-screen-p output))
       t)
      (t
       (setf (vt-output-mode output) mode)
       (blank-vt-output output)
       (enable-vt-output output)
       (and (vt-output-screen-p output) t)))))

(defun vt-note-reprogram-failure (output condition)
  "Say why OUTPUT's screen could not be programmed again, once per reason; answers NIL.

PUMP-VT-HOTPLUG retries once a second, so this is the one place a screen that never came
back used to say nothing at all: the poll swallowed the condition, the caller had no case
for a failure, and a session sitting in front of a dark screen with a perfectly healthy
log was indistinguishable from one that had never noticed the cable.  The note is kept on
the output and compared, so a card that keeps refusing is one line and not one a second."
  (let ((note (princ-to-string condition)))
    (unless (equal note (vt-output-reprogram-note output))
      (setf (vt-output-reprogram-note output) note)
      (srv:log-message :warn "vt: ~A could not be programmed again: ~A"
                       (or (vt-output-connector-name output)
                           (vt-output-path output))
                       note)))
  nil)

(defun pump-vt-hotplug (output)
  "Ask the card about OUTPUT's connector, and put the screen right if it changed.

OUTPUT is the VT output to poll.  The caller owns the clock, so this is one question
rather than a loop, and the comparison is against what the card said when the screen
was last programmed, so an unchanged answer costs nothing but a read of the connector
list.

Returns one of

  :UNCHANGED     nothing about this output's connector changed -- the usual answer, the
                 one a cable that is still out keeps giving, and the one an undecided
                 probe or the first ``gone'' of a pair gives too
  :UNPLUGGED     the connector went away, so the screen was given back and the card kept
  :REPLUGGED     a screen is back: this output has one again
  :REPROGRAMMED  a different monitor, or another socket: the screen was programmed again
  :FAILED        there was a screen to take and the card refused it; the state is left
                 for the next poll, which asks again
  :NO-CARD       no descriptor this poll may use: the seat is disabled (a VT switch),
                 or a previous attempt failed and left nothing open

Two of those answers are about patience rather than about the card.  A status of
:UNKNOWN is a probe the kernel has started and not finished -- every VT switch back
starts one -- so it is not news at all.  A connector that answers ``gone'' gives the
screen back only on the second poll in a row that says so: a probe whose EDID read failed
answers disconnected and the kernel's next one answers connected, which is the same
question being answered twice, and a screen that blinked black for it is a defect a
person sees and cannot explain.  The grace is one poll, so a cable that really went is
still noticed within two seconds.

The caller owns the clock: this is one question, not a loop.  The comparison is
against what the card said when the screen was last programmed, so an unchanged
answer touches nothing but a read of the connector list."
  (labels ((attempt-enable ()
             ;; QUIET-P: "no cable" is a state to wait in, not an error; anything else
             ;; the card refuses is reported as :FAILED, and the descriptor is closed by
             ;; ENABLE-VT-OUTPUT's own error path, so the next poll starts over.
             (handler-case
                 (progn (enable-vt-output output :quiet-p t)
                        (and (vt-output-screen-p output) t))
               (error (condition) (vt-note-reprogram-failure output condition)))))
    (if (null (vt-output-device output))
        ;; No descriptor: either the seat is disabled (a VT switch; its enable hook
        ;; will take the screen back), or a previous attempt failed and left nothing
        ;; open.  Retrying here is what makes a refused modeset recoverable.
        (if (and (session:session-enabled-p (vt-output-session output))
                 (attempt-enable))
            :replugged
            :no-card)
        (let* ((inventory (drm:drm-inventory (vt-output-device output)))
               (connector (vt-output-current-connector output inventory))
               (key (and connector (drm:drm-connector-hotplug-key connector)))
               (remembered (vt-output-connector-key output))
               (screen (vt-output-screen-p output)))
          (cond
            ;; Undecided is not a cable leaving: a probe in flight answers :unknown for as
            ;; long as it runs, and a screen that is showing a picture must not be given
            ;; back for a question the card has not answered yet (D239).
            ((and connector (eq :unknown (drm:drm-connector-status connector)))
             :unchanged)
            ;; Nor is the first ``gone'' a cable leaving.  A probe whose EDID read failed
            ;; answers disconnected and the kernel's next probe answers connected, and a
            ;; VT switch back is exactly when that happens -- so the screen is kept for one
            ;; poll and given back only when the answer is the same twice (D239).
            ((or (null connector) (not (drm:drm-connector-connected-p connector)))
             (cond
               ((and screen (< (incf (vt-output-missing-polls output)) 2)) :unchanged)
               (screen
                (setf (vt-output-connector-key output) nil)
                (incf (vt-output-hotplug-count output))
                (blank-vt-output output)
                :unplugged)
               ;; Given back already and still out: nothing to do, and nothing to say.
               (t :unchanged)))
            (t
             ;; The connector is there, so the next poll starts the grace again, and what
             ;; changed -- if anything did -- is a question about the mode.
             (setf (vt-output-missing-polls output) 0)
             (cond
               ((equal key remembered)
                ;; The card says what it said when the screen was programmed: the usual
                ;; answer, and the whole cost of a poll.
                :unchanged)
               ((null screen)
                (incf (vt-output-hotplug-count output))
                (adopt-vt-connector output connector)
                (if (attempt-enable) :replugged :failed))
               (t
                ;; A changed key asks one question, and it is not "did the card say
                ;; something different": it is "can this screen stay as it is".  The
                ;; kernel re-probes a connector on the way back from every VT switch, and
                ;; a probe rewrites the list it reports -- a mode it now calls preferred, a
                ;; refresh derived again, a mode added or dropped -- so the key changes
                ;; with the same monitor in the same socket.  Programming the CRTC again
                ;; for that is a black frame in the middle of a working session.  Adopting
                ;; the connector forgets the remembered mode when the socket is another
                ;; one, and REVALIDATE-VT-SCREEN forgets it when the monitor no longer
                ;; offers it; only one of those two is a reason to program it again.
                (adopt-vt-connector output connector)
                (revalidate-vt-screen output (vt-output-device output))
                (if (null (vt-output-mode output))
                    (progn
                      (incf (vt-output-hotplug-count output))
                      (blank-vt-output output)
                      (if (attempt-enable) :reprogrammed :failed))
                    (progn
                      ;; The screen is ours and its mode is still on offer: what the card
                      ;; says now is what the next poll compares against, and nothing moves.
                      (setf (vt-output-connector-key output)
                            (drm:drm-connector-hotplug-key connector))
                      :unchanged))))))))))

;;; ---------------------------------------------------------------------------
;;; Resume
;;; ---------------------------------------------------------------------------
;;
;; Nothing in this stack is told that the machine slept.  logind's PrepareForSleep is
;; a D-Bus signal, and there is no D-Bus client here for the same reason there is no
;; udev one; libseat's listener has enable and disable and nothing else (its own header
;; says so).  What is left is the clock: CLOCK_BOOTTIME counts through a suspend and
;; CLOCK_MONOTONIC does not, so the difference between them is exactly the time the
;; machine spent asleep -- and it does not move for an NTP step, because neither clock
;; does.

(defun resume-gap (boottime monotonic last-boottime last-monotonic)
  "Seconds the machine spent suspended between two readings, or NIL if unknown.

BOOTTIME and MONOTONIC are this iteration's readings of the two clocks, and
LAST-BOOTTIME and LAST-MONOTONIC the previous iteration's.  Pure, so the arithmetic is
a test rather than a comment.  Answers NIL when there is no previous reading to compare
against, and never a negative number."
  (when (and last-boottime last-monotonic)
    (max 0 (- (- boottime last-boottime) (- monotonic last-monotonic)))))

(defun vt-output-crtc-ours-p (output)
  "Is the CRTC still scanning out one of this output's buffers?

A resume may have left the kernel showing something else -- the console, or a
framebuffer it restored from before this compositor existed -- and the only way to
know is to ask the card, which GETCRTC answers without master."
  (let* ((device (vt-output-device output))
         (scanout (vt-output-scanout output))
         (crtc-id (vt-output-crtc-id output)))
    (and device scanout crtc-id
         (handler-case
             (let* ((state (drm:drm-crtc-state device crtc-id))
                    (front (drm:drm-scanout-buffer scanout
                                                   (drm:drm-scanout-front scanout))))
               (and (drm:drm-crtc-mode-valid-p state)
                    (= (drm:drm-crtc-buffer-id state)
                       (drm:dumb-buffer-framebuffer-id front))))
           (drm:drm-error () nil)))))

(defun pump-vt-resume (output &key (boottime (ffi:boottime-seconds))
                                       (monotonic (ffi:monotonic-seconds))
                                       (threshold 2))
  "Notice a suspend since the last call for OUTPUT, and answer what to do about it.

BOOTTIME and MONOTONIC default to the current readings of the two clocks, and
THRESHOLD to 2: a gap shorter than that many seconds is clock noise, not a sleep.
Returns one of

  :AWAKE         the clocks agree: the machine did not sleep
  :RESUMED       it slept; the CRTC is still ours, and the frame history is forgotten
                 so that the next frame repaints everything -- the pixels on the
                 screen are not this compositor's any more, even though the state is
  :REPROGRAMMED  it slept and the CRTC was not ours (or had no mode); the screen was
                 programmed again with this output's connector and mode, and the next
                 frame is full
  :NO-CARD       it slept, but there is no descriptor to check with (the seat was
                 disabled while we were away); the enable hook will program the screen

The caller owns the clock and must call this once per loop iteration: it is two
clock_gettime calls in the usual case, which is why it is not on the hotplug's
one-second cadence."
  (let ((gap (resume-gap boottime monotonic
                         (vt-output-last-boottime output)
                         (vt-output-last-monotonic output))))
    (setf (vt-output-last-boottime output) boottime
          (vt-output-last-monotonic output) monotonic)
    (cond
      ((null (vt-output-device output)) :no-card)
      ((and gap (>= gap threshold))
       (incf (vt-output-resume-count output))
       (setf (vt-output-sleep-gap output) gap)
       ;; The buffers' pixels may not have survived the sleep: whatever the CRTC is
       ;; showing, nothing in them can be trusted to still be there.
       (forget-vt-frame-history output)
       (cond
         ((and (vt-output-screen-p output) (vt-output-crtc-ours-p output))
          :resumed)
         ((vt-output-screen-p output)
          (blank-vt-output output)
          (enable-vt-output output :quiet-p t)
          (if (vt-output-screen-p output) :reprogrammed :no-card))
         (t :no-card)))
      (t :awake))))

;;; ---------------------------------------------------------------------------
;;; Which card is the screen
;;;
;;; "The screen is card0" is a guess, and one that is wrong on an ordinary desktop: a
;;; machine here has one GPU enumerated as card1 and no card0 at all, and a box with two
;;; GPUs, or a vkms test bed beside a real card, has the screen on whichever of them the
;;; firmware put it on.  A card is not a screen -- what makes it one is a connector with
;;; something plugged into it -- and the card's own answer is available without DRM
;;; master, so the choice is asked rather than assumed.

(defun card-has-a-screen-p (path)
  "True when the card at PATH reports a connector with something plugged into it.

GETRESOURCES and GETCONNECTOR answer without DRM master, so this is a question a
compositor can ask before it holds the screen.  A card that cannot be opened answers NIL:
a node this process may not read is not a card a session can take either, and the seat's
own open is where the reason belongs."
  (handler-case
      (let ((device (drm:open-drm-device path)))
        (unwind-protect
             (and (drm:drm-inventory-connected-connectors (drm:drm-inventory device)) t)
          (drm:close-drm-device device)))
    (drm:drm-error () nil)))

(defun virtual-card-p (path)
  "True when the card at PATH is a test bed rather than a screen.

vkms answers as a connected connector always, so a machine that has loaded it beside a
real GPU would otherwise hand a session a screen nobody is looking at."
  (handler-case
      (drm:drm-virtual-driver-p (drm:drm-driver-at path))
    (drm:drm-error () nil)))

(defun choose-card (&key (directory "/dev/dri")
                         (screen-p #'card-has-a-screen-p)
                         (virtual-p #'virtual-card-p))
  "The path of the card a VT session should take when nobody named one, or NIL.

DIRECTORY is where the card nodes are, SCREEN-P the question "does this card have a
connector plugged in" and VIRTUAL-P "is this card a test bed", both as function designators
so a check can answer them without a card.  The preference is a real card with a screen,
then any card with a screen, then the first card -- a device that exists, so that the
seat's own refusal is what a person reads -- and NIL when there is no card at all."
  (let* ((paths (drm:drm-device-paths :directory directory))
         (screens (remove-if-not screen-p paths)))
    (or (find-if-not virtual-p screens)
        (first screens)
        (first paths))))

;;; ---------------------------------------------------------------------------
;;; The object a compositor holds
;;; ---------------------------------------------------------------------------

(defun open-vt-output (session &key (path "/dev/dri/card0") connector crtc-id mode
                                      (buffer-count 2) device device-id share renderer)
  "Make the card on PATH this compositor's screen, opened through SESSION.

Returns the new VT-OUTPUT.  The output registers both session hooks itself and enables
immediately when the seat is already enabled -- which is the common case, because the
compositor created the session a moment ago and logind enabled it inside the open call.
That is why OPEN-VT-OUTPUT, not the first enable callback, is where a compositor learns
its screen size.

CONNECTOR is a connector name, or NIL for the first connected one; CRTC-ID chooses a
CRTC and MODE defaults to the connector's preferred mode, which are the same choices
DRM-OPEN-SCANOUT makes, passed through so a compositor can name a screen it wants.
BUFFER-COUNT (default 2) is how many scanout buffers the screen gets.  After the first
enable the connector, CRTC and mode are remembered, so a switch back reprograms the same
screen.

DEVICE and DEVICE-ID are a card the caller already opened through SESSION, and are
used instead of opening one.  A seat grants DRM master to a single descriptor per VT
activation, so a caller that has already opened the card must hand the descriptor
over rather than have a second one opened beside it.  SHARE names the VT output on this
card whose descriptor this one should use; that is how one card drives several
connectors.  A sharing output never opens or closes the card itself, and enabling it
enables the output it borrows from first when that one has no screen.  Most compositors pass neither
and let this function open the card.

RENDERER is the renderer the frames are drawn with: NIL means the reference renderer,
and a GPU renderer draws into the same scanout buffers imported as dma-buf.  PATH is the
card; a caller that has not been told which one to take asks CHOOSE-CARD, which is the
question "which of these has a screen on it" and not a number.  Signals an
error, after removing the hooks it added, when that first enable fails."
  (let ((output (make-instance 'vt-output
                               :session session :path path
                               :connector connector :crtc-id crtc-id :mode mode
                               :buffer-count buffer-count
                               :connector-explicit-p (and connector t)
                               :device device :device-id device-id
                               :share share
                               :renderer renderer)))
    (setf (vt-output-enable-hook output)
          ;; QUIET: a VT switch back into a session whose cable is out is a screen to
          ;; wait for, not an error to raise inside the seat's hook.
          (lambda (session)
            (declare (ignore session))
            (enable-vt-output output :quiet-p t))
          (vt-output-disable-hook output)
          (lambda (session)
            (declare (ignore session))
            (disable-vt-output output)))
    (session:add-session-enable-hook session (vt-output-enable-hook output))
    (session:add-session-disable-hook session (vt-output-disable-hook output))
    (when (session:session-enabled-p session)
      (handler-case
          (enable-vt-output output)
        (error (condition)
          ;; The hooks must not outlive a failed open either: a session that later
          ;; enables would try to take a screen this compositor has given up on.
          (close-vt-output output)
          (error condition))))
    output))

(defun close-vt-output (output)
  "The undo of OPEN-VT-OUTPUT for OUTPUT: the screen back, the descriptor back, the
hooks gone.  Returns T.

Idempotent, and safe to call from a signal handler's Lisp wrapper: everything it
does is a close, and every close in this project tolerates being the second one."
  (let ((session (vt-output-session output)))
    (disable-vt-output output)
    (let ((enable (vt-output-enable-hook output))
          (disable (vt-output-disable-hook output)))
      (setf (vt-output-enable-hook output) nil
            (vt-output-disable-hook output) nil)
      (when enable
        (session:remove-session-enable-hook session enable))
      (when disable
        (session:remove-session-disable-hook session disable))))
  t)

;;; ---------------------------------------------------------------------------
;;; One frame
;;; ---------------------------------------------------------------------------
;;
;; The compositor owns the loop and the clock; this is the handful of calls it makes per
;; frame, so that the buffer choice and the flip stay in the module that knows how many
;; buffers there are.

(defun vt-output-frame-target (output buffer)
  "A render target over BUFFER, made once and kept until OUTPUT is disabled.

The reference renderer's target borrows the buffer's mapping; a GPU renderer's
target is the same memory imported as a dma-buf, so either way a frame is drawn
into the buffer the CRTC will scan, with nothing copied.  Returns the target, and
signals whatever making one signals.  Targets have to be destroyed before the mapping
and the descriptor are: DISABLE-VT-OUTPUT does that, in that order."
  (let ((targets (vt-output-targets output)))
    (or (gethash buffer targets)
        (setf (gethash buffer targets)
              (let ((renderer (vt-output-renderer output))
                    (scanout (vt-output-scanout output)))
                (if (typep renderer 'cf.render.gles2:gles2-renderer)
                    (cf.render.gles2:make-target-from-dmabuf
                     renderer
                     (drm:drm-export-dmabuf (drm:drm-scanout-device scanout) buffer)
                     (drm:dumb-buffer-width buffer)
                     (drm:dumb-buffer-height buffer)
                     (drm:dumb-buffer-pitch buffer)
                     (drm:dumb-buffer-fourcc buffer))
                    (drm:drm-scanout-target buffer)))))))

(defun discard-frame-targets (output)
  (let ((targets (vt-output-targets output)))
    (maphash (lambda (buffer target)
               (declare (ignore buffer))
               (ignore-errors (render:destroy-target target)))
             targets)
    (clrhash targets)))

;;; ---------------------------------------------------------------------------
;;; What each buffer may still be trusted to hold
;;; ---------------------------------------------------------------------------
;;
;; A frame is drawn into a buffer the display is not reading, so what a buffer holds is
;; as old as the last frame drawn into it, and the frames in between are the ones it
;; missed.  Two buffers alternate by construction (DRM-SCANOUT-NEXT-BUFFER is the buffer
;; the display is not reading), so a buffer drawn at frame N is drawn again at N + 2,
;; and a history of the last two changes would cover everything it missed.
;;
;; That assumption fails whenever a frame presents nothing.  A frame that paints nothing
;; does not flip, a flip is what moves the front buffer, so the *same* buffer is drawn
;; again and the other one falls three frames behind -- and after a stretch of frames
;; that presented nothing, a buffer was measured 105 frames old and owed one band.  A
;; two-frame history cannot say what a frame three back changed, so such a buffer was
;; painted whole: roughly 16 ms of repainting whose cost was capped but whose frequency
;; was not.
;;
;; So the debt is accumulated per buffer rather than derived from a shared history: a
;; buffer owes the union of the changes of every frame after the one its pixels were
;; brought up to date with, an empty frame contributes nothing, and a wholesale change
;; (recorded as :FULL) makes every other buffer whole because all of its pixels were
;; replaced.  Nothing is evicted, so there is no depth limit, and no frame number is
;; needed to ask the question -- only to know whether a frame is newer than a buffer.
;;
;; What goes into a debt is what changed on the screen -- what a frame painted relative
;; to the frame before -- and never what a buffer had to repaint because it was whole.
;; Those look alike until a buffer's first paint: recording that frame as "everything
;; changed" makes every buffer that missed it whole, which makes the next frame's paint
;; whole, which is recorded as "everything changed" again.  Two buffers alternate by
;; construction, so that loop would never end and the whole output would be repainted
;; every frame.

(defstruct (vt-buffer-debt (:constructor make-vt-buffer-debt))
  "What one scanout buffer owes.

PENDING is the union of the changes of the frames this buffer missed, or FULL-P when a
frame that changed everything is one of them.  ANSWERED is the region the last
VT-BUFFER-REPAINT-REGION handed out, which the caller may still be drawing from: the two
are swapped when the answer is given, so the answer is a region this buffer owns and a
frame allocates nothing."
  (pending (render:make-region))
  (answered (render:make-region))
  (full-p nil))

(defun vt-buffer-debt (output buffer)
  "BUFFER's debt, made on first use."
  (or (gethash buffer (vt-output-buffer-repaints output))
      (setf (gethash buffer (vt-output-buffer-repaints output))
            (make-vt-buffer-debt))))

(defun vt-buffer-repaint-region (output buffer)
  "What BUFFER has to repaint before a frame can be shown from it.

A buffer the card has never been given is painted whole, and so is one whose pixels are
unknown: a frame that changed everything (the first frame, a stacking change, a resume)
while this buffer was not the one being drawn.  Answers :FULL in that case and a region
otherwise.

Otherwise the answer is the union of the changes of every frame this buffer missed,
accumulated per buffer as the frames are recorded -- so a frame that changed nothing
adds nothing, and a debt never goes stale for being old.  Answering resets the debt:
the region returned is exactly what the frame now being prepared is responsible for,
whether it paints it or repairs it by copying.

The returned region belongs to OUTPUT and is reused for that buffer, so a caller must
either merge it into its own region or draw before the next prepare."
  (cond
    ((null (gethash buffer (vt-output-buffer-frames output))) :full)
    (t
     (let* ((debt (vt-buffer-debt output buffer))
            (answered (vt-buffer-debt-answered debt)))
       (if (vt-buffer-debt-full-p debt)
           ;; The frame that takes this answer paints the buffer whole, so the debt
           ;; restarts empty -- in PENDING, which no caller is reading: ANSWERED is
           ;; the region an answer hands out.
           (progn (setf (vt-buffer-debt-full-p debt) nil)
                  (render:region-clear (vt-buffer-debt-pending debt))
                  :full)
           (let ((pending (vt-buffer-debt-pending debt)))
             (render:region-clear answered)
             (setf (vt-buffer-debt-pending debt) answered
                   (vt-buffer-debt-answered debt) pending)
             pending))))))

(defparameter +vt-repair-copy-ceiling+ (* 1024 1024)
  "Pixels above which a repair is *painted* instead of copied.

A copy reads the other scanout buffer's mapping, and a dumb buffer's mapping is
write-combined: measured on card1, a full-screen repair (8.3M pixels, 33 MB) took ~300 ms
of one cycle -- `dispmax=352.3ms` with `draw=0.0ms` and `cpy=8294400` in the frame log --
where painting the same region from the scene costs ~16 ms.  Uncached reads are the
reason the copy that wins for a status line loses for a screen.

Below this ceiling the copy is the cheaper answer, and the argument for preferring it
holds unchanged: it reads no client, so no window can be sampled mid-paint.  Above it the
frame paints, which is merely slower and always correct.")

(defun vt-frame-repair-region (output required damage target)
  "What of REQUIRED the copy has to supply because the frame will not paint it; or NIL.

OUTPUT owns the scratch region and TARGET is the buffer the frame is being drawn into.
REQUIRED is this buffer's debt -- what it missed -- and DAMAGE is what the frame is
about to paint.  Copying the part the paint already covers is waste: on a steady
animation the debt *is* the change, so every frame would copy a box and then paint the
same box over it.  The repair is therefore the difference, and it is empty -- NIL, no
draw at all -- whenever the frame's own change covers the debt.

The answer is a region this output owns and reuses; the caller must copy it before the
next prepare.  A debt larger than +VT-REPAIR-COPY-CEILING+ answers NIL: those pixels are
painted, because copying them out of a write-combined mapping costs more than drawing
them."
  (when (and required (not (eq damage :full)))
    (let ((scratch (or (vt-output-copy-scratch output)
                       (setf (vt-output-copy-scratch output) (render:make-region)))))
      (cond
        ((eq required :full)
         (render:region-set-rect scratch 0 0
                                 (render:target-width target)
                                 (render:target-height target)))
        (t (render:region-copy scratch required)))
      (render:region-subtract scratch scratch damage)
      ;; A copy of this size is slower than the paint it replaces, because the pixels
      ;; come out of a write-combined mapping.  Answer NIL -- "not offered" -- and the
      ;; caller paints the debt, which is what it does when no repairer exists.
      (unless (or (render:region-empty-p scratch)
                  (> (render:region-area scratch) +vt-repair-copy-ceiling+))
        scratch))))

(defun vt-output-copy-repair (output buffer target next-frame region)
  "Copy REGION from the other scanout buffer into TARGET; REGION, or NIL if it did not.

Two scanout buffers alternate, so the buffer the display is not reading holds exactly
the frame this one missed -- frame NEXT-FRAME - 1 -- with pixels that were committed
when they were painted.  Repairing the debt by copying that region costs one blit and
reads no client at all.  Re-compositing the windows to rebuild the frame instead reads
every client's buffer again, at a moment no client chose, and a client that paints in
place (Emacs used one shm buffer for thousands of frames) can then be sampled
mid-paint -- a one-refresh flash of that window.

The copy is offered only when the other buffer is exactly one frame old and its target
still exists.  Both are false on the first frame, after a disable, and whenever a frame
was skipped; then the answer is NIL and the caller paints, which is merely slower and
always correct.

REGION is what the frame will not paint (VT-FRAME-REPAIR-REGION); a :full debt arrives
as the whole target's rectangle, because copying the whole of a one-frame-old buffer is
exactly the frame it holds."
  (let* ((scanout (vt-output-scanout output))
         (other (and scanout
                     (find-if (lambda (candidate) (not (eq candidate buffer)))
                              (drm:drm-scanout-buffers scanout))))
         (source (and other (gethash other (vt-output-targets output)))))
    (when (and source
               (not (render:region-empty-p region))
               (eql (gethash other (vt-output-buffer-frames output)) (1- next-frame)))
      (when (render:copy-target-region source target region)
        region))))

(defun record-vt-frame-damage (output frame change)
  "Remember what FRAME changed on the screen for OUTPUT: CHANGE, or NIL for
`everything'.

Every buffer the frame is newer than owes it: the union of its debt and CHANGE, or
\"pixels unknown\" when CHANGE is NIL.  A buffer drawn *in* FRAME owes nothing -- the
paint that frame made brought its pixels up to date -- which is why the preparer records
the buffer's frame number before the presenter gets here.  Returns NIL.

CHANGE is what changed on the screen, never what a buffer repainted because it was
whole.  An empty CHANGE adds nothing, and that is the whole point of a debt being
accumulated rather than a history being kept: the frame still happened, and no frame
around it is evicted for it."
  (maphash (lambda (buffer held)
             (when (< held frame)
               (let ((debt (vt-buffer-debt output buffer)))
                 (cond
                   ((null change)
                    (setf (vt-buffer-debt-full-p debt) t))
                   ((or (vt-buffer-debt-full-p debt)
                        (render:region-empty-p change)))
                   (t
                    (render:region-union (vt-buffer-debt-pending debt)
                                         (vt-buffer-debt-pending debt)
                                         change))))))
           (vt-output-buffer-frames output))
  nil)

(defun render-vt-output (output scene &key damage (background #xFF000000))
  "Draw SCENE into the buffer the next flip will show; return that buffer.

DAMAGE is a device-pixel region of what changed, or NIL for a full repaint: a damaged
frame paints no background, so what it did not damage keeps the pixels it had.
BACKGROUND is the ARGB8888 colour painted first on a full repaint, opaque black by
default.  An output the seat has disabled has no buffer to draw into, and signals an
error instead of drawing into memory nothing will ever scan out.

This is the manual frame path, for a REPL or a probe: it does not consume a frame
number and does not record what it painted, so a compositor that wants the damage
history of MAKE-VT-FRAME-HOOKS uses those hooks and not this."
  (let ((scanout (vt-output-scanout output)))
    (unless scanout
      (error "this output is disabled: the seat has not given its card back yet"))
    (let* ((buffer (drm:drm-scanout-next-buffer scanout))
           (target (vt-output-frame-target output buffer)))
      (unless damage
        (render:fill-target target background))
      (scene:scene-render-items scene target :damage damage)
      buffer)))

(defun present-vt-output (output &key (timeout-ms 1000) async-p)
  "Flip to the buffer RENDER-VT-OUTPUT drew into and wait for the kernel's vblank.

TIMEOUT-MS (default 1000) bounds the wait, and the answer is the flip's event.
ASYNC-P asks for an asynchronous flip, which a tearing-control surface allows.
Waiting is the whole of this call: the next frame is drawn into the other buffer,
which is why there are two, and a frame drawn into the buffer being scanned out
would tear.

This is the call for a caller that holds the screen; a frame that may be drawn while
somebody else takes it wants VT-OUTPUT-PRESENT, which answers a lost frame instead of
signalling one."
  (let ((scanout (vt-output-scanout output)))
    (unless scanout
      (error "this output is disabled: there is nothing to present on"))
    (drm:drm-scanout-present-next scanout :timeout-ms timeout-ms :async-p async-p)))

;;; ---------------------------------------------------------------------------
;;; Direct scanout: one client's buffer as the whole screen
;;; ---------------------------------------------------------------------------
;;
;; A frame that composites is never wrong.  A frame that sends a client's buffer
;; straight to the plane is wrong in ways pixels do not recover from -- a tiled layout
;; read as packed shows a mosaic, not a warning -- so the whole of the decision is a list
;; of reasons not to, and every condition is a refusal unless it is certainly true.

(defun vt-direct-scanout-decision (output scene)
  "Whether this frame on OUTPUT is one client buffer that can go straight to the plane.

SCENE is the frame's draw list.  Answers (values BUFFER ITEM) for a direct frame, or
(values NIL NIL REASON DETAIL) for a composited one -- four values either way, so a
caller can destructure once and a test can ask for the reason without knowing which kind
of frame it was.  REASON names the first check that failed, in the order the checks are
made, and DETAIL is the line a person reads: a run whose `direct=' is zero and whose log
says nothing is a run nobody can diagnose.

The refusal list, in order: `:no-scanout' (the output is disabled), `:no-plane' (the
legacy path: no plane object), `:no-formats' (IN_FORMATS was never read), `:pointer' (the
scene has to paint the pointer), `:empty' (nothing is drawn at all -- a screen with no
client on it), `:items' (more than one thing is drawn: a second window, a menu),
`:not-a-buffer', `:shm' (a shared-memory buffer nothing can scan), `:not-drawable',
`:transparent' (a buffer with alpha needs what is behind it), `:offset' (the window is not
at the origin), `:covering' (an edge is left bare) and `:layout' (the plane's table does
not list this format and modifier).  Three more are the presenter's own, after this
function said yes: `:import` -- the card refused to name the buffer to the plane;
`:commit` -- the plane refused the flip, which is a verdict about that memory and is
remembered; and `:room` -- the driver had no VRAM or IOMMU space to pin the framebuffer
for that flip, which is a fact about the card at that moment and is *not* remembered."
  (let ((scanout (vt-output-scanout output)))
    (cond
      ((null scanout)
       (values nil nil :no-scanout "the output is disabled"))
      ((null (drm:drm-scanout-plane scanout))
       ;; The requirement is the plane, not the commit path: the plane carries the
       ;; IN_FORMATS table this decision is made against, and a screen with no plane
       ;; object has no table to ask -- the legacy SETCRTC path, where a layout cannot
       ;; be checked.  (A legacy PAGE_FLIP can name any framebuffer, so if a legacy
       ;; screen ever learns its plane, this is the one clause that changes.)
       (values nil nil :no-plane "the screen has no primary plane (legacy path)"))
      ((null (drm:drm-scanout-in-formats scanout))
       (values nil nil :no-formats "the primary plane's IN_FORMATS was not read at open"))
      ((and (scene:scene-cursor-visible-p scene)
            (not (scene:scene-cursor-drawn-elsewhere-p scene)))
       (values nil nil :pointer "the pointer is painted into the frame, not on its own plane"))
      (t
       (let ((drawn (remove-if #'scene:draw-item-cursor-p
                               (scene:scene-draw-list scene))))
         (cond
           ;; An empty scene is not a count: `0 things are drawn' and `2 things are
           ;; drawn' are two different situations, and a run that says both are `:items'
           ;; says nothing when the second one arrives.  A reason is reported once per
           ;; kind, so the kind that the first frame burns must not be the one that
           ;; hides the refusal a later frame is about.
           ((null drawn)
            (values nil nil :empty "nothing is drawn: there is no client window to scan"))
           ((/= 1 (length drawn))
            (values nil nil :items
                    (format nil "~D things are drawn, not one client window"
                            (length drawn))))
           (t
            (let* ((item (first drawn))
                    (buffer (scene:draw-item-buffer item)))
               (cond
                 ((not (eq (scene:draw-item-kind item) :buffer))
                  (values nil nil :not-a-buffer
                          (format nil "the frame is a ~(~A~), not a client's buffer"
                                  (scene:draw-item-kind item))))
                 ((not (typep buffer 'render:dmabuf-buffer))
                  (values nil nil :shm
                          (format nil "the client's buffer is a ~A; only a dma-buf is scanned"
                                  (class-name (class-of buffer)))))
                 ((not (render:buffer-drawable-p buffer))
                  (values nil nil :not-drawable "the client's buffer cannot be read right now"))
                 ((not (render:buffer-opaque-p buffer))
                  (values nil nil :transparent
                          "the client's buffer has alpha, so what is behind it matters"))
                 ((or (not (zerop (scene:draw-item-x item)))
                      (not (zerop (scene:draw-item-y item))))
                  (values nil nil :offset
                          (format nil "the window starts at (~D, ~D), not at the screen's origin"
                                  (scene:draw-item-x item) (scene:draw-item-y item))))
                 ((or (< (scene:draw-item-width item) (vt-output-width output))
                      (< (scene:draw-item-height item) (vt-output-height output)))
                  ;; An edge left bare is a background only the compositor can paint.
                  (values nil nil :covering
                          (format nil "the window is ~Dx~D at (~D, ~D), the screen ~Dx~D"
                                  (scene:draw-item-width item)
                                  (scene:draw-item-height item)
                                  (scene:draw-item-x item)
                                  (scene:draw-item-y item)
                                  (vt-output-width output)
                                  (vt-output-height output))))
                 ((not (drm:drm-format-supported-p
                        (drm:drm-scanout-in-formats scanout)
                        (drm:drm-scanout-modifiers scanout)
                        (render:dmabuf-buffer-fourcc buffer)
                        (render:dmabuf-buffer-modifier buffer)))
                  (values nil nil :layout
                          (format nil "#x~8,'0X #x~X is not in the plane's IN_FORMATS"
                                  (render:dmabuf-buffer-fourcc buffer)
                                  (render:dmabuf-buffer-modifier buffer))))
                 ((vt-buffer-refused-p output buffer)
                  (values nil nil :commit
                          "the plane refused this buffer's framebuffer, so it is painted"))
                 (t (values buffer item)))))))))))

(defun vt-buffer-refused-p (output buffer)
  "Has the plane refused the framebuffer naming BUFFER?  Prunes the dead as it asks.

A buffer whose *commit* was refused is remembered, because that is a verdict about that
memory: the layout will not scan, and asking again every frame is a lost frame every
frame.  The answer is a reference to the client's `wl_buffer`, which the client may
destroy at any moment -- and a destroyed one is not a verdict about anything, so the
entry goes.  It is pruned here, on the question, rather than at destroy time: nothing has
to be told about the output, no registry is needed, and the memory is released on the
first frame after the client lets go (the same shape as PRUNE-SURFACES)."
  (let ((refused (vt-output-direct-refused output)))
    (when (some #'srv:resource-destroyed-p refused)
      (setf refused (remove-if #'srv:resource-destroyed-p refused)
            (vt-output-direct-refused output) refused))
    (not (null (member buffer refused :test #'eq)))))

(defun vt-output-gpu-ms (output)
  "The most recent completed GPU measurement of a frame on OUTPUT, in milliseconds.

Answers NIL when there is none: no timer query on this driver, no frame measured yet, or
no GPU renderer behind OUTPUT.  The startup line says which renderer this is; the frame
log prints `gpu=' only when there is a number, so a run without one cannot be mistaken
for a run with a free frame."
  (let* ((renderer (vt-output-renderer output))
         (seconds (and renderer (render:gpu-frame-seconds renderer))))
    (when seconds (* 1000.0 seconds))))

(defun vt-buffer-description (buffer)
  "BUFFER as one line a refusal can carry: layout, size and how many planes it names.

A refusal that says only `the card refused the commit' leaves the reader asking which
buffer: a layout the plane's table accepted, a size the plane's scaling limits refused, or
a compressed buffer that needs planes the framebuffer path cannot name are three different
answers, and only the second is about the size."
  (format nil "~A modifier #x~X ~Dx~D, ~D plane~:P"
          (cf.dmabuf:format-name (render:dmabuf-buffer-fourcc buffer))
          (render:dmabuf-buffer-modifier buffer)
          (render:dmabuf-buffer-width buffer)
          (render:dmabuf-buffer-height buffer)
          (length (render:dmabuf-buffer-planes buffer))))

(defun vt-direct-scanout-candidate (output scene)
  "The one client buffer that can go straight to the plane for this frame, or NIL.

Answers (values BUFFER ITEM) when the screen is exactly one opaque client buffer that
covers it, in a layout the plane says it will scan, with the pointer on its own
plane or absent.  Everything else -- a popup, a second window, the switcher, a
non-opaque buffer, a pointer the scene has to paint, a legacy (non-atomic) screen, an
uncovered edge, a shared-memory buffer nothing can scan -- answers NIL and the frame
composites, which is what it did before this existed.  VT-DIRECT-SCANOUT-DECISION says
which of those it was."
  (multiple-value-bind (buffer item)
      (vt-direct-scanout-decision output scene)
    (when buffer (values buffer item))))

(defun ensure-vt-direct-framebuffer (output buffer)
  "A framebuffer id naming BUFFER's dma-buf to OUTPUT's CRTC, imported at most once.

Answers the existing framebuffer when BUFFER is the one already imported, and NIL when
there is no plane list or the card refuses to name it.  The import is a GEM handle and a
framebuffer over it: both references to memory this process does not own, dropped by
RELEASE-VT-DIRECT-FRAMEBUFFER when the screen stops showing it (or the output closes).
An import made from a *client's* descriptor is always a handle of this process's own --
unlike a descriptor this device exported, which comes back as the same handle it went out
as -- so closing it here cannot empty a scanout buffer."
  (or (and (eq buffer (vt-output-direct-buffer output))
           (vt-output-direct-framebuffer output))
      (let* ((scanout (vt-output-scanout output))
             (device (drm:drm-scanout-device scanout))
             (plane (first (render:dmabuf-buffer-planes buffer))))
        (when plane
          (release-vt-direct-framebuffer output)
          ;; A refusal here is a composited frame, never a dead compositor: the card can
          ;; disagree with its own table, and a client's descriptor can be one this
          ;; process cannot name.  Measured once the hard way: a
          ;; `drmPrimeFDToHandle: Bad file descriptor' out of the presenter ended the
          ;; session for the first covering dma-buf client.  The reason is kept for the
          ;; presenter to log once.
          (handler-case
              (let* ((handle (drm:drm-import-dmabuf device (render:dmabuf-plane-fd plane)))
                     (framebuffer
                       (handler-case
                           (drm:drm-add-framebuffer2
                            device
                            :width (render:dmabuf-buffer-width buffer)
                            :height (render:dmabuf-buffer-height buffer)
                            :fourcc (render:dmabuf-buffer-fourcc buffer)
                            :handle handle
                            :pitch (render:dmabuf-plane-stride plane)
                            :offset (render:dmabuf-plane-offset plane)
                            :modifier (render:dmabuf-buffer-modifier buffer))
                         (error (condition)
                           ;; The plane said this layout was scanable, so a refusal here
                           ;; is the driver disagreeing with its own table: the import
                           ;; goes back and the frame composites.
                           (drm:drm-release-dmabuf-import device handle)
                           (error condition)))))
                (setf (vt-output-direct-buffer output) buffer
                      (vt-output-direct-framebuffer output) framebuffer
                      (vt-output-direct-import output) handle
                      (vt-output-direct-import-note output) nil
                      (vt-output-direct-layout output)
                      (list (render:dmabuf-buffer-fourcc buffer)
                            (render:dmabuf-buffer-modifier buffer)
                            (render:dmabuf-buffer-width buffer)
                            (render:dmabuf-buffer-height buffer)))
                framebuffer)
            (drm:drm-error (condition)
              (setf (vt-output-direct-import-note output) (princ-to-string condition))
              nil))))))

(defun vt-release-retired-framebuffers (output)
  "Give back every framebuffer of OUTPUT whose flip has been replaced.  Idempotent.

Called after a frame has reached the screen, because that is the first moment at which
the framebuffer it replaced is not the one the plane is reading.  Returns no values."
  (let ((scanout (vt-output-scanout output)))
    (when scanout
      (let ((device (drm:drm-scanout-device scanout)))
        (dolist (entry (vt-output-direct-retired output))
          (ignore-errors (drm:drm-release-framebuffer device (car entry)))
          (when (cdr entry)
            (ignore-errors (drm:drm-release-dmabuf-import device (cdr entry))))))))
  (setf (vt-output-direct-retired output) '())
  (values))

(defun release-vt-direct-framebuffer (output &key (defer t))
  "Stop showing the client's buffer: retire its framebuffer, or give it back now.

DEFER (the default) is the honest one for a running screen: the framebuffer that is
scanning out right now cannot be released before something else is, so it is retired and
freed after the next flip (VT-RELEASE-RETIRED-FRAMEBUFFERS).  Releasing it immediately
is for a scanout that is closing, where no flip will come.  Idempotent."
  (let ((scanout (vt-output-scanout output)))
    (when scanout
      (let ((device (drm:drm-scanout-device scanout))
            (framebuffer (vt-output-direct-framebuffer output))
            (handle (vt-output-direct-import output)))
        (cond
          ((null framebuffer))
          (defer
           (push (cons framebuffer handle) (vt-output-direct-retired output)))
          (t
           (ignore-errors (drm:drm-release-framebuffer device framebuffer))
           (when handle
             (ignore-errors (drm:drm-release-dmabuf-import device handle))))))))
  (setf (vt-output-direct-buffer output) nil
        (vt-output-direct-framebuffer output) nil
        (vt-output-direct-import output) nil)
  (unless defer (vt-release-retired-framebuffers output))
  (values))

(defun vt-note-direct-refusal (output reason detail)
  "Say why OUTPUT's frame was composited, once per kind of refusal per run.

REASON is the keyword and DETAIL the line a person reads.  A run whose `direct=' is zero
and whose log says nothing is a run nobody can diagnose.  Once per kind, because the
answer repeats every frame (30 times a second on a 4K screen), and a reason that changes
-- the client committing a dma-buf after a first shm frame, a pointer arriving, a popup --
is logged when it changes, which is when it is news.  Answers true when it logged."
  (unless (eq reason (vt-output-direct-refusal output))
    (setf (vt-output-direct-refusal output) reason)
    (incf (vt-output-direct-refusals output))
    (srv:log-message :info "vt: no direct scanout (~(~A~)): ~A" reason detail)
    t))

(defun vt-output-scannable-formats (output)
  "The primary plane's (FOURCC . MODIFIERS) table, in the shape DMABUF's feedback takes.

NIL means nobody described a plane -- the legacy path, or an output that is not enabled.
An empty list would mean a plane that scans nothing, which is a different statement, and
the dmabuf global treats the two differently: NIL advertises everything the renderer
imports.

This is what makes a buffer a client allocates one the plane can show: the client chooses
from this list, so a layout it picks here is a layout `drm-format-supported-p' will accept
when the frame is presented."
  (let ((scanout (vt-output-scanout output)))
    (when (and scanout (drm:drm-scanout-plane scanout))
      (let ((formats (drm:drm-scanout-in-formats scanout))
            (modifiers (drm:drm-scanout-modifiers scanout)))
        (when formats
          (loop for fourcc in formats
                collect (cons fourcc
                              (loop for (modifier . fourccs) in modifiers
                                    when (member fourcc fourccs)
                                      collect modifier))))))))

(defparameter +screen-recovery-limit+ 3
  "How many refused flips in a run are repaired with a modeset before giving up.

A repair that has to be applied again and again is not working, so the limit turns a
looping modeset into one logged statement that the screen cannot be recovered.")

(defun vt-skip-recovery (condition why)
  "Say that a refused flip will not be repaired, and why.  Answers NIL."
  (srv:log-message :warn "vt: a flip was refused (~A); no modeset: ~A" condition why)
  nil)

(defun vt-attempt-screen-recovery (output scanout condition)
  "Program SCANOUT's CRTC with our own buffer again, and say what happened."
  (let* ((device (drm:drm-scanout-device scanout))
         ;; The buffer this frame was drawn into; a caller that presents without a
         ;; preparer gets the one the screen would flip to next, which is the only honest
         ;; guess and still a modeset to a buffer of ours.
         (buffer (or (vt-output-current-buffer output)
                     (drm:drm-scanout-next-buffer scanout)))
         (framebuffer (drm:drm-add-framebuffer device buffer)))
    (handler-case
        (progn
          (drm:drm-program-crtc
           device
           (drm:drm-scanout-crtc-id scanout)
           framebuffer 0 0
           (list (drm:drm-connector-id (drm:drm-scanout-connector scanout)))
           (drm:drm-scanout-mode scanout))
          (setf (drm:drm-scanout-front scanout)
                (position buffer (drm:drm-scanout-buffers scanout)))
          (incf (vt-output-screen-recoveries output))
          (forget-vt-screen-contents output)
          ;; The modeset has put our buffer on the plane: the client's framebuffer it
          ;; replaced can go.
          (vt-release-retired-framebuffers output)
          (srv:log-message
           :warn
           "vt: a modeset put our buffer back~@[ (the screen had shown #x~8,'0X + ~
#x~X, ~Dx~D)~] -- the flip before it was refused (~A)"
           (first (vt-output-direct-layout output))
           (second (vt-output-direct-layout output))
           (third (vt-output-direct-layout output))
           (fourth (vt-output-direct-layout output))
           condition)
          t)
      (drm:drm-error (second-condition)
        (srv:log-message
         :warn "vt: a flip was refused and the modeset that would repair it failed too: ~A"
         second-condition)
        nil))))

(defun vt-recover-screen (output condition)
  "Put OUTPUT's own buffer back on the screen with a modeset after CONDITION, or NIL.

A flip changes one plane property by design.  Measured on card1: after the first direct
frame the plane was showing a client's tiled dma-buf, and *every* later commit was refused
with EINVAL -- the compositor's own flips, and the cursor plane's -- so the screen froze on
the client's buffer.  A modeset is the same picture by a call that is allowed to reprogram
the timing, and SETCRTC is one, so that is the repair.  Answers true when the repair
worked, and NIL when it was skipped or itself failed.

Not for a screen somebody took away (a lost frame is not ours to repair), and not more
than +SCREEN-RECOVERY-LIMIT+ times: if a modeset does not settle it, a compositor that
modesets every frame is a compositor that flickers instead of saying it cannot.  Every
answer -- repair or skip -- is said once, because a skipped repair is a decision."
  (let ((scanout (vt-output-scanout output)))
    (cond
      ((null scanout)
       (vt-skip-recovery condition "the output is disabled"))
      ((null (drm:drm-scanout-plane scanout))
       (vt-skip-recovery condition "the screen has no primary plane"))
      ((drm:drm-error-not-master-p condition)
       (vt-skip-recovery condition "the screen is not ours"))
      ((eq :await-flip (drm:drm-error-operation condition))
       (vt-skip-recovery condition "the flip was accepted and never retired"))
      ((>= (vt-output-screen-recoveries output) +screen-recovery-limit+)
       (vt-skip-recovery condition
                         (format nil "a modeset has already been tried ~D times"
                                 (vt-output-screen-recoveries output))))
      (t
       (srv:log-message
        :warn "vt: a flip was refused (~A); repairing the screen with a modeset" condition)
       (vt-attempt-screen-recovery output scanout condition)))))

(defun vt-output-present-composited (output &key async-p)
  "Present OUTPUT's own buffer, repairing the screen if a flip refuses it.

Returns the flip's event, or :LOST.  A card that will not flip is a lost frame and, where a
modeset can, a repaired screen; it is never the end of the session.  The frame is drawn and
not shown, which is what the lost-frame counter records, and the card's own words are
logged once.

ASYNC-P asks for an asynchronous flip.  A driver that advertises the capability but
refuses the flag is remembered as not offering it, and the frame is retried as an
ordinary vsync flip before the modeset-repair path is considered.

A frame that reaches the screen also releases the client framebuffer it replaced: that is
the first moment at which the plane is not reading it."
  (flet ((present (async)
           (let ((result (vt-output-present output :async-p async)))
             (unless (eq result :lost)
               (vt-release-retired-framebuffers output))
             result)))
    (handler-case
        (if async-p
            (handler-case (present t)
              (drm:drm-error (condition)
                (if (or (drm:drm-error-not-master-p condition)
                        (eq :await-flip (drm:drm-error-operation condition)))
                    (error condition)
                    (progn
                      (when (vt-output-scanout output)
                        (setf (drm:drm-scanout-async-flip-available-p
                               (vt-output-scanout output))
                              nil))
                      (srv:log-message
                       :warn
                       "vt: async flip was refused (~A); using vsync flips from now on"
                       condition)
                      (present nil)))))
            (present nil))
      (drm:drm-error (condition)
        (if (vt-recover-screen output condition)
            (handler-case
                (let ((result (vt-output-present output)))
                  (unless (eq result :lost)
                    (vt-release-retired-framebuffers output))
                  result)
              (drm:drm-error (second-condition)
                (vt-note-screen-loss output second-condition)))
            (vt-note-screen-loss output condition))))))

(defun vt-output-present-frame (output compositor &key tearing-p)
  "Present one frame of OUTPUT, a client's buffer straight to the plane when allowed.

COMPOSITOR supplies the scene, and this is the presenter half of MAKE-VT-FRAME-HOOKS.
Returns (values EVENT DIRECT-P): the flip's event or :LOST, and true when the frame was the
client's buffer rather than the compositor's own.  TEARING-P says every surface in the
frame asked for asynchronous presentation; the card's async-flip capability decides
whether that turns into an asynchronous flip.

Engaging and disengaging both forget what this output's own buffers hold: while the screen
shows a client's memory, our buffers are not a description of it, and the first composited
frame after the screen comes back must paint whole (the same rule a lost frame gets).

A direct frame is still a frame: the sequence advanced in the preparer and the flip is
counted here, so sequence minus flips stays 0 across the transition and a stall cannot
hide in it."
  (multiple-value-bind (buffer item reason detail)
      (vt-direct-scanout-decision output (headless:compositor-scene compositor))
    (declare (ignore item))
    (unless buffer (vt-note-direct-refusal output reason detail))
    (let* ((scanout (vt-output-scanout output))
           (async-p (and tearing-p scanout
                         (drm:drm-scanout-async-flip-available-p scanout))))
    (cond
      (buffer
       (let ((framebuffer (ensure-vt-direct-framebuffer output buffer)))
         (if (null framebuffer)
             ;; No framebuffer: either a buffer with no plane list, or the card refused
             ;; to name it (ENSURE-VT-DIRECT-FRAMEBUFFER keeps the reason).  Either way
             ;; the frame composites, and the reason is said once.
             (progn (when (vt-output-direct-import-note output)
                      (vt-note-direct-refusal output :import
                                              (vt-output-direct-import-note output)))
                    (when (vt-output-direct-p output)
                      (setf (vt-output-direct-p output) nil)
                      (release-vt-direct-framebuffer output)
                      (forget-vt-screen-contents output))
                    (values (vt-output-present-composited output :async-p async-p) nil))
             (progn
               (unless (vt-output-direct-p output)
                 (forget-vt-screen-contents output))
               (handler-case
                   (let ((event (handler-case
                                    (drm:drm-scanout-present-framebuffer
                                     (vt-output-scanout output) framebuffer
                                     :async-p async-p)
                                  (drm:drm-error (condition)
                                    (if (and async-p
                                             (not (drm:drm-error-not-master-p condition))
                                             (not (eq :await-flip
                                                      (drm:drm-error-operation condition))))
                                        (progn
                                          (setf (drm:drm-scanout-async-flip-available-p
                                                 scanout)
                                                nil)
                                          (srv:log-message
                                           :warn
                                           "vt: async flip was refused (~A); using vsync flips from now on"
                                           condition)
                                          (drm:drm-scanout-present-framebuffer
                                           (vt-output-scanout output) framebuffer
                                           :async-p nil))
                                        (error condition))))))
                     (setf (vt-output-direct-p output) t)
                     (incf (vt-output-direct-frames output))
                     ;; The framebuffer this frame replaced is off the plane now, and
                     ;; only now.
                     (vt-release-retired-framebuffers output)
                     (values event t))
                 (drm:drm-error (condition)
                   ;; A flip of a client's buffer can be refused where a flip of ours is
                   ;; not: the layout, the plane's scaling limits, a tiled framebuffer the
                   ;; plane will not take.  It is a lost frame and a composited one after
                   ;; it, never the end of the session.
                   (forget-vt-screen-contents output)
                   (incf (vt-output-lost-frames output))
                   (cond
                     ((or (drm:drm-error-not-master-p condition)
                          (eq :await-flip (drm:drm-error-operation condition)))
                      (values :lost nil))
                     ((eql (drm:drm-error-errno condition) ffi:+enospc+)
                      ;; Not a fact about this buffer: the driver had no VRAM or IOMMU
                      ;; space to pin the framebuffer *for this flip*, which the DRM
                      ;; documentation names as what ENOSPC means from an atomic commit.
                      ;; Remembering the buffer would retire memory that the next attempt
                      ;; can pin -- measured on card1, where the first two engage flips of
                      ;; a 4K client were refused ENOSPC and the frames after them went
                      ;; straight to the plane.
                      (vt-note-direct-refusal
                       output :room
                       (format nil "~A (~A)" (princ-to-string condition)
                               (vt-buffer-description buffer)))
                      (values :lost nil))
                     (t
                      (setf (vt-output-direct-p output) nil
                            (vt-output-direct-refused output)
                            (cons buffer
                                  (remove buffer (vt-output-direct-refused output)
                                          :test #'eq)))
                      (release-vt-direct-framebuffer output)
                      (vt-note-direct-refusal
                       output :commit
                       (format nil "~A (~A)" (princ-to-string condition)
                               (vt-buffer-description buffer)))
                      (values :lost nil)))))))))
      (t
       (when (vt-output-direct-p output)
         (setf (vt-output-direct-p output) nil)
         (release-vt-direct-framebuffer output)
         (forget-vt-screen-contents output))
       (values (vt-output-present-composited output :async-p async-p) nil))))))

(defun vt-note-screen-loss (output condition)
  "Say what OUTPUT's screen refused to take, once in a run; count the frame lost.

CONDITION is the error the card answered.  A run whose `lost=' climbs with nothing in the
log is a run nobody can diagnose, and the two ways a frame is lost -- the screen was taken
away, or the card refused the commit -- have different answers.  Returns :LOST."
  (unless (vt-output-screen-loss-note output)
    (let ((note (princ-to-string condition)))
      (setf (vt-output-screen-loss-note output) note)
      (srv:log-message :warn "vt: the screen refused a frame: ~A" note)))
  (incf (vt-output-lost-frames output))
  :lost)

(defun vt-output-present (output &key (timeout-ms 1000) async-p)
  "Present the frame drawn into OUTPUT's next buffer: its event, or :LOST.

TIMEOUT-MS (default 1000) bounds how long the flip's completion is waited for, and
ASYNC-P asks the card for a tearable flip.

A frame is *lost*, and not an error, when the card stopped being ours between
drawing it and showing it.  A VT switch takes DRM master in the kernel before the
seat's disable callback arrives, so in that window a flip's commit answers EACCES,
and a flip that was already queued never has its completion delivered.  Either way
the frame will not be shown, neither is a fault in this compositor, and a session that
died on one would be a session a person could not switch away from.

Losing a frame is *visible*, and that is what keeps this from hiding a stall: the
output counts it (`lost=' in the statistics line), the frame log says `flip=lost',
and `sequence - flips' grows for a lost frame exactly as it does for a flip the
display never retired.  A run that loses frames is a run with something to explain.

What the pixels are worth afterwards is its own answer: the display is showing the
frame before this one, so the buffer this frame went into holds pixels nobody saw and
the history becomes a guess -- forgotten, and the next frame paints whole and is
presented (FORGET-VT-SCREEN-CONTENTS).  Anything else the kernel refuses is still
signalled: a commit refused for a reason that is not `not master' is a bug somebody
has to see."
  (handler-case (present-vt-output output :timeout-ms timeout-ms :async-p async-p)
    (drm:drm-error (condition)
      (if (or (drm:drm-error-not-master-p condition)
              ;; The commit was accepted and its completion never came: the card was
              ;; taken away between the two, and nothing will ever retire that flip.
              (eq :await-flip (drm:drm-error-operation condition)))
          (progn (forget-vt-screen-contents output)
                 ;; Said once, because a screen that loses every frame and a screen that
                 ;; loses none read the same in a statistics line except for one number.
                 ;; A VT switch is the ordinary case; a completion that never
                 ;; comes is not, and this is the only place it was ever decided.
                 (vt-note-screen-loss output condition))
          (error condition)))))

;;; ---------------------------------------------------------------------------
;;; The pointer on the cursor plane
;;; ---------------------------------------------------------------------------
;;
;; A DRM session that has a cursor plane can stop drawing the pointer into the frame
;; at all: the plane composites it over whatever the CRTC is scanning, and moving it
;; is one commit that costs neither a client's pixels nor a frame.  The compositor
;; asks a *mover* -- this section is the one that answers -- and the answer is
;; allowed to be no: a cursor image turned by a wl_surface transform, larger than the
;; plane's picture, or one the card will not name is drawn by the scene instead.
;;
;; What the plane shows is exactly what the software cursor would have drawn, which
;; is the invariant that keeps the two paths from being two pointers: the same image
;; (the client's surface, else the built-in arrow), the same hotspot arithmetic
;; (subtracted before scaling), the same visibility rule.

(defun ensure-vt-cursor-framebuffer (output buffer)
  "A framebuffer id naming BUFFER, a client's cursor dma-buf, to OUTPUT's cursor plane.

Imported once per image and released when the image changes or the plane stops
showing it.  A buffer the plane cannot scan answers NIL and the scene draws the
pointer, as every refusal in this area does."
  (or (and (eq buffer (vt-output-cursor-buffer output))
           (vt-output-cursor-framebuffer output))
      (let* ((scanout (vt-output-scanout output))
             (plane (and scanout (first (render:dmabuf-buffer-planes buffer)))))
        (when (and scanout plane)
          (release-vt-cursor-framebuffer output)
          (let* ((device (drm:drm-scanout-device scanout))
                 (handle (drm:drm-import-dmabuf device (render:dmabuf-plane-fd plane))))
            (multiple-value-bind (framebuffer)
                (handler-case
                    (values
                     (drm:drm-add-framebuffer2
                      device
                      :width (render:dmabuf-buffer-width buffer)
                      :height (render:dmabuf-buffer-height buffer)
                      :fourcc (render:dmabuf-buffer-fourcc buffer)
                      :handle handle
                      :pitch (render:dmabuf-plane-stride plane)
                      :offset (render:dmabuf-plane-offset plane)
                      :modifier (render:dmabuf-buffer-modifier buffer)))
                  (error (condition)
                    (drm:drm-release-dmabuf-import device handle)
                    (error condition)))
              (setf (vt-output-cursor-buffer output) buffer
                    (vt-output-cursor-framebuffer output) framebuffer
                    (vt-output-cursor-import output) handle)
              framebuffer))))))

(defun release-vt-cursor-framebuffer (output)
  "Give back the cursor's framebuffer and its import.  Idempotent."
  (let ((scanout (vt-output-scanout output)))
    (when scanout
      (let ((device (drm:drm-scanout-device scanout)))
        (when (vt-output-cursor-framebuffer output)
          (ignore-errors
            (drm:drm-release-framebuffer device (vt-output-cursor-framebuffer output))))
        (when (vt-output-cursor-import output)
          (ignore-errors
            (drm:drm-release-dmabuf-import device (vt-output-cursor-import output)))))))
  (setf (vt-output-cursor-buffer output) nil
        (vt-output-cursor-framebuffer output) nil
        (vt-output-cursor-import output) nil)
  (values))

(defun vt-cursor-image (compositor)
  "The pointer's pixels, as the cursor plane wants them.

Returns one of
  (values :buffer POINTER STRIDE WIDTH HEIGHT BUFFER-SCALE HOTSPOT-X HOTSPOT-Y)
  (values :octets OCTETS WIDTH HEIGHT 1 HOTSPOT-X HOTSPOT-Y)
  (values NIL)                                   -- nothing to show, or not showable.

The two shapes are the two things a cursor can be: a client's shared-memory buffer,
which is copied row by row straight out of its mapping, and the image the compositor
owns, which is an octet vector already.  A dma-buf cursor or a turned one answers NIL
rather than being approximated: the software path draws those correctly.

The compositor's own image is preferred while the scene says it overrides the client's,
which is how a resize arrow chosen from what is under the pointer reaches the plane too;
its hotspot is the image's, so a centred shape stays centred.  A plane that drew a
different picture from the frame would be a pointer that changes when the plane gives up."
  (let* ((scene (headless:compositor-scene compositor))
         (surface (scene:scene-cursor-surface scene))
         (own-image (scene:scene-cursor-override-p scene)))
    (cond
      ;; Visibility first, for both shapes: the compositor says whether a pointer is
      ;; seen at all (a nested session's parent draws one), and a plane that
      ;; respected it only for the built-in arrow would leave a client's hidden
      ;; pointer on the screen while the frame was told to paint none -- the "stuck
      ;; pointer" shape the mover exists to avoid.
      ((and (headless:compositor-cursor-visible-p compositor)
            (not own-image)
            (scene:client-cursor-usable-p surface)
            (zerop (or (srv:surface-buffer-transform surface) 0)))
       (let ((buffer (srv:surface-current-buffer surface)))
         (if (typep buffer 'srv:shm-buffer)
             (values :buffer
                     (srv:shm-buffer-pointer buffer)
                     (srv:shm-buffer-stride buffer)
                     (render:buffer-pixel-width buffer)
                     (render:buffer-pixel-height buffer)
                     (max 1 (or (srv:surface-buffer-scale surface) 1))
                     (scene:scene-cursor-hotspot-x scene)
                     (scene:scene-cursor-hotspot-y scene))
                 ;; A GPU client's pointer image is a dma-buf, and the plane can
                 ;; sample one directly -- no copy, no plane buffer.
                 (if (and (typep buffer 'render:dmabuf-buffer)
                          (render:buffer-drawable-p buffer))
                     (values :dmabuf buffer
                             (render:buffer-pixel-width buffer)
                             (render:buffer-pixel-height buffer)
                             (max 1 (or (srv:surface-buffer-scale surface) 1))
                             (scene:scene-cursor-hotspot-x scene)
                             (scene:scene-cursor-hotspot-y scene))
                     (values nil)))))
      ((headless:compositor-cursor-visible-p compositor)
       (let ((cursor (scene:scene-cursor scene)))
         ;; The layout box is what the pointer appears as; the picture's own pixels are
         ;; what the plane has to read.  They differ on a fractional output with a themed
         ;; cursor -- a 24-pixel picture in a 16-pixel box -- and handing the plane the
         ;; box for both would read the image with the wrong stride.
         (multiple-value-bind (source-width source-height)
             (scene:image-node-source-size cursor)
           (values :octets (scene:image-node-octets cursor)
                   (scene:node-width cursor) (scene:node-height cursor)
                   1 (scene:scene-cursor-image-hotspot-x scene)
                   (scene:scene-cursor-image-hotspot-y scene)
                   source-width source-height))))
      (t (values nil)))))

(defun vt-output-cursor-mover (output compositor)
  "The mover INSTALL-VT-FRAME-HOOKS gives COMPOSITOR: the closure, not its answer.

The compositor calls it before every frame and after every motion, and reads the
keyword: :PLANE when the cursor plane has the pointer (whether it moved it or hid
it), :SCENE when it does not and the frame must paint one."
  (lambda () (vt-output-sync-cursor output compositor)))

(defun vt-output-sync-cursor (output compositor)
  "Put the pointer on OUTPUT's cursor plane; :PLANE when the plane owns it.

:SCENE means the plane cannot draw this pointer -- the output is disabled, the card
lists no cursor plane, or the image is one VT-CURSOR-IMAGE refuses -- and the frame
that is about to be drawn has to paint one.  Hiding the pointer is a :PLANE answer:
the plane is showing nothing and the frame underneath is the frame already there.

A commit the kernel *refuses* is not an error a session can afford: the answer becomes
:SCENE, the frame paints the pointer instead, and the refusal is counted on the output
(VT-OUTPUT-CURSOR-ERRORS) rather than signalled into the frame path.  The plane is
hidden best-effort first, so a composited pointer is not painted on top of a stale one;
if even hiding fails, the next motion tries again."
  (handler-case (vt-output-cursor-plane-update output compositor)
    (drm:drm-error (condition)
      (incf (vt-output-cursor-errors output))
      ;; Said once, with the reason: the counter alone leaves "the pointer is never
      ;; on a plane" with no cause.  Once, because the failure repeats per frame.
      (when (= 1 (vt-output-cursor-errors output))
        (srv:log-message :warn
                         "vt: the cursor plane refused this pointer, painting it instead: ~A"
                         condition))
      (ignore-errors (let ((scanout (vt-output-scanout output)))
                       (when scanout
                         (drm:drm-scanout-hide-cursor scanout))))
      :scene)))

(defun vt-cursor-scratch (output width height)
  "A premultiplied ARGB8888 vector with room for a WIDTH x HEIGHT pointer.

Kept on the output and grown, never shrunk: a pointer is scaled into it when its image
is not the size it appears at, and that is a per-motion path, so a vector allocated per
call would cons per motion (docs/memory-and-rendering.md §11)."
  (let* ((needed (* 4 width height))
         (scratch (vt-output-cursor-scratch output)))
    (if (and scratch (>= (length scratch) needed))
        scratch
        (setf (vt-output-cursor-scratch output)
              (make-array needed :element-type '(unsigned-byte 8))))))

(defun vt-output-cursor-plane-update (output compositor)
  "The commits VT-OUTPUT-SYNC-CURSOR makes, able to signal a DRM-ERROR."
  (let ((scanout (vt-output-scanout output)))
    (cond
      ((null scanout)
       :scene)
      ((not (drm:drm-scanout-cursor-available-p scanout))
       :scene)
      (t
       (let ((scale (headless:compositor-scale compositor))
             (cursor (scene:scene-cursor (headless:compositor-scene compositor))))
         (multiple-value-bind (kind first second third fourth fifth sixth seventh
                               eighth)
             (vt-cursor-image compositor)
           (labels
               ((painted-once (line &rest arguments)
                  ;; A pointer the plane keeps is a decision, not a refusal, and a
                  ;; decision nobody can read is a counter nobody can act on.  Once per
                  ;; run: the reason repeats every motion.
                  (unless (vt-output-cursor-explained-p output)
                    (setf (vt-output-cursor-explained-p output) t)
                    (apply #'srv:log-message :info line arguments)))
                (place (box-width box-height buffer-scale hotspot-x hotspot-y upload)
                  ;; BOX-WIDTH x BOX-HEIGHT are the picture's layout box: the size the
                  ;; pointer must *appear* at is that box times the output scale.  The
                  ;; picture is the smallest whole buffer this plane takes that holds
                  ;; it, and UPLOAD fills it -- scaled when the image's own pixels
                  ;; differ from that size, direct when they do not.
                  (unless (drm:drm-cursor-buffer-fits-p scanout box-width box-height)
                    (return-from vt-output-cursor-plane-update :scene))
                  (multiple-value-bind (device-x device-y device-width device-height)
                      (drm:drm-cursor-plane-rect (scene:node-x cursor)
                                                 (scene:node-y cursor)
                                                 hotspot-x hotspot-y
                                                 box-width box-height
                                                 :scale scale
                                                 :buffer-scale buffer-scale)
                    (let ((picture (drm:drm-cursor-picture-size scanout
                                                                device-width device-height)))
                      ;; No picture means the pointer is larger than the plane's largest
                      ;; one: the scene draws it, and a plane nobody can see is worse
                      ;; than a painted pointer.
                      (unless (and picture
                                   (drm:drm-cursor-buffer-fits-p scanout picture picture))
                        (return-from vt-output-cursor-plane-update :scene))
                      (unless (and (drm:drm-scanout-ensure-cursor-picture scanout picture picture)
                                   (funcall upload device-width device-height))
                        (return-from vt-output-cursor-plane-update :scene))
                      (if (drm:drm-scanout-commit-cursor scanout device-x device-y)
                          :plane
                          :scene)))))
             (case kind
               (:buffer
                ;; first = pointer, second = stride, third/fourth = width/height,
                ;; fifth = the client's buffer scale, sixth/seventh = the hotspot.
                (place third fourth fifth sixth seventh
                       (lambda (device-width device-height)
                         (if (and (= device-width third) (= device-height fourth))
                             ;; The common case, unchanged: the image is the size it
                             ;; appears at, so its rows go straight into the picture.
                             (drm:drm-scanout-upload-cursor-rows
                              scanout first second third fourth)
                             (let ((scratch (vt-cursor-scratch output
                                                               device-width device-height)))
                               (pix:scale-premultiplied-bitmap-rows
                                first second third fourth
                                scratch device-width device-height)
                               (drm:drm-scanout-upload-cursor
                                scanout scratch device-width device-height))))))
               (:octets
                ;; first = octets, second/third = the layout box, fourth = scale,
                ;; fifth/sixth = the image's hotspot (the middle of a resize arrow),
                ;; seventh/eighth = the picture's own pixel size.  A themed picture on a
                ;; fractional output has more pixels than its box, so the two sizes are
                ;; not the same and the copy is direct only when they are.
                (place second third fourth fifth sixth
                       (lambda (device-width device-height)
                         (if (and (= device-width seventh) (= device-height eighth))
                             (drm:drm-scanout-upload-cursor scanout first seventh eighth)
                             (let ((scratch (vt-cursor-scratch output
                                                               device-width device-height)))
                               (pix:scale-premultiplied-bitmap
                                first seventh eighth scratch device-width device-height)
                               (drm:drm-scanout-upload-cursor
                                scanout scratch device-width device-height))))))
               (:dmabuf
                ;; first = the client's buffer, second/third = its pixel size,
                ;; fourth = its buffer scale, fifth/sixth = the hotspot.  No upload:
                ;; the plane samples the client's memory.  What it cannot do is
                ;; *pad* that picture, so the size it appears at has to be one the
                ;; plane takes whole: at least 64x64 and no more than its own
                ;; capability.
                (let ((framebuffer (ensure-vt-cursor-framebuffer output first)))
                  (unless (and framebuffer
                               (drm:drm-cursor-buffer-fits-p scanout second third))
                    (return-from vt-output-cursor-plane-update :scene))
                  (multiple-value-bind (device-x device-y device-width device-height)
                      (drm:drm-cursor-plane-rect (scene:node-x cursor)
                                                 (scene:node-y cursor)
                                                 fifth sixth second third
                                                 :scale scale
                                                 :buffer-scale fourth)
                    (let ((max (or (drm:drm-scanout-cursor-picture-max scanout)
                                   drm:+cursor-picture-floor+)))
                      (unless (and (>= device-width drm:+cursor-picture-floor+)
                                   (>= device-height drm:+cursor-picture-floor+)
                                   (<= device-width max)
                                   (<= device-height max))
                        ;; A GPU image is not ours to scale -- pixman reads no dma-buf --
                        ;; and a size outside the plane's own rule is one this card has
                        ;; been measured to refuse, so the frame paints it and the run
                        ;; says why.  Not a refusal: nothing was asked.
                        ;;
                        ;; Inside those bounds the picture is the client's own size,
                        ;; which is why it is offered as-is rather than on the ladder of
                        ;; 64/128/256 that pictures this code chooses are put on: the
                        ;; ladder exists because those sizes were measured to work, while
                        ;; this one is a size the client chose.  If the card refuses it
                        ;; the refusal is counted, and the pointer is painted from then
                        ;; on.
                        (painted-once
                         "vt: the pointer is ~Dx~D on screen and this plane takes ~Dx~D up to ~Dx~D, so it is painted: a GPU pointer image is not scaled here (D127)"
                         device-width device-height
                         drm:+cursor-picture-floor+ drm:+cursor-picture-floor+ max max)
                        (return-from vt-output-cursor-plane-update :scene)))
                    (drm:drm-scanout-commit-cursor-framebuffer
                     scanout framebuffer device-x device-y device-width device-height
                     second third))
                  :plane))
               (t
                (drm:drm-scanout-hide-cursor scanout)
                :plane)))))))))

;;; ---------------------------------------------------------------------------
;;; One line per frame, for a flicker that has to be read from the console
;;; ---------------------------------------------------------------------------
;;
;; A screen that flickers when the pointer moves cannot be diagnosed from a
;; photograph of it: the question is which frame, drawn into which buffer, with
;; what damage, arrived when.  So the VT backend can write one line per frame
;; (TINYWL_FRAME_LOG on the command line), and the line carries the four numbers
;; that separate the possible causes:
;;
;;   * SEQ and F are numbers, not pixels: they say whether frames are being
;;     prepared faster than they reach the card -- a skipped frame is a frame
;;     whose pixels are never shown, and a *stale* one is a frame whose pixels are.
;;   * BUF and FRONT say where the frame went.  The rule is that a frame is drawn
;;     where the display is not, so FRONT going 0->1 means the flip landed
;;     on the buffer that was drawn.  FRONT naming the buffer that was *just*
;;     drawn while the event's user-data is not the one this flip was stamped
;;     with is the other case: our bookkeeping is one flip ahead of the kernel,
;;     and then the next frame draws into the buffer the display is reading -- a
;;     tear, which is what a person sees as lines briefly lighter than their
;;     neighbours.
;;   * DMG, CHG and REQ separate three facts that look alike: what this frame has
;;     to paint (the merged damage), what changed on the screen (the compositor's
;;     change, recorded for the other buffer), and what this buffer owes because
;;     it was not painted last frame.  A REQ that is :FULL on every frame is a
;;     backend painting the screen instead of a region; a REQ that is empty while
;;     CHG is not is a buffer being trusted with pixels it does not have.
;;   * WAIT and GAP are milliseconds: how long the flip's completion took, and how
;;     long since the previous one.  A WAIT near zero on a 60 Hz mode is the kernel
;;     answering without a vblank -- no tear protection at all -- and a GAP far
;;     above the mode's frame time is a frame the loop could not keep up with.

(defun format-vt-frame-box (box)
  "BOX as a line's field: EMPTY, FULL, or X,Y,W,H."
  (cond ((null box) "empty")
        ((eq box :full) "full")
        (t (format nil "~D,~D,~D,~D" (first box) (second box)
                   (third box) (fourth box)))))

(defun format-vt-frame-line (&key frame sequence buffer front-before front-after
                                  damage change required client flip kernel-sequence
                                  user-data expected-user-data draw-ms wait-ms gap-ms
                                  elapsed damage-area damage-rectangles
                                  client-area client-rectangles cursor
                                  copy copy-area copy-rectangles direct gpu-ms)
  "One frame as one line, as a string; pure, so its shape is a test.

FRAME and SEQUENCE are the counts this backend keeps, BUFFER is the scanout buffer the
frame was drawn into, and FRONT-BEFORE and FRONT-AFTER are the scanout's front index on
either side of the flip.  DAMAGE, CHANGE, CLIENT and REQUIRED are boxes, :FULL, or NIL:
what this frame painted, what changed on the screen, what the clients reported, and what
this buffer owed for the frames it missed.  DAMAGE-AREA, DAMAGE-RECTANGLES, CLIENT-AREA
and CLIENT-RECTANGLES replace the damage box with pixel counts, and ELAPSED is the
frame's time in seconds.

FLIP is false for a frame that painted nothing and was not presented, and :LOST for a
frame that was drawn and never reached the screen because the card stopped being ours
between the two.  Lost is not false: a frame with nothing to show is not presented, and a
frame that was presented and then taken away was presented.  The distinction is the whole
of what a lost frame costs, and `flip=lost' is what a screen that vanished mid-frame
looks like in a log.

USER-DATA and EXPECTED-USER-DATA are the diagnostic pair: equal means the completion was
this flip's, and a smaller USER-DATA means the wait was satisfied by a flip that came
before it.  KERNEL-SEQUENCE is the device's own count, DRAW-MS and WAIT-MS the drawing
and flipping times, and GAP-MS the milliseconds since the previous flip.

CLIENT is what the clients said they painted, which is not CHANGE: CHANGE also holds what
the compositor inferred from a node moving or a buffer being swapped, and a client that
damages nothing is an empty CLIENT and a whole window of CHANGE if it swapped buffers.

COPY, COPY-AREA and COPY-RECTANGLES describe the part of the frame's work done as a copy
from the other scanout buffer rather than as a composite.  It is a separate field because
it is a separate claim: a frame that copied a whole window read no client's buffer at all,
and printing that as pixels would make a repair look like the flash it was meant to
prevent.

CURSOR is :PLANE when the pointer was left to the cursor plane rather than painted into
this frame: a screen whose pointer is composited and a screen whose pointer is not are two
different sets of pixel costs, and a run of `cursor=plane' frames with `px=empty' is what
a working hardware pointer looks like in a log.

DIRECT is true when the frame went straight to the plane from a client's buffer, and
GPU-MS is the card's own cost of the most recent completed measurement, which is one or
two frames behind this line and absent when the driver has no timer query."
  (concatenate
   'string
   ;; FRONT is NIL when the screen is showing a client's own buffer: the index is
   ;; this scanout's, and a direct frame is not one of its buffers.
   (format nil "vt-frame f=~D seq=~D buf=~D front=~@[~D~]->~@[~D~] dmg=~A chg=~A cli=~A req=~A"
           frame sequence buffer front-before front-after
           (format-vt-frame-box damage) (format-vt-frame-box change)
           (format-vt-frame-box client) (format-vt-frame-box required))
   ;; AREA is what matters for reading a flicker: bounds cannot tell one big repaint
   ;; from two small ones far apart, and whether the frame painted much more than the
   ;; client changed is the question a stutter or a flash asks.  CPY is the part of
   ;; that work the frame did as a copy from the other scanout buffer rather than a
   ;; composite: a frame that repairs a debt this way read no client buffer at all,
   ;; which is the difference between a repair and a flash.
   (concatenate
    'string
    (cond
      ((null damage) (format nil " t=~,1Fs px=empty" (or elapsed 0.0)))
      ((eql damage :full) (format nil " t=~,1Fs px=full" (or elapsed 0.0)))
      (t (format nil " t=~,1Fs px=~D/~D cli-px=~D/~D"
                 (or elapsed 0.0)
                 (or damage-area 0) (or damage-rectangles 0)
                 (or client-area 0) (or client-rectangles 0))))
    (if copy
        (format nil " cpy=~D/~D" (or copy-area 0) (or copy-rectangles 0))
        " cpy=empty"))
   (if (eq flip :lost)
       " flip=lost"
       (if (null flip)
           " flip=none"
           (format nil " flip=ud=~@[~D~]/~@[~D~] kseq=~@[~D~] draw=~,1Fms wait=~,1Fms ~
gap=~,1Fms"
                   user-data expected-user-data kernel-sequence
                   (or draw-ms 0.0) (or wait-ms 0.0) (or gap-ms -1.0))))
   ;; The card's own cost of the most recent *completed* measurement: one or two
   ;; frames behind this line, because a query waited for is a query that would change
   ;; what it measures.  Absent means no timer query on this driver, which is a
   ;; different statement from zero (and the startup line says which it is).
   (if gpu-ms (format nil " gpu=~,1Fms" gpu-ms) "")
   (if (eq cursor :plane)
       " cursor=plane"
       " cursor=frame")
   ;; Direct scanout is printed only when it happened: a run that never engaged has
   ;; no such field, and a run that did says so on exactly the frames it did.
   (if direct " direct=t" "")))

(defun write-vt-frame-line (stream line)
  "Write LINE and flush it: a log read while the compositor runs must be current."
  (write-line line stream)
  (finish-output stream)
  line)

(defun make-vt-frame-hooks (output &key frame-log state)
  "The hooks a compositor needs to render into OUTPUT: values PREPARER PRESENTER
REPAIRER.

FRAME-LOG, when given, is a stream this backend writes one line per frame to (see
FORMAT-VT-FRAME-LINE); it changes nothing else about the frame.  STATE, when given,
is the framework output whose last frame's tearing answer decides whether the flip
may be asynchronous.

This is CF's compositor seam (docs/framework.md §2): the preparer answers which target
this frame draws into and the least that buffer can be trusted to keep, the presenter is
told after the pixels are in it, so drawing and flipping stay in that order, and the
repairer is asked what of the debt the frame will not paint.

The preparer's second answer is not :FULL every time: each buffer keeps its own debt
(VT-BUFFER-REPAINT-REGION), the union of the changes of every frame after the one its
pixels were brought up to date with, and the compositor merges that with what changed
since its own last frame.  The presenter records the *compositor's* change -- not the
merged region -- because that is what the other buffer will owe when it comes round.  A
frame with nothing to show does not flip at all, since a flip costs a vblank's wait and
paints no pixels, and because the debt is accumulated rather than remembered for two
frames, such a frame also costs no buffer its history.

The repairer exists because the repair depends on a question the preparer cannot answer:
what will this frame paint?  The buffer the display is not reading holds exactly the frame
this one missed, so the debt is repaired by one copy out of it -- no client's buffer is
read at a moment that client did not choose, which is what re-compositing to repair the
debt would do -- but only the part the frame's own change does not already cover, or a
steady animation copies the box it then paints.  So the compositor calls the repairer
after it has the damage and before it draws.

When the copy is not certainly right (the first frame, after a disable, a skipped frame)
the answer is NIL and the debt is painted, which is slower and always correct."
  (when frame-log
    (setf (vt-output-frame-log output) frame-log))
  (values (lambda (compositor)
            (declare (ignore compositor))
            (let ((scanout (vt-output-scanout output)))
              (when scanout
                (let* ((buffer (drm:drm-scanout-next-buffer scanout))
                       (next-frame (1+ (vt-output-frame-sequence output)))
                       ;; Asked before this buffer's recorded frame moves: a buffer
                       ;; the card has never been given has to answer :full, and after
                       ;; the SETF it would look like one that has been drawn.
                       (required (vt-buffer-repaint-region output buffer)))
                  ;; The frame number is consumed before the draw and recorded on the
                  ;; buffer before the present, so the history and the next prepare
                  ;; agree about this buffer's age even when nothing is flipped.
                  (setf (vt-output-frame-sequence output) next-frame
                        (vt-output-current-frame output) next-frame
                        (vt-output-current-buffer output) buffer
                        (vt-output-current-required output)
                        (if (eq required :full) :full (render:region-bounds required))
                        ;; Kept as a region and not a box: the repairer subtracts what
                        ;; the frame will paint from it, which is a question about
                        ;; rectangles.
                        (vt-output-current-required-region output) required
                        (vt-output-current-copied output) nil)
                  (setf (gethash buffer (vt-output-buffer-frames output))
                        next-frame)
                  (values (vt-output-frame-target output buffer) required)))))
          (lambda (compositor target damage)
            (when (vt-output-enabled-p output)
              (let ((frame (vt-output-current-frame output))
                    (log (vt-output-frame-log output)))
                (when frame
                  (let* ((change (headless:compositor-frame-change compositor))
                         (change-box (if (eq change :full)
                                         :full
                                         (render:region-bounds change)))
                         (scanout (vt-output-scanout output))
                         (present-p (or ;; Entering direct scanout presents even a
                                        ;; frame with no damage: the screen is showing
                                        ;; our buffer and must be given the client's.
                                        (and (not (vt-output-direct-p output))
                                             (vt-direct-scanout-candidate
                                              output (headless:compositor-scene compositor)))
                                        (not (and (not (eq damage :full))
                                                  (render:region-empty-p damage)))
                                        (let ((copied (vt-output-current-copied output)))
                                          (and copied
                                               (not (render:region-empty-p copied))))))
                         (front-before (drm:drm-scanout-front scanout))
                         (direct-frame nil)
                         (event nil)
                         (wait-ms nil)
                         (gap-ms nil))
                    (record-vt-frame-damage
                     output frame
                     (if (eq change :full) nil change))
                    (when present-p
                      ;; A GPU frame is still in flight when the draw calls return;
                      ;; the CRTC reads the buffer, not the renderer, so wait for
                      ;; the memory before the flip.  A no-op for pixman.
                      (render:flush-target target)
                      (let ((started (ffi:monotonic-seconds)))
                        (multiple-value-bind (presented direct-p)
                            (vt-output-present-frame
                             output compositor
                             :tearing-p (and state
                                             (headless:output-frame-tearing-p state)))
                          (setf event presented
                                direct-frame direct-p
                                wait-ms (* 1000 (- (ffi:monotonic-seconds) started))))
                        ;; The gap is measured from the previous flip's *queue*, so
                        ;; it is the frame period and not the period plus a wait
                        ;; that the last frame's own wait already accounted for.
                        (when (vt-output-frame-log-last-flip output)
                          (setf gap-ms (* 1000 (- started
                                                  (vt-output-frame-log-last-flip output)))))
                        (setf (vt-output-frame-log-last-flip output) started)))
                    (when log
                      (let* ((start (or (vt-output-frame-log-start output)
                                        (setf (vt-output-frame-log-start output)
                                              (ffi:monotonic-seconds))))
                             (client-region (headless:compositor-client-damage-region
                                             compositor))
                             (copied (vt-output-current-copied output)))
                        (multiple-value-bind (damage-area damage-rectangles)
                            (if (or (eq damage :full) (null damage))
                                (values nil nil)
                                (render:region-area damage))
                          (multiple-value-bind (client-area client-rectangles)
                              (render:region-area client-region)
                            (multiple-value-bind (copy-area copy-rectangles)
                                (if copied
                                    (render:region-area copied)
                                    (values nil nil))
                            (write-vt-frame-line
                             log
                             (format-vt-frame-line
                              :elapsed (- (ffi:monotonic-seconds) start)
                              :damage-area damage-area
                              :damage-rectangles damage-rectangles
                              :client-area client-area
                              :client-rectangles client-rectangles
                              :copy (and copied (render:region-bounds copied))
                              :copy-area copy-area
                              :copy-rectangles copy-rectangles
                        :frame frame
                        :sequence (vt-output-frame-sequence output)
                        :buffer (position (vt-output-current-buffer output)
                                          (drm:drm-scanout-buffers scanout))
                        :front-before front-before
                        :front-after (drm:drm-scanout-front scanout)
                        :damage (if (eq damage :full)
                                    :full
                                    (render:region-bounds damage))
                        :change change-box
                        :client (headless:compositor-client-damage compositor)
                        :cursor (headless:compositor-cursor-plane-p compositor)
                        :direct direct-frame
                        :draw-ms (headless:compositor-draw-ms compositor)
                        ;; Only a frame that drew something has a measurement to
                        ;; report: a `px=empty' frame opens no query, and the number
                        ;; still in hand belongs to a frame several lines back.  A
                        ;; diagnostic that reads "the card took 0.1 ms to do nothing" is
                        ;; worse than no field at all.
                        :gpu-ms (and (or (eq damage :full)
                                         (not (render:region-empty-p damage)))
                                     (vt-output-gpu-ms output))
                        :required (vt-output-current-required output)
                        :flip (if (eq event :lost) :lost present-p)
                        :kernel-sequence (and (consp event) (getf event :sequence))
                        :user-data (and (consp event) (getf event :user-data))
                        :expected-user-data
                        (and (consp event)
                             (drm:drm-device-flips
                              (drm:drm-scanout-device scanout)))
                        :wait-ms wait-ms
                        :gap-ms gap-ms))))))))))))
          ;; The third hook: what of the debt this frame is not going to paint is copied
          ;; from the other scanout buffer, minus what it will paint.
          (lambda (compositor target damage)
            (declare (ignore compositor))
            (setf (vt-output-current-copied output) nil)
            (when (vt-output-enabled-p output)
              (let ((region (vt-frame-repair-region
                             output (vt-output-current-required-region output)
                             damage target)))
                (when region
                  (setf (vt-output-current-copied output)
                        (vt-output-copy-repair output
                                               (vt-output-current-buffer output)
                                               target
                                               (vt-output-current-frame output)
                                               region))))))))

(defparameter *dpms-setter* nil
  "The call that switches one screen's power, or NIL for the real one.

A function of (device crtc-id on-p), answering the value it wrote.  A test replaces it
to record what a blank asked for without a card; a session leaves it NIL and gets
DRM:DRM-SET-CRTC-ACTIVE, which is DPMS in atomic form.")

(defun vt-output-set-power (output on-p)
  "Switch OUTPUT's screen ON-P, or off with it; return true when the card did.

Only a screen this session still owns is switched: a VT switched away from, a pulled
cable and a card that fell back to the legacy path all answer NIL, and the blank frame is
then the whole blank.  A refusal from the card is logged and answered with NIL for the
same reason: an idle blank must not turn into an error a person has to read.

The commit names the CRTC's ACTIVE property and nothing else, so the mode, the
framebuffer and the plane stay programmed and waking costs one more commit.  Returns true
when the output's signal was changed."
  (let ((scanout (vt-output-scanout output)))
    (when (and scanout (vt-output-screen-p output) (drm:drm-scanout-atomic-p scanout))
      (handler-case
          (let* ((crtc-id (drm:drm-scanout-crtc-id scanout))
                 (value (funcall (or *dpms-setter* #'drm:drm-set-crtc-active)
                                 (drm:drm-scanout-device scanout)
                                 crtc-id
                                 on-p)))
            (when value
              (srv:log-message :info "vt: the screen is ~A (CRTC ~D ACTIVE ~D)"
                               (if on-p "on" "off") crtc-id value)
              t))
        (drm:drm-error (condition)
          (srv:log-message :warn
                           "vt: the card refused to switch the screen ~A: ~A"
                           (if on-p "on" "off") condition)
          nil)))))

(defun install-vt-frame-hooks (compositor output &key frame-log state)
  "Wire COMPOSITOR's frames to OUTPUT: which buffer, what to repair, when to flip.

FRAME-LOG, when given, is the stream the frame lines are written to.  STATE, when given,
is the framework output the hooks belong to, which is what a card driving several
connectors needs: each screen has its own buffers, its own debt and its own flip, and a
hook installed on the compositor would draw both screens out of one scanout.  Without
STATE the hooks go on the compositor, where a backend with one screen installs them.

One call rather than three SETFs, because the three hooks are one contract and only one
of the omissions is visible: a compositor given a preparer and a presenter but no
repairer still draws correct frames -- it paints the debt instead of copying it -- so it
is slower by exactly the copy, and nothing on screen says so.  The power hook is
installed beside them and per output for the same reason: a blank switches every
connector's signal off, not the first one's.  The output's adaptive-sync hook and its
vertical-retrace flag are installed here too, on the framework output this screen
belongs to.  Returns COMPOSITOR."
  (let* ((explicit-state state)
         (state (or state (headless:compositor-primary-output compositor)))
         (adaptive-hook (lambda (enabled)
                          (set-vt-output-adaptive-sync output enabled))))
    (when state
      (setf (headless:output-vertical-retrace-p state) t
            (headless:output-adaptive-sync-hook state) adaptive-hook)
      (when (headless:output-adaptive-sync-p state)
        (funcall adaptive-hook t)))
    ;; Explicit sync is offered once the session has a card that supports it and a
    ;; dma-buf path to attach the points to.  The device function lets a VT switch
    ;; reopen the card without replacing the global clients already bound.
    (syncobj:ensure-syncobj-global
     (headless:compositor-display compositor)
     (vt-output-device output)
     :device-function (lambda () (vt-output-device output)))
    (multiple-value-bind (preparer presenter repairer)
        (make-vt-frame-hooks output :frame-log frame-log :state state)
      (let ((power (lambda (compositor on-p)
                     (declare (ignore compositor))
                     (vt-output-set-power output on-p))))
        (if explicit-state
            (setf (headless:output-frame-preparer state) preparer
                  (headless:output-frame-presenter state) presenter
                  (headless:output-frame-repairer state) repairer
                  (headless:output-power-hook state) power)
            (setf (headless:compositor-frame-preparer compositor) preparer
                  (headless:compositor-frame-presenter compositor) presenter
                  (headless:compositor-frame-repairer compositor) repairer
                  ;; An idle blank can switch the connector's signal off, which is what
                  ;; makes it a blank of the screen rather than a black picture of pixels.
                  (headless:compositor-output-power compositor) power
                  ;; The fourth hook, and the one a frame does not need: it decides
                  ;; whether the pointer is a plane's business at all.  Installed here
                  ;; rather than at enable so that a VT switch (which destroys the
                  ;; scanout and makes another) does not have to remember it, and
                  ;; answered per call rather than per session.
                  (headless:compositor-cursor-mover compositor)
                  (vt-output-cursor-mover output compositor)))))
    compositor))
