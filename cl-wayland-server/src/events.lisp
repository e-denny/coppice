;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The server half of the generated event generic functions: sending events to
;;;; clients.
;;;;
;;;; On the client, an event generic function means "handle this message".  Here
;;;; it means "send it": the same generated function, in the opposite direction
;;;; (docs/protocol-layer.md §4.3).  A compositor writes
;;;;
;;;;   (wl-output.mode output 1 1024 768 60000)
;;;;
;;;; and SEND-EVENT does the rest: the schema supplies the opcode and the
;;;; argument encoding, and decides whether the bound resource's version is new
;;;; enough to be told at all.
;;;;
;;;; Every method below forwards to SEND-EVENT in schema order.  The protocol
;;;; rules those calls serve -- the order wl_output events must arrive in, which
;;;; events name an object the server allocated, how a configure's state array
;;;; is encoded -- are stated in the section headers.

(in-package #:wayland.server)

;;; ---------------------------------------------------------------------------
;;; The one send path
;;; ---------------------------------------------------------------------------

(defun send-event (resource opcode &rest arguments)
  "Send event OPCODE on RESOURCE, encoding ARGUMENTS in schema order.

RESOURCE is the bound resource the event goes out on, OPCODE the event's opcode
(usually one of the generated +WL-...-+ constants), and ARGUMENTS one value per
argument of that event, in the order the schema declares.  The message is
written into the client's output buffer and leaves with the next flush.

Returns T when the event was queued and NIL when it was skipped.  A resource
older than the event's :since is skipped, because a v1 wl_output must never
receive wl_output.name; the version check belongs here rather than in every
compositor call site.  A destroyed resource is skipped too, since the object can
be destroyed while an event about it is still being produced.

A value of the wrong type for its slot signals an error in this image and
nothing reaches the wire."
  (when (resource-destroyed-p resource)
    (return-from send-event nil))
  (let* ((interface (resource-interface resource))
         (event (event-at-opcode interface opcode)))
    (when (> (message-since event) (resource-version resource))
      (return-from send-event nil))
    (let* ((client (resource-client resource))
           (buffer (client-output client))
           (start (begin-message buffer (resource-id resource) (message-opcode event))))
      (loop for spec in (message-args event)
            for value in arguments
            do (encode-event-argument buffer spec value))
      (end-message buffer start))
    t))

(defun encode-event-argument (buffer spec value)
  "Write VALUE into BUFFER as the wire argument SPEC describes.

BUFFER is the client's output message buffer and SPEC an argument description
from the interface metadata.  VALUE is an integer for :INT and :UINT, a
rational or float for :FIXED, a string for :STRING, a resource for :OBJECT and
:NEW-ID, an octet vector for :ARRAY and a file descriptor for :FD.

The values come from the server, so the checks are the ones that catch the
server's own bugs: a wrong type signals an error in this image instead of
reaching the wire."
  (ecase (arg-type spec)
    (:int (put-int buffer value))
    (:uint (put-uint buffer value))
    (:fixed (put-fixed buffer value))
    (:string (put-string buffer value))
    (:object (put-object buffer (resource-id-of value)))
    (:new-id (put-new-id buffer (resource-id-of value)))
    (:array (put-array buffer value))
    (:fd (put-fd buffer value))))

;;; ---------------------------------------------------------------------------
;;; wl_display
;;; ---------------------------------------------------------------------------

(defmethod wl-display.error ((display display-resource) object-id code message)
  (send-event display +wl-display-error+ object-id code message))

(defmethod wl-display.delete-id ((display display-resource) id)
  (send-event display +wl-display-delete-id+ id))

;;; ---------------------------------------------------------------------------
;;; wl_registry
;;; ---------------------------------------------------------------------------

(defmethod wl-registry.global ((registry registry) name interface version)
  (send-event registry +wl-registry-global+ name interface version))

(defmethod wl-registry.global-remove ((registry registry) name)
  (send-event registry +wl-registry-global-remove+ name))

;;; ---------------------------------------------------------------------------
;;; wl_callback
;;; ---------------------------------------------------------------------------

(defmethod wl-callback.done ((callback callback) callback-data)
  (send-event callback +wl-callback-done+ callback-data))

;;; ---------------------------------------------------------------------------
;;; wl_shm, wl_shm_pool, wl_buffer
;;; ---------------------------------------------------------------------------

(defmethod wl-shm.format ((shm shm) format)
  (send-event shm +wl-shm-format+ format))

;; wl_shm and wl_shm_pool have error *enums* rather than events: a failure
;; travels in wl_display.error, carrying the interface's own error code (see the
;; rejections in SHM.LISP).

(defmethod wl-buffer.release ((buffer shm-buffer))
  (send-event buffer +wl-buffer-release+))

;;; ---------------------------------------------------------------------------
;;; wl_surface
;;; ---------------------------------------------------------------------------

(defmethod wl-surface.enter ((surface surface) output)
  (send-event surface +wl-surface-enter+ output))

(defmethod wl-surface.leave ((surface surface) output)
  (send-event surface +wl-surface-leave+ output))

;;; ---------------------------------------------------------------------------
;;; wl_output
;;;
;;; Send these in libwayland's order, which clients rely on
;;; (docs/protocol-layer.md §8): geometry, mode, scale, then name and
;;; description, with done strictly last.
;;; ---------------------------------------------------------------------------

(defmethod wl-output.geometry ((output output)
                               x y physical-width physical-height
                               subpixel make model transform)
  (send-event output +wl-output-geometry+
              x y physical-width physical-height subpixel make model transform))

(defmethod wl-output.mode ((output output) flags width height refresh)
  (send-event output +wl-output-mode+ flags width height refresh))

(defmethod wl-output.done ((output output))
  (send-event output +wl-output-done+))

(defmethod wl-output.scale ((output output) factor)
  (send-event output +wl-output-scale+ factor))

(defmethod wl-output.name ((output output) name)
  (send-event output +wl-output-name+ name))

(defmethod wl-output.description ((output output) description)
  (send-event output +wl-output-description+ description))

;;; ---------------------------------------------------------------------------
;;; xdg-shell
;;;
;;; A configure for xdg_surface, xdg_toplevel and xdg_popup, the toplevel close,
;;; and the wm_base ping.  xdg_toplevel.configure's state list travels as an
;;; :array of little-endian u32s, which SEND-CONFIGURE (XDG-SHELL.LISP) encodes.
;;; A toplevel with no states in it sends a zero-length array, which is still a
;;; configure; it is not the same thing as "no configure", so it must not be
;;; omitted.
;;; ---------------------------------------------------------------------------

(defmethod xdg-surface.configure ((shell xdg-surface) serial)
  (send-event shell +xdg-surface-configure+ serial))

(defmethod xdg-toplevel.configure ((toplevel xdg-toplevel) width height states)
  (send-event toplevel +xdg-toplevel-configure+ width height states))

(defmethod xdg-toplevel.close ((toplevel xdg-toplevel))
  (send-event toplevel +xdg-toplevel-close+))

(defmethod xdg-popup.configure ((popup xdg-popup) x y width height)
  (send-event popup +xdg-popup-configure+ x y width height))

(defmethod xdg-popup.popup-done ((popup xdg-popup))
  (send-event popup +xdg-popup-popup-done+))

(defmethod xdg-wm-base.ping ((wm-base xdg-wm-base) serial)
  (send-event wm-base +xdg-wm-base-ping+ serial))

;;; ---------------------------------------------------------------------------
;;; wl_seat, wl_pointer, wl_keyboard and wl_touch at version 5
;;;
;;; Everything here is an event that a *backend* causes by injecting input; the
;;; seat state machine (SEAT.LISP) decides who hears it.  SEND-EVENT drops an
;;; event whose :since is newer than the resource's version, so a v4 client is
;;; never sent wl_pointer.frame (since 5) even if an injector asks for it -- and
;;; that gate is why the seat can send frames to everyone and only the clients
;;; that asked for version 5 hear them.  It compares versions per event and not
;;; per enum value: wl_keyboard.key is since 1, so the version that introduced a
;;; key state such as `repeated` is not checked here.
;;;
;;; The frame event is not decoration: a client that batches a gesture until the
;;; frame (kitty's GLFW does, and GTK accumulates axis deltas the same way) will
;;; never apply a scroll without it, which is the bug that raised the seat to
;;; version 5 (D237).
;;; ---------------------------------------------------------------------------

(defmethod wl-seat.capabilities ((binding seat-resource) capabilities)
  (send-event binding +wl-seat-capabilities+ capabilities))

(defmethod wl-seat.name ((binding seat-resource) name)
  (send-event binding +wl-seat-name+ name))

(defmethod wl-pointer.enter ((pointer pointer) serial surface surface-x surface-y)
  (send-event pointer +wl-pointer-enter+ serial surface surface-x surface-y))

(defmethod wl-pointer.leave ((pointer pointer) serial surface)
  (send-event pointer +wl-pointer-leave+ serial surface))

(defmethod wl-pointer.motion ((pointer pointer) time surface-x surface-y)
  (send-event pointer +wl-pointer-motion+ time surface-x surface-y))

(defmethod wl-pointer.button ((pointer pointer) serial time button state)
  (send-event pointer +wl-pointer-button+ serial time button state))

(defmethod wl-pointer.axis ((pointer pointer) time axis value)
  (send-event pointer +wl-pointer-axis+ time axis value))

(defmethod wl-pointer.frame ((pointer pointer))
  (send-event pointer +wl-pointer-frame+))

(defmethod wl-pointer.axis-source ((pointer pointer) source)
  (send-event pointer +wl-pointer-axis-source+ source))

(defmethod wl-pointer.axis-stop ((pointer pointer) time axis)
  (send-event pointer +wl-pointer-axis-stop+ time axis))

(defmethod wl-pointer.axis-discrete ((pointer pointer) axis discrete)
  (send-event pointer +wl-pointer-axis-discrete+ axis discrete))

(defmethod wl-keyboard.keymap ((keyboard keyboard) format fd size)
  (send-event keyboard +wl-keyboard-keymap+ format fd size))

(defmethod wl-keyboard.enter ((keyboard keyboard) serial surface keys)
  (send-event keyboard +wl-keyboard-enter+ serial surface keys))

(defmethod wl-keyboard.leave ((keyboard keyboard) serial surface)
  (send-event keyboard +wl-keyboard-leave+ serial surface))

(defmethod wl-keyboard.key ((keyboard keyboard) serial time key state)
  (send-event keyboard +wl-keyboard-key+ serial time key state))

(defmethod wl-keyboard.modifiers ((keyboard keyboard) serial
                                  mods-depressed mods-latched mods-locked group)
  (send-event keyboard +wl-keyboard-modifiers+
              serial mods-depressed mods-latched mods-locked group))

(defmethod wl-keyboard.repeat-info ((keyboard keyboard) rate delay)
  (send-event keyboard +wl-keyboard-repeat-info+ rate delay))

(defmethod wl-touch.down ((touch touch) serial time surface id x y)
  (send-event touch +wl-touch-down+ serial time surface id x y))

(defmethod wl-touch.up ((touch touch) serial time id)
  (send-event touch +wl-touch-up+ serial time id))

(defmethod wl-touch.motion ((touch touch) time id x y)
  (send-event touch +wl-touch-motion+ time id x y))

(defmethod wl-touch.cancel ((touch touch))
  (send-event touch +wl-touch-cancel+))

;;; ---------------------------------------------------------------------------
;;; The data device
;;;
;;; Three of these events carry an object the *server* created: data_offer
;;; announces a fresh wl_data_offer under a new id, and both enter and selection
;;; name an offer the target never asked for by id.  Those ids come from the
;;; server's own id range, so the offer is a resource this side allocated and
;;; the client first learns of it from the event (docs/protocol-layer.md §3).
;;; ---------------------------------------------------------------------------

(defmethod wl-data-source.target ((source data-source) mime-type)
  (send-event source +wl-data-source-target+ mime-type))

(defmethod wl-data-source.send ((source data-source) mime-type fd)
  (send-event source +wl-data-source-send+ mime-type fd))

(defmethod wl-data-source.cancelled ((source data-source))
  (send-event source +wl-data-source-cancelled+))

(defmethod wl-data-source.dnd-drop-performed ((source data-source))
  (send-event source +wl-data-source-dnd-drop-performed+))

(defmethod wl-data-source.dnd-finished ((source data-source))
  (send-event source +wl-data-source-dnd-finished+))

(defmethod wl-data-source.action ((source data-source) action)
  (send-event source +wl-data-source-action+ action))

(defmethod wl-data-device.data-offer ((device data-device) id)
  (send-event device +wl-data-device-data-offer+ id))

(defmethod wl-data-device.enter ((device data-device) serial surface x y id)
  (send-event device +wl-data-device-enter+ serial surface x y id))

(defmethod wl-data-device.leave ((device data-device))
  (send-event device +wl-data-device-leave+))

(defmethod wl-data-device.motion ((device data-device) time x y)
  (send-event device +wl-data-device-motion+ time x y))

(defmethod wl-data-device.drop ((device data-device))
  (send-event device +wl-data-device-drop+))

(defmethod wl-data-device.selection ((device data-device) id)
  (send-event device +wl-data-device-selection+ id))

(defmethod wl-data-offer.offer ((offer data-offer) mime-type)
  (send-event offer +wl-data-offer-offer+ mime-type))

(defmethod wl-data-offer.source-actions ((offer data-offer) actions)
  (send-event offer +wl-data-offer-source-actions+ actions))

(defmethod wl-data-offer.action ((offer data-offer) action)
  (send-event offer +wl-data-offer-action+ action))

;;; ---------------------------------------------------------------------------
;;; Primary selection, and data-control
;;;
;;; The events are the data device's shape with different names: an offer is
;;; introduced before it is described, and a selection event names it or carries
;;; null.  Data-control's device hears both selections; the primary selection's
;;; own device hears only the one it is entitled to.
;;; ---------------------------------------------------------------------------

(defmethod zwp-primary-selection-device-v1.data-offer
    ((device primary-selection-device) id)
  (send-event device +zwp-primary-selection-device-v1-data-offer+ id))

(defmethod zwp-primary-selection-device-v1.selection
    ((device primary-selection-device) id)
  (send-event device +zwp-primary-selection-device-v1-selection+ id))

(defmethod zwp-primary-selection-offer-v1.offer
    ((offer primary-selection-offer) mime-type)
  (send-event offer +zwp-primary-selection-offer-v1-offer+ mime-type))

(defmethod zwp-primary-selection-source-v1.send
    ((source primary-selection-source) mime-type fd)
  (send-event source +zwp-primary-selection-source-v1-send+ mime-type fd))

(defmethod zwp-primary-selection-source-v1.cancelled
    ((source primary-selection-source))
  (send-event source +zwp-primary-selection-source-v1-cancelled+))

(defmethod ext-data-control-device-v1.data-offer
    ((device ext-data-control-device) id)
  (send-event device +ext-data-control-device-v1-data-offer+ id))

(defmethod ext-data-control-device-v1.selection
    ((device ext-data-control-device) id)
  (send-event device +ext-data-control-device-v1-selection+ id))

(defmethod ext-data-control-device-v1.finished
    ((device ext-data-control-device))
  (send-event device +ext-data-control-device-v1-finished+))

(defmethod ext-data-control-device-v1.primary-selection
    ((device ext-data-control-device) id)
  (send-event device +ext-data-control-device-v1-primary-selection+ id))

(defmethod ext-data-control-offer-v1.offer
    ((offer ext-data-control-offer) mime-type)
  (send-event offer +ext-data-control-offer-v1-offer+ mime-type))

(defmethod ext-data-control-source-v1.send
    ((source ext-data-control-source) mime-type fd)
  (send-event source +ext-data-control-source-v1-send+ mime-type fd))

(defmethod ext-data-control-source-v1.cancelled
    ((source ext-data-control-source))
  (send-event source +ext-data-control-source-v1-cancelled+))

;;; ---------------------------------------------------------------------------
;;; The layer shell
;;; ---------------------------------------------------------------------------

(defmethod zwlr-layer-surface-v1.configure
    ((layer-surface zwlr-layer-surface-v1) serial width height)
  (send-event layer-surface +zwlr-layer-surface-v1-configure+
              serial width height))

(defmethod zwlr-layer-surface-v1.closed ((layer-surface zwlr-layer-surface-v1))
  (send-event layer-surface +zwlr-layer-surface-v1-closed+))

;;; ---------------------------------------------------------------------------
;;; presentation-time
;;;
;;; One clock announcement at bind, then the three feedback outcomes.  presented
;;; and discarded are destructor events; the state machine destroys the resource
;;; after calling these methods.
;;; ---------------------------------------------------------------------------

(defmethod wp-presentation.clock-id ((presentation wp-presentation) clock-id)
  (send-event presentation +wp-presentation-clock-id+ clock-id))

(defmethod wp-presentation-feedback.sync-output
    ((feedback wp-presentation-feedback) output)
  (send-event feedback +wp-presentation-feedback-sync-output+ output))

(defmethod wp-presentation-feedback.presented
    ((feedback wp-presentation-feedback)
     tv-sec-hi tv-sec-lo tv-nsec refresh seq-hi seq-lo flags)
  (send-event feedback +wp-presentation-feedback-presented+
              tv-sec-hi tv-sec-lo tv-nsec refresh seq-hi seq-lo flags))

(defmethod wp-presentation-feedback.discarded ((feedback wp-presentation-feedback))
  (send-event feedback +wp-presentation-feedback-discarded+))


;;; ---------------------------------------------------------------------------
;;; xdg-output and fractional-scale
;;;
;;; xdg-output's logical properties and the one event a fractional-scale object
;;; ever sends.  Both are sent at creation, and again when the compositor says
;;; the output or its scale changed.
;;; ---------------------------------------------------------------------------

(defmethod zxdg-output-v1.logical-position ((xdg-output zxdg-output-v1) x y)
  (send-event xdg-output +zxdg-output-v1-logical-position+ x y))

(defmethod zxdg-output-v1.logical-size ((xdg-output zxdg-output-v1) width height)
  (send-event xdg-output +zxdg-output-v1-logical-size+ width height))

(defmethod zxdg-output-v1.done ((xdg-output zxdg-output-v1))
  (send-event xdg-output +zxdg-output-v1-done+))

(defmethod zxdg-output-v1.name ((xdg-output zxdg-output-v1) name)
  (send-event xdg-output +zxdg-output-v1-name+ name))

(defmethod zxdg-output-v1.description ((xdg-output zxdg-output-v1) description)
  (send-event xdg-output +zxdg-output-v1-description+ description))

(defmethod wp-fractional-scale-v1.preferred-scale ((object wp-fractional-scale-v1)
                                                   scale)
  (send-event object +wp-fractional-scale-v1-preferred-scale+ scale))


;;; ---------------------------------------------------------------------------
;;; wlr-screencopy
;;;
;;; One buffer event per supported type, then buffer_done at version 3, all on
;;; creation; then the one answer a frame gives, which is ready or failed.  The
;;; damage event exists only for copy_with_damage and travels before ready.
;;; ---------------------------------------------------------------------------

(defmethod zwlr-screencopy-frame-v1.buffer ((frame zwlr-screencopy-frame-v1)
                                            format width height stride)
  (send-event frame +zwlr-screencopy-frame-v1-buffer+ format width height stride))

(defmethod zwlr-screencopy-frame-v1.buffer-done ((frame zwlr-screencopy-frame-v1))
  (send-event frame +zwlr-screencopy-frame-v1-buffer-done+))

(defmethod zwlr-screencopy-frame-v1.flags ((frame zwlr-screencopy-frame-v1) flags)
  (send-event frame +zwlr-screencopy-frame-v1-flags+ flags))

(defmethod zwlr-screencopy-frame-v1.damage ((frame zwlr-screencopy-frame-v1)
                                            x y width height)
  (send-event frame +zwlr-screencopy-frame-v1-damage+ x y width height))

(defmethod zwlr-screencopy-frame-v1.ready ((frame zwlr-screencopy-frame-v1)
                                           tv-sec-hi tv-sec-lo tv-nsec)
  (send-event frame +zwlr-screencopy-frame-v1-ready+
              tv-sec-hi tv-sec-lo tv-nsec))

(defmethod zwlr-screencopy-frame-v1.failed ((frame zwlr-screencopy-frame-v1))
  (send-event frame +zwlr-screencopy-frame-v1-failed+))


;;; ---------------------------------------------------------------------------
;;; xdg-activation
;;;
;;; One event: the token string, which is the empty string when the request was
;;; not acceptable.  It is not a destructor; the client destroys the object.
;;; ---------------------------------------------------------------------------

(defmethod xdg-activation-token-v1.done ((token xdg-activation-token-v1) token-string)
  (send-event token +xdg-activation-token-v1-done+ token-string))


;;; ---------------------------------------------------------------------------
;;; wlr-foreign-toplevel-management
;;;
;;; The manager sends one toplevel event per window and finished when it stops;
;;; a handle sends its properties, one state array, one done per change, and
;;; closed when the window goes away.
;;; ---------------------------------------------------------------------------

(defmethod zwlr-foreign-toplevel-manager-v1.toplevel
    ((manager zwlr-foreign-toplevel-manager-v1) handle)
  (send-event manager +zwlr-foreign-toplevel-manager-v1-toplevel+ handle))

(defmethod zwlr-foreign-toplevel-manager-v1.finished
    ((manager zwlr-foreign-toplevel-manager-v1))
  (send-event manager +zwlr-foreign-toplevel-manager-v1-finished+))

(defmethod zwlr-foreign-toplevel-handle-v1.title
    ((handle zwlr-foreign-toplevel-handle-v1) title)
  (send-event handle +zwlr-foreign-toplevel-handle-v1-title+ title))

(defmethod zwlr-foreign-toplevel-handle-v1.app-id
    ((handle zwlr-foreign-toplevel-handle-v1) app-id)
  (send-event handle +zwlr-foreign-toplevel-handle-v1-app-id+ app-id))

(defmethod zwlr-foreign-toplevel-handle-v1.output-enter
    ((handle zwlr-foreign-toplevel-handle-v1) output)
  (send-event handle +zwlr-foreign-toplevel-handle-v1-output-enter+ output))

(defmethod zwlr-foreign-toplevel-handle-v1.output-leave
    ((handle zwlr-foreign-toplevel-handle-v1) output)
  (send-event handle +zwlr-foreign-toplevel-handle-v1-output-leave+ output))

(defmethod zwlr-foreign-toplevel-handle-v1.state
    ((handle zwlr-foreign-toplevel-handle-v1) state)
  (send-event handle +zwlr-foreign-toplevel-handle-v1-state+ state))

(defmethod zwlr-foreign-toplevel-handle-v1.done
    ((handle zwlr-foreign-toplevel-handle-v1))
  (send-event handle +zwlr-foreign-toplevel-handle-v1-done+))

(defmethod zwlr-foreign-toplevel-handle-v1.closed
    ((handle zwlr-foreign-toplevel-handle-v1))
  (send-event handle +zwlr-foreign-toplevel-handle-v1-closed+))

(defmethod zwlr-foreign-toplevel-handle-v1.parent
    ((handle zwlr-foreign-toplevel-handle-v1) parent)
  (send-event handle +zwlr-foreign-toplevel-handle-v1-parent+ parent))


;;; ---------------------------------------------------------------------------
;;; ext-session-lock
;;;
;;; A lock answers exactly one of locked or finished; a lock surface receives a
;;; configure carrying the size it must be and the serial its ack names.
;;; ---------------------------------------------------------------------------

(defmethod ext-session-lock-v1.locked ((lock ext-session-lock-v1))
  (send-event lock +ext-session-lock-v1-locked+))

(defmethod ext-session-lock-v1.finished ((lock ext-session-lock-v1))
  (send-event lock +ext-session-lock-v1-finished+))

(defmethod ext-session-lock-surface-v1.configure
    ((lock-surface ext-session-lock-surface-v1) serial width height)
  (send-event lock-surface +ext-session-lock-surface-v1-configure+
              serial width height))

;;; ---------------------------------------------------------------------------
;;; Colour management
;;;
;;; The manager's start-up capability events, the output and feedback change
;;; notifications, and the description events.  The protocol state machine in
;;; COLOR-MANAGEMENT.LISP calls these; SEND-EVENT owns the dispatch and version
;;; gating.
;;; ---------------------------------------------------------------------------

(defmethod wp-color-manager-v1.supported-intent
    ((manager wp-color-manager-v1) render-intent)
  (send-event manager +wp-color-manager-v1-supported-intent+ render-intent))

(defmethod wp-color-manager-v1.supported-feature
    ((manager wp-color-manager-v1) feature)
  (send-event manager +wp-color-manager-v1-supported-feature+ feature))

(defmethod wp-color-manager-v1.supported-tf-named
    ((manager wp-color-manager-v1) tf)
  (send-event manager +wp-color-manager-v1-supported-tf-named+ tf))

(defmethod wp-color-manager-v1.supported-primaries-named
    ((manager wp-color-manager-v1) primaries)
  (send-event manager +wp-color-manager-v1-supported-primaries-named+ primaries))

(defmethod wp-color-manager-v1.done ((manager wp-color-manager-v1))
  (send-event manager +wp-color-manager-v1-done+))

(defmethod wp-color-management-output-v1.image-description-changed
    ((object wp-color-management-output-v1))
  (send-event object +wp-color-management-output-v1-image-description-changed+))

(defmethod wp-color-management-surface-feedback-v1.preferred-changed
    ((object wp-color-management-surface-feedback-v1) identity)
  (send-event object +wp-color-management-surface-feedback-v1-preferred-changed+
              identity))

(defmethod wp-color-management-surface-feedback-v1.preferred-changed2
    ((object wp-color-management-surface-feedback-v1) identity-hi identity-lo)
  (send-event object +wp-color-management-surface-feedback-v1-preferred-changed2+
              identity-hi identity-lo))

(defmethod wp-image-description-v1.failed ((object wp-image-description-v1)
                                           cause message)
  (send-event object +wp-image-description-v1-failed+ cause message))

(defmethod wp-image-description-v1.ready ((object wp-image-description-v1)
                                          identity)
  (send-event object +wp-image-description-v1-ready+ identity))

(defmethod wp-image-description-v1.ready2 ((object wp-image-description-v1)
                                           identity-hi identity-lo)
  (send-event object +wp-image-description-v1-ready2+ identity-hi identity-lo))

(defmethod wp-image-description-info-v1.done ((object wp-image-description-info-v1))
  (send-event object +wp-image-description-info-v1-done+))

(defmethod wp-image-description-info-v1.primaries
    ((object wp-image-description-info-v1)
     r-x r-y g-x g-y b-x b-y w-x w-y)
  (send-event object +wp-image-description-info-v1-primaries+
              r-x r-y g-x g-y b-x b-y w-x w-y))

(defmethod wp-image-description-info-v1.primaries-named
    ((object wp-image-description-info-v1) primaries)
  (send-event object +wp-image-description-info-v1-primaries-named+ primaries))

(defmethod wp-image-description-info-v1.tf-power
    ((object wp-image-description-info-v1) eexp)
  (send-event object +wp-image-description-info-v1-tf-power+ eexp))

(defmethod wp-image-description-info-v1.tf-named
    ((object wp-image-description-info-v1) tf)
  (send-event object +wp-image-description-info-v1-tf-named+ tf))

(defmethod wp-image-description-info-v1.luminances
    ((object wp-image-description-info-v1) min-lum max-lum reference-lum)
  (send-event object +wp-image-description-info-v1-luminances+
              min-lum max-lum reference-lum))

(defmethod wp-image-description-info-v1.target-primaries
    ((object wp-image-description-info-v1)
     r-x r-y g-x g-y b-x b-y w-x w-y)
  (send-event object +wp-image-description-info-v1-target-primaries+
              r-x r-y g-x g-y b-x b-y w-x w-y))

(defmethod wp-image-description-info-v1.target-luminance
    ((object wp-image-description-info-v1) min-lum max-lum)
  (send-event object +wp-image-description-info-v1-target-luminance+
              min-lum max-lum))

(defmethod wp-image-description-info-v1.target-max-cll
    ((object wp-image-description-info-v1) max-cll)
  (send-event object +wp-image-description-info-v1-target-max-cll+ max-cll))

(defmethod wp-image-description-info-v1.target-max-fall
    ((object wp-image-description-info-v1) max-fall)
  (send-event object +wp-image-description-info-v1-target-max-fall+ max-fall))

;;; ---------------------------------------------------------------------------
;;; Pointer constraints and relative pointer
;;;
;;; The activation and deactivation events of a lock or confinement, and the
;;; relative motion a relative pointer receives.  POINTER-CONSTRAINTS.LISP and
;;; RELATIVE-POINTER.LISP call these; SEND-EVENT owns the dispatch and version
;;; gating.
;;; ---------------------------------------------------------------------------

(defmethod zwp-locked-pointer-v1.locked ((object zwp-locked-pointer-v1))
  (send-event object +zwp-locked-pointer-v1-locked+))

(defmethod zwp-locked-pointer-v1.unlocked ((object zwp-locked-pointer-v1))
  (send-event object +zwp-locked-pointer-v1-unlocked+))

(defmethod zwp-confined-pointer-v1.confined ((object zwp-confined-pointer-v1))
  (send-event object +zwp-confined-pointer-v1-confined+))

(defmethod zwp-confined-pointer-v1.unconfined ((object zwp-confined-pointer-v1))
  (send-event object +zwp-confined-pointer-v1-unconfined+))

(defmethod zwp-relative-pointer-v1.relative-motion
    ((object zwp-relative-pointer-v1) utime-hi utime-lo dx dy dx-unaccel dy-unaccel)
  (send-event object +zwp-relative-pointer-v1-relative-motion+
              utime-hi utime-lo dx dy dx-unaccel dy-unaccel))

;;; ---------------------------------------------------------------------------
;;; Pointer gestures
;;;
;;; The swipe, pinch and hold events.  POINTER-GESTURES.LISP calls these; SEND-EVENT
;;; owns the dispatch and version gating.
;;; ---------------------------------------------------------------------------

(defmethod zwp-pointer-gesture-swipe-v1.begin
    ((object zwp-pointer-gesture-swipe-v1) serial time surface fingers)
  (send-event object +zwp-pointer-gesture-swipe-v1-begin+
              serial time surface fingers))

(defmethod zwp-pointer-gesture-swipe-v1.update
    ((object zwp-pointer-gesture-swipe-v1) time dx dy)
  (send-event object +zwp-pointer-gesture-swipe-v1-update+ time dx dy))

(defmethod zwp-pointer-gesture-swipe-v1.end
    ((object zwp-pointer-gesture-swipe-v1) serial time cancelled)
  (send-event object +zwp-pointer-gesture-swipe-v1-end+ serial time cancelled))

(defmethod zwp-pointer-gesture-pinch-v1.begin
    ((object zwp-pointer-gesture-pinch-v1) serial time surface fingers)
  (send-event object +zwp-pointer-gesture-pinch-v1-begin+
              serial time surface fingers))

(defmethod zwp-pointer-gesture-pinch-v1.update
    ((object zwp-pointer-gesture-pinch-v1) time dx dy scale rotation)
  (send-event object +zwp-pointer-gesture-pinch-v1-update+
              time dx dy scale rotation))

(defmethod zwp-pointer-gesture-pinch-v1.end
    ((object zwp-pointer-gesture-pinch-v1) serial time cancelled)
  (send-event object +zwp-pointer-gesture-pinch-v1-end+ serial time cancelled))

(defmethod zwp-pointer-gesture-hold-v1.begin
    ((object zwp-pointer-gesture-hold-v1) serial time surface fingers)
  (send-event object +zwp-pointer-gesture-hold-v1-begin+
              serial time surface fingers))

(defmethod zwp-pointer-gesture-hold-v1.end
    ((object zwp-pointer-gesture-hold-v1) serial time cancelled)
  (send-event object +zwp-pointer-gesture-hold-v1-end+ serial time cancelled))

;;; ---------------------------------------------------------------------------
;;; Text input
;;;
;;; The enter, leave and text events zwp_text_input_v3 sends.  TEXT-INPUT.LISP
;;; calls these; SEND-EVENT owns the dispatch and version gating, so action,
;;; language and preedit_hint are skipped for a version-1 client.
;;; ---------------------------------------------------------------------------

(defmethod zwp-text-input-v3.enter ((object zwp-text-input-v3) surface)
  (send-event object +zwp-text-input-v3-enter+ surface))

(defmethod zwp-text-input-v3.leave ((object zwp-text-input-v3) surface)
  (send-event object +zwp-text-input-v3-leave+ surface))

(defmethod zwp-text-input-v3.preedit-string
    ((object zwp-text-input-v3) text cursor-begin cursor-end)
  (send-event object +zwp-text-input-v3-preedit-string+
              text cursor-begin cursor-end))

(defmethod zwp-text-input-v3.commit-string ((object zwp-text-input-v3) text)
  (send-event object +zwp-text-input-v3-commit-string+ text))

(defmethod zwp-text-input-v3.delete-surrounding-text
    ((object zwp-text-input-v3) before-length after-length)
  (send-event object +zwp-text-input-v3-delete-surrounding-text+
              before-length after-length))

(defmethod zwp-text-input-v3.done ((object zwp-text-input-v3) serial)
  (send-event object +zwp-text-input-v3-done+ serial))

(defmethod zwp-text-input-v3.action ((object zwp-text-input-v3) action serial)
  (send-event object +zwp-text-input-v3-action+ action serial))

(defmethod zwp-text-input-v3.language ((object zwp-text-input-v3) language)
  (send-event object +zwp-text-input-v3-language+ language))

(defmethod zwp-text-input-v3.preedit-hint
    ((object zwp-text-input-v3) start end hint)
  (send-event object +zwp-text-input-v3-preedit-hint+ start end hint))

;;; ---------------------------------------------------------------------------
;;; Input method
;;;
;;; The activate and deactivate events of zwp_input_method_v1 and the context
;;; events of zwp_input_method_context_v1.  INPUT-METHOD.LISP calls these.
;;; ---------------------------------------------------------------------------

(defmethod zwp-input-method-v1.activate ((object zwp-input-method-v1) id)
  (send-event object +zwp-input-method-v1-activate+ id))

(defmethod zwp-input-method-v1.deactivate
    ((object zwp-input-method-v1) context)
  (send-event object +zwp-input-method-v1-deactivate+ context))

(defmethod zwp-input-method-context-v1.surrounding-text
    ((object zwp-input-method-context-v1) text cursor anchor)
  (send-event object +zwp-input-method-context-v1-surrounding-text+
              text cursor anchor))

(defmethod zwp-input-method-context-v1.reset
    ((object zwp-input-method-context-v1))
  (send-event object +zwp-input-method-context-v1-reset+))

(defmethod zwp-input-method-context-v1.content-type
    ((object zwp-input-method-context-v1) hint purpose)
  (send-event object +zwp-input-method-context-v1-content-type+ hint purpose))

(defmethod zwp-input-method-context-v1.invoke-action
    ((object zwp-input-method-context-v1) button index)
  (send-event object +zwp-input-method-context-v1-invoke-action+ button index))

(defmethod zwp-input-method-context-v1.commit-state
    ((object zwp-input-method-context-v1) serial)
  (send-event object +zwp-input-method-context-v1-commit-state+ serial))

(defmethod zwp-input-method-context-v1.preferred-language
    ((object zwp-input-method-context-v1) language)
  (send-event object +zwp-input-method-context-v1-preferred-language+ language))


;;; ---------------------------------------------------------------------------
;;; Tablets
;;;
;;; The tablet-v2 events.  TABLET.LISP calls these; SEND-EVENT owns the dispatch
;;; and version gating, so bustype and dial are skipped for a version-1 client.
;;; ---------------------------------------------------------------------------

(defmethod zwp-tablet-seat-v2.tablet-added ((object zwp-tablet-seat-v2) id)
  (send-event object +zwp-tablet-seat-v2-tablet-added+ id))

(defmethod zwp-tablet-seat-v2.tool-added ((object zwp-tablet-seat-v2) id)
  (send-event object +zwp-tablet-seat-v2-tool-added+ id))

(defmethod zwp-tablet-seat-v2.pad-added ((object zwp-tablet-seat-v2) id)
  (send-event object +zwp-tablet-seat-v2-pad-added+ id))

(defmethod zwp-tablet-v2.name ((object zwp-tablet-v2) name)
  (send-event object +zwp-tablet-v2-name+ name))

(defmethod zwp-tablet-v2.id ((object zwp-tablet-v2) vid pid)
  (send-event object +zwp-tablet-v2-id+ vid pid))

(defmethod zwp-tablet-v2.path ((object zwp-tablet-v2) path)
  (send-event object +zwp-tablet-v2-path+ path))

(defmethod zwp-tablet-v2.done ((object zwp-tablet-v2))
  (send-event object +zwp-tablet-v2-done+))

(defmethod zwp-tablet-v2.removed ((object zwp-tablet-v2))
  (send-event object +zwp-tablet-v2-removed+))

(defmethod zwp-tablet-v2.bustype ((object zwp-tablet-v2) bustype)
  (send-event object +zwp-tablet-v2-bustype+ bustype))

(defmethod zwp-tablet-tool-v2.type ((object zwp-tablet-tool-v2) tool-type)
  (send-event object +zwp-tablet-tool-v2-type+ tool-type))

(defmethod zwp-tablet-tool-v2.hardware-serial
    ((object zwp-tablet-tool-v2) hi lo)
  (send-event object +zwp-tablet-tool-v2-hardware-serial+ hi lo))

(defmethod zwp-tablet-tool-v2.hardware-id-wacom
    ((object zwp-tablet-tool-v2) hi lo)
  (send-event object +zwp-tablet-tool-v2-hardware-id-wacom+ hi lo))

(defmethod zwp-tablet-tool-v2.capability ((object zwp-tablet-tool-v2) capability)
  (send-event object +zwp-tablet-tool-v2-capability+ capability))

(defmethod zwp-tablet-tool-v2.done ((object zwp-tablet-tool-v2))
  (send-event object +zwp-tablet-tool-v2-done+))

(defmethod zwp-tablet-tool-v2.removed ((object zwp-tablet-tool-v2))
  (send-event object +zwp-tablet-tool-v2-removed+))

(defmethod zwp-tablet-tool-v2.proximity-in
    ((object zwp-tablet-tool-v2) serial tablet surface)
  (send-event object +zwp-tablet-tool-v2-proximity-in+ serial tablet surface))

(defmethod zwp-tablet-tool-v2.proximity-out ((object zwp-tablet-tool-v2))
  (send-event object +zwp-tablet-tool-v2-proximity-out+))

(defmethod zwp-tablet-tool-v2.down ((object zwp-tablet-tool-v2) serial)
  (send-event object +zwp-tablet-tool-v2-down+ serial))

(defmethod zwp-tablet-tool-v2.up ((object zwp-tablet-tool-v2))
  (send-event object +zwp-tablet-tool-v2-up+))

(defmethod zwp-tablet-tool-v2.motion ((object zwp-tablet-tool-v2) x y)
  (send-event object +zwp-tablet-tool-v2-motion+ x y))

(defmethod zwp-tablet-tool-v2.pressure ((object zwp-tablet-tool-v2) pressure)
  (send-event object +zwp-tablet-tool-v2-pressure+ pressure))

(defmethod zwp-tablet-tool-v2.distance ((object zwp-tablet-tool-v2) distance)
  (send-event object +zwp-tablet-tool-v2-distance+ distance))

(defmethod zwp-tablet-tool-v2.tilt ((object zwp-tablet-tool-v2) x y)
  (send-event object +zwp-tablet-tool-v2-tilt+ x y))

(defmethod zwp-tablet-tool-v2.rotation ((object zwp-tablet-tool-v2) degrees)
  (send-event object +zwp-tablet-tool-v2-rotation+ degrees))

(defmethod zwp-tablet-tool-v2.slider ((object zwp-tablet-tool-v2) position)
  (send-event object +zwp-tablet-tool-v2-slider+ position))

(defmethod zwp-tablet-tool-v2.wheel ((object zwp-tablet-tool-v2) degrees clicks)
  (send-event object +zwp-tablet-tool-v2-wheel+ degrees clicks))

(defmethod zwp-tablet-tool-v2.button
    ((object zwp-tablet-tool-v2) serial button state)
  (send-event object +zwp-tablet-tool-v2-button+ serial button state))

(defmethod zwp-tablet-tool-v2.frame ((object zwp-tablet-tool-v2) time)
  (send-event object +zwp-tablet-tool-v2-frame+ time))

(defmethod zwp-tablet-pad-v2.group ((object zwp-tablet-pad-v2) pad-group)
  (send-event object +zwp-tablet-pad-v2-group+ pad-group))

(defmethod zwp-tablet-pad-v2.path ((object zwp-tablet-pad-v2) path)
  (send-event object +zwp-tablet-pad-v2-path+ path))

(defmethod zwp-tablet-pad-v2.buttons ((object zwp-tablet-pad-v2) buttons)
  (send-event object +zwp-tablet-pad-v2-buttons+ buttons))

(defmethod zwp-tablet-pad-v2.done ((object zwp-tablet-pad-v2))
  (send-event object +zwp-tablet-pad-v2-done+))

(defmethod zwp-tablet-pad-v2.button
    ((object zwp-tablet-pad-v2) time button state)
  (send-event object +zwp-tablet-pad-v2-button+ time button state))

(defmethod zwp-tablet-pad-v2.enter
    ((object zwp-tablet-pad-v2) serial tablet surface)
  (send-event object +zwp-tablet-pad-v2-enter+ serial tablet surface))

(defmethod zwp-tablet-pad-v2.leave
    ((object zwp-tablet-pad-v2) serial surface)
  (send-event object +zwp-tablet-pad-v2-leave+ serial surface))

(defmethod zwp-tablet-pad-v2.removed ((object zwp-tablet-pad-v2))
  (send-event object +zwp-tablet-pad-v2-removed+))

(defmethod zwp-tablet-pad-group-v2.buttons ((object zwp-tablet-pad-group-v2) buttons)
  (send-event object +zwp-tablet-pad-group-v2-buttons+ buttons))

(defmethod zwp-tablet-pad-group-v2.ring ((object zwp-tablet-pad-group-v2) ring)
  (send-event object +zwp-tablet-pad-group-v2-ring+ ring))

(defmethod zwp-tablet-pad-group-v2.strip ((object zwp-tablet-pad-group-v2) strip)
  (send-event object +zwp-tablet-pad-group-v2-strip+ strip))

(defmethod zwp-tablet-pad-group-v2.modes ((object zwp-tablet-pad-group-v2) modes)
  (send-event object +zwp-tablet-pad-group-v2-modes+ modes))

(defmethod zwp-tablet-pad-group-v2.done ((object zwp-tablet-pad-group-v2))
  (send-event object +zwp-tablet-pad-group-v2-done+))

(defmethod zwp-tablet-pad-group-v2.mode-switch
    ((object zwp-tablet-pad-group-v2) time serial mode)
  (send-event object +zwp-tablet-pad-group-v2-mode-switch+ time serial mode))

(defmethod zwp-tablet-pad-group-v2.dial ((object zwp-tablet-pad-group-v2) dial)
  (send-event object +zwp-tablet-pad-group-v2-dial+ dial))

(defmethod zwp-tablet-pad-ring-v2.source ((object zwp-tablet-pad-ring-v2) source)
  (send-event object +zwp-tablet-pad-ring-v2-source+ source))

(defmethod zwp-tablet-pad-ring-v2.angle ((object zwp-tablet-pad-ring-v2) degrees)
  (send-event object +zwp-tablet-pad-ring-v2-angle+ degrees))

(defmethod zwp-tablet-pad-ring-v2.stop ((object zwp-tablet-pad-ring-v2))
  (send-event object +zwp-tablet-pad-ring-v2-stop+))

(defmethod zwp-tablet-pad-ring-v2.frame ((object zwp-tablet-pad-ring-v2) time)
  (send-event object +zwp-tablet-pad-ring-v2-frame+ time))

(defmethod zwp-tablet-pad-strip-v2.source ((object zwp-tablet-pad-strip-v2) source)
  (send-event object +zwp-tablet-pad-strip-v2-source+ source))

(defmethod zwp-tablet-pad-strip-v2.position
    ((object zwp-tablet-pad-strip-v2) position)
  (send-event object +zwp-tablet-pad-strip-v2-position+ position))

(defmethod zwp-tablet-pad-strip-v2.stop ((object zwp-tablet-pad-strip-v2))
  (send-event object +zwp-tablet-pad-strip-v2-stop+))

(defmethod zwp-tablet-pad-strip-v2.frame ((object zwp-tablet-pad-strip-v2) time)
  (send-event object +zwp-tablet-pad-strip-v2-frame+ time))

(defmethod zwp-tablet-pad-dial-v2.delta ((object zwp-tablet-pad-dial-v2) value120)
  (send-event object +zwp-tablet-pad-dial-v2-delta+ value120))

(defmethod zwp-tablet-pad-dial-v2.frame ((object zwp-tablet-pad-dial-v2) time)
  (send-event object +zwp-tablet-pad-dial-v2-frame+ time))
