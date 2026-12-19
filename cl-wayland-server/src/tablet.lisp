;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; tablet-v2 on the server side: zwp_tablet_manager_v2, zwp_tablet_seat_v2,
;;;; zwp_tablet_v2, zwp_tablet_tool_v2, zwp_tablet_pad_v2 and the pad's group,
;;;; ring, strip and dial objects.
;;;;
;;;; A graphics tablet is not a pointer with a different shape: the protocol has
;;;; separate objects for the physical tablet, the tool in the user's hand, and a
;;;; pad with groups of buttons, rings, strips and dials.  Tools deliver
;;;; proximity, motion, pressure, distance, tilt, rotation, slider, wheel, tip
;;;; and button events; a client learns about devices on a seat through a
;;;; zwp_tablet_seat_v2 object, and every object below it is one client's view of
;;;; state the compositor owns.
;;;;
;;;; The file keeps two layers apart.  TABLET-DEVICE, TABLET-TOOL-DEVICE and
;;;; TABLET-PAD-DEVICE are the compositor's physical device records on a seat;
;;;; the ZWP-* classes are per-client resources materialised from those records,
;;;; including for clients that bind after a device appeared.  The state machine
;;;; owns argument and role validation, object lifetimes, and event framing; the
;;;; framework decides which surface is under a tool and injects the input.
;;;;
;;;; Focus rules follow the protocol.  A tool receives axis events only while it
;;;; has a proximity surface, and a pad receives button and axis events only
;;;; while it has a focus surface.  Both are tracked per client resource so an
;;;; unfocused client never hears another client's input, and surface destruction
;;;; breaks the references before the surface id is gone.

(in-package #:wayland.server)

(defconstant +tablet-version+ 2
  "The newest tablet-v2 version implemented.

Version 2 added zwp_tablet_v2.bustype, zwp_tablet_pad_group_v2.dial and
zwp_tablet_pad_dial_v2; every request and event of version 2 is implemented,
and SEND-EVENT skips the version-2 events for a version-1 client.")

;;; ---------------------------------------------------------------------------
;;; Protocol values
;;; ---------------------------------------------------------------------------

(defun tablet-tool-type-value (tool-type)
  "The zwp_tablet_tool_v2.type value for TOOL-TYPE, a keyword or a number.

TOOL-TYPE names one of the protocol's tool kinds (:PEN, :ERASER, :BRUSH,
:PENCIL, :AIRBRUSH, :FINGER, :MOUSE or :LENS).  A number is passed through so a
caller working from the schema can keep its own value."
  (if (integerp tool-type)
      tool-type
      (ecase tool-type
        (:pen +zwp-tablet-tool-v2-type-pen+)
        (:eraser +zwp-tablet-tool-v2-type-eraser+)
        (:brush +zwp-tablet-tool-v2-type-brush+)
        (:pencil +zwp-tablet-tool-v2-type-pencil+)
        (:airbrush +zwp-tablet-tool-v2-type-airbrush+)
        (:finger +zwp-tablet-tool-v2-type-finger+)
        (:mouse +zwp-tablet-tool-v2-type-mouse+)
        (:lens +zwp-tablet-tool-v2-type-lens+))))

(defun tablet-tool-capability-value (capability)
  "The zwp_tablet_tool_v2.capability value for CAPABILITY, a keyword or a number."
  (if (integerp capability)
      capability
      (ecase capability
        (:tilt +zwp-tablet-tool-v2-capability-tilt+)
        (:pressure +zwp-tablet-tool-v2-capability-pressure+)
        (:distance +zwp-tablet-tool-v2-capability-distance+)
        (:rotation +zwp-tablet-tool-v2-capability-rotation+)
        (:slider +zwp-tablet-tool-v2-capability-slider+)
        (:wheel +zwp-tablet-tool-v2-capability-wheel+))))

(defun tablet-bustype-value (bustype)
  "The zwp_tablet_v2.bustype value for BUSTYPE, a keyword or a number.

NIL means the device has no known bus type and no bustype event is sent.  The
Linux input bus numbers for USB, Bluetooth, virtual, serial and I2C are the
protocol's enum values, so a number from libinput passes straight through."
  (cond
    ((null bustype) nil)
    ((integerp bustype) bustype)
    (t (ecase bustype
         (:usb +zwp-tablet-v2-bustype-usb+)
         (:bluetooth +zwp-tablet-v2-bustype-bluetooth+)
         (:virtual +zwp-tablet-v2-bustype-virtual+)
         (:serial +zwp-tablet-v2-bustype-serial+)
         (:i2c +zwp-tablet-v2-bustype-i2c+)))))

(defun tablet-pad-button-state-value (state)
  "The zwp_tablet_pad_v2.button_state value for STATE (:PRESSED or :RELEASED)."
  (ecase state
    (:released +zwp-tablet-pad-v2-button-state-released+)
    (:pressed +zwp-tablet-pad-v2-button-state-pressed+)))

(defun tablet-tool-button-state-value (state)
  "The zwp_tablet_tool_v2.button_state value for STATE (:PRESSED or :RELEASED)."
  (ecase state
    (:released +zwp-tablet-tool-v2-button-state-released+)
    (:pressed +zwp-tablet-tool-v2-button-state-pressed+)))

(defun tablet-pad-source-value (source)
  "The protocol ring or strip source value for SOURCE, or NIL for none."
  (case source
    (:finger +zwp-tablet-pad-ring-v2-source-finger+)
    ((nil) nil)
    (t (if (integerp source) source
           (error "unknown tablet pad axis source ~S" source)))))

;;; ---------------------------------------------------------------------------
;;; Normalising a pad's description
;;; ---------------------------------------------------------------------------

(defun tablet-group-buttons-list (buttons)
  "BUTTONS as a list of button indices.

A group description may spell its buttons as a list, a vector or an integer
count; the integer spelling is the sequence 0..N-1, which is what a test or a
device description with no explicit layout means."
  (cond
    ((null buttons) nil)
    ((integerp buttons) (loop for index below buttons collect index))
    (t (coerce buttons 'list))))

(defun normalize-tablet-pad-group (group default-modes)
  "One pad group description as a plist with every key present.

GROUP has any of :BUTTONS, :RINGS, :STRIPS, :DIALS, :MODES and :MODE.  Absent
counts are zero, MODES defaults to DEFAULT-MODES and MODE to 0.  Returns the
canonical plist the announcer reads."
  (let* ((buttons (tablet-group-buttons-list (getf group :buttons)))
         (rings (or (getf group :rings) 0))
         (strips (or (getf group :strips) 0))
         (dials (or (getf group :dials) 0))
         (modes (max 1 (or (getf group :modes) default-modes)))
         (mode (or (getf group :mode) 0)))
    (list :buttons buttons :rings rings :strips strips :dials dials
          :modes modes :mode mode)))

(defun normalize-tablet-pad-groups (groups)
  "GROUPS as a list of canonical group plists.

A pad always has at least one group, so NIL becomes one empty single-mode
group: a pad that announced no group would violate the protocol's own rule that
every pad has at least one."
  (if (null groups)
      (list (normalize-tablet-pad-group nil 1))
      (mapcar (lambda (group) (normalize-tablet-pad-group group 1)) groups)))

(defun tablet-pad-button-total (groups)
  "The number of buttons a pad has when its description did not say.

The protocol's pad.buttons event carries the total number of buttons on the pad.
Groups usually partition them, so the sum of the group lengths is the honest
answer when the caller gave only group descriptions."
  (reduce #'+ groups :key (lambda (group) (length (getf group :buttons)))
          :initial-value 0))

;;; ---------------------------------------------------------------------------
;;; Seat lists and per-client lookup
;;; ---------------------------------------------------------------------------

(defun live-tablet-seats (seat)
  "The live zwp_tablet_seat_v2 resources clients made on SEAT, oldest first.

Pruning here is what keeps a client that disconnected or destroyed its tablet
seat from making a later device announcement try to send on a dead object."
  (let ((live (remove-if #'resource-destroyed-p (seat-tablet-seats seat))))
    (setf (seat-tablet-seats seat) live)
    live))

(defun tablet-resource-for-client (device client)
  "The live zwp_tablet_v2 resource for DEVICE on CLIENT, or NIL."
  (find-if (lambda (resource)
             (and (not (resource-destroyed-p resource))
                  (eq client (resource-client resource))))
           (tablet-device-resources device)))

(defun tablet-tool-resources-for-client (tool client)
  "Every live zwp_tablet_tool_v2 resource for TOOL belonging to CLIENT."
  (remove-if-not (lambda (resource)
                   (and (not (resource-destroyed-p resource))
                        (eq client (resource-client resource))))
                 (tablet-tool-device-resources tool)))

(defun tablet-pad-resources-for-client (pad client)
  "Every live zwp_tablet_pad_v2 resource for PAD belonging to CLIENT."
  (remove-if-not (lambda (resource)
                   (and (not (resource-destroyed-p resource))
                        (eq client (resource-client resource))))
                 (tablet-pad-device-resources pad)))

(defun live-tablet-tool-resources (tool)
  "Every live zwp_tablet_tool_v2 resource for TOOL, across clients."
  (remove-if #'resource-destroyed-p (tablet-tool-device-resources tool)))

(defun live-tablet-pad-resources (pad)
  "Every live zwp_tablet_pad_v2 resource for PAD, across clients."
  (remove-if #'resource-destroyed-p (tablet-pad-device-resources pad)))

;;; ---------------------------------------------------------------------------
;;; The global and the manager
;;; ---------------------------------------------------------------------------

(defun add-tablet-manager-global
    (display &key (version +tablet-version+))
  "Register zwp_tablet_manager_v2 on DISPLAY and return the GLOBAL.

VERSION is the version advertised, two.  A client binds the manager and asks it
for a zwp_tablet_seat_v2 for one of its wl_seat objects; the manager itself
carries no state and no initial events."
  (add-global display
              :interface "zwp_tablet_manager_v2"
              :version version
              :resource-class 'zwp-tablet-manager-v2))

(defmethod zwp-tablet-manager-v2.destroy ((manager zwp-tablet-manager-v2))
  "Destroy MANAGER; the tablet seats and objects made from it stay alive."
  (destroy-resource manager))

(defmethod zwp-tablet-manager-v2.get-tablet-seat
    ((manager zwp-tablet-manager-v2) seat)
  "Create a zwp_tablet_seat_v2 for SEAT and return it.

SEAT must be a wl_seat from MANAGER's connection; anything else is
invalid_object on the manager.  The new tablet seat immediately announces the
tablets, tools and pads already present on the seat, so a client that binds
after a device appeared sees the same set as one that was already listening."
  (let ((client (resource-client manager)))
    (unless (and (typep seat 'seat-resource)
                 (eq client (resource-client seat)))
      (protocol-error client (resource-id manager) +error-invalid-object+
                      "get_tablet_seat needs a wl_seat from this connection"))
    (let* ((seat-state (seat-resource-seat seat))
           (tablet-seat (allocate-resource
                         client
                         (resolve-interface "zwp_tablet_seat_v2")
                         :version (resource-version manager)
                         :class 'zwp-tablet-seat-v2
                         :destroy-function #'destroy-tablet-seat)))
      (setf (tablet-seat-manager tablet-seat) manager
            (tablet-seat-wl-seat tablet-seat) seat
            (tablet-seat-core tablet-seat) seat-state)
      (setf (seat-tablet-seats seat-state)
            (append (seat-tablet-seats seat-state) (list tablet-seat)))
      (dolist (device (copy-list (seat-tablets seat-state)))
        (unless (tablet-device-removed-p device)
          (announce-tablet-to-seat device tablet-seat)))
      (dolist (tool (copy-list (seat-tablet-tools seat-state)))
        (unless (tablet-tool-device-removed-p tool)
          (announce-tablet-tool-to-seat tool tablet-seat)))
      (dolist (pad (copy-list (seat-tablet-pads seat-state)))
        (unless (tablet-pad-device-removed-p pad)
          (announce-tablet-pad-to-seat pad tablet-seat)))
      (log-message :debug "client ~D: tablet seat ~D for seat ~A"
                   (client-id client) (resource-id tablet-seat)
                   (seat-name seat-state))
      tablet-seat)))

(defmethod zwp-tablet-seat-v2.destroy ((tablet-seat zwp-tablet-seat-v2))
  "Destroy TABLET-SEAT; the tablet, tool and pad objects it announced survive."
  (destroy-resource tablet-seat))

(defun destroy-tablet-seat (tablet-seat)
  "TABLET-SEAT is gone: unlink it from its seat and manager.

The tablet, tool and pad objects created from it are unaffected, as the
protocol requires; their backlink to the destroyed seat is cleared so events
keep reaching them through the physical device records.  Returns NIL."
  (let ((seat-state (tablet-seat-core tablet-seat)))
    (when seat-state
      (setf (seat-tablet-seats seat-state)
            (remove tablet-seat (seat-tablet-seats seat-state) :test #'eq))
      (dolist (device (seat-tablets seat-state))
        (dolist (resource (copy-list (tablet-device-resources device)))
          (when (eq (zwp-tablet-v2-tablet-seat resource) tablet-seat)
            (setf (zwp-tablet-v2-tablet-seat resource) nil))))
      (dolist (tool (seat-tablet-tools seat-state))
        (dolist (resource (copy-list (tablet-tool-device-resources tool)))
          (when (eq (zwp-tablet-tool-v2-tablet-seat resource) tablet-seat)
            (setf (zwp-tablet-tool-v2-tablet-seat resource) nil))))
      (dolist (pad (seat-tablet-pads seat-state))
        (dolist (resource (copy-list (tablet-pad-device-resources pad)))
          (when (eq (zwp-tablet-pad-v2-tablet-seat resource) tablet-seat)
            (setf (zwp-tablet-pad-v2-tablet-seat resource) nil)))))
    (setf (tablet-seat-manager tablet-seat) nil
          (tablet-seat-wl-seat tablet-seat) nil
          (tablet-seat-core tablet-seat) nil))
  nil)

;;; ---------------------------------------------------------------------------
;;; Physical devices: adding, announcing and removing
;;; ---------------------------------------------------------------------------

(defun split-u64 (value)
  "VALUE as two u32s, high word first, for the protocol's hi/lo events."
  (list (ldb (byte 32 32) value) (ldb (byte 32 0) value)))

(defun announce-tablet-to-seat (device tablet-seat)
  "Create DEVICE's zwp_tablet_v2 on TABLET-SEAT and send its description.

Returns the new resource.  A description event is omitted when its value is
absent, which is how the protocol distinguishes a tablet with no name or no
vendor/product id from one with an empty name or id zero."
  (let* ((client (resource-client tablet-seat))
         (resource (make-resource
                    client
                    (allocate-server-id (client-objects client))
                    (resolve-interface "zwp_tablet_v2")
                    :version (resource-version tablet-seat)
                    :class 'zwp-tablet-v2
                    :destroy-function #'destroy-tablet-resource)))
    (setf (zwp-tablet-v2-tablet-seat resource) tablet-seat
          (zwp-tablet-v2-device resource) device)
    (setf (tablet-device-resources device)
          (append (tablet-device-resources device) (list resource)))
    (zwp-tablet-seat-v2.tablet-added tablet-seat resource)
    (let ((name (tablet-device-name device)))
      (when (plusp (length name))
        (zwp-tablet-v2.name resource name)))
    (let ((vid (tablet-device-vid device))
          (pid (tablet-device-pid device)))
      (when (and vid pid)
        (zwp-tablet-v2.id resource vid pid)))
    (dolist (path (tablet-device-paths device))
      (zwp-tablet-v2.path resource path))
    (let ((bustype (tablet-bustype-value (tablet-device-bustype device))))
      (when bustype
        (zwp-tablet-v2.bustype resource bustype)))
    (zwp-tablet-v2.done resource)
    resource))

(defun announce-tablet-tool-to-seat (tool tablet-seat)
  "Create TOOL's zwp_tablet_tool_v2 on TABLET-SEAT and send its description.

Returns the new resource.  The description burst is type, hardware serial,
Wacom hardware id, one capability event per capability, then done, in the
order the protocol's initialization sequence expects."
  (let* ((client (resource-client tablet-seat))
         (resource (make-resource
                    client
                    (allocate-server-id (client-objects client))
                    (resolve-interface "zwp_tablet_tool_v2")
                    :version (resource-version tablet-seat)
                    :class 'zwp-tablet-tool-v2
                    :destroy-function #'destroy-tablet-tool-resource)))
    (setf (zwp-tablet-tool-v2-tablet-seat resource) tablet-seat
          (zwp-tablet-tool-v2-device resource) tool)
    (setf (tablet-tool-device-resources tool)
          (append (tablet-tool-device-resources tool) (list resource)))
    (zwp-tablet-seat-v2.tool-added tablet-seat resource)
    (zwp-tablet-tool-v2.type resource
                             (tablet-tool-type-value
                              (tablet-tool-device-tool-type tool)))
    (let ((serial (tablet-tool-device-hardware-serial tool)))
      (when serial
        (destructuring-bind (hi lo) (split-u64 serial)
          (zwp-tablet-tool-v2.hardware-serial resource hi lo))))
    (let ((hardware-id (tablet-tool-device-hardware-id tool)))
      (when hardware-id
        (destructuring-bind (hi lo) (split-u64 hardware-id)
          (zwp-tablet-tool-v2.hardware-id-wacom resource hi lo))))
    (dolist (capability (tablet-tool-device-capabilities tool))
      (zwp-tablet-tool-v2.capability resource
                                     (tablet-tool-capability-value capability)))
    (zwp-tablet-tool-v2.done resource)
    resource))

(defun make-tablet-ring (group index)
  "Create a zwp_tablet_pad_ring_v2 number INDEX on GROUP and send its announcement."
  (let* ((client (resource-client group))
         (ring (make-resource client
                              (allocate-server-id (client-objects client))
                              (resolve-interface "zwp_tablet_pad_ring_v2")
                              :version (resource-version group)
                              :class 'zwp-tablet-pad-ring-v2
                              :destroy-function #'destroy-tablet-pad-ring-resource)))
    (setf (zwp-tablet-pad-ring-v2-group ring) group
          (zwp-tablet-pad-ring-v2-index ring) index)
    (setf (zwp-tablet-pad-group-v2-rings group)
          (append (zwp-tablet-pad-group-v2-rings group) (list ring)))
    (zwp-tablet-pad-group-v2.ring group ring)
    ring))

(defun make-tablet-strip (group index)
  "Create a zwp_tablet_pad_strip_v2 number INDEX on GROUP and send its announcement."
  (let* ((client (resource-client group))
         (strip (make-resource client
                               (allocate-server-id (client-objects client))
                               (resolve-interface "zwp_tablet_pad_strip_v2")
                               :version (resource-version group)
                               :class 'zwp-tablet-pad-strip-v2
                               :destroy-function #'destroy-tablet-pad-strip-resource)))
    (setf (zwp-tablet-pad-strip-v2-group strip) group
          (zwp-tablet-pad-strip-v2-index strip) index)
    (setf (zwp-tablet-pad-group-v2-strips group)
          (append (zwp-tablet-pad-group-v2-strips group) (list strip)))
    (zwp-tablet-pad-group-v2.strip group strip)
    strip))

(defun make-tablet-dial (group index)
  "Create a zwp_tablet_pad_dial_v2 number INDEX on GROUP and send its announcement."
  (let* ((client (resource-client group))
         (dial (make-resource client
                              (allocate-server-id (client-objects client))
                              (resolve-interface "zwp_tablet_pad_dial_v2")
                              :version (resource-version group)
                              :class 'zwp-tablet-pad-dial-v2
                              :destroy-function #'destroy-tablet-pad-dial-resource)))
    (setf (zwp-tablet-pad-dial-v2-group dial) group
          (zwp-tablet-pad-dial-v2-index dial) index)
    (setf (zwp-tablet-pad-group-v2-dials group)
          (append (zwp-tablet-pad-group-v2-dials group) (list dial)))
    (zwp-tablet-pad-group-v2.dial group dial)
    dial))

(defun announce-tablet-pad-to-seat (pad tablet-seat)
  "Create PAD's zwp_tablet_pad_v2 on TABLET-SEAT and send its description.

Returns the new resource.  Each group is announced (buttons array, its ring and
strip objects, dials when the client's version knows them, modes when more than
one, then group done) before the pad's own done, inside the pad_added sequence
the protocol defines."
  (let* ((client (resource-client tablet-seat))
         (version (resource-version tablet-seat))
         (resource (make-resource
                    client
                    (allocate-server-id (client-objects client))
                    (resolve-interface "zwp_tablet_pad_v2")
                    :version version
                    :class 'zwp-tablet-pad-v2
                    :destroy-function #'destroy-tablet-pad-resource)))
    (setf (zwp-tablet-pad-v2-tablet-seat resource) tablet-seat
          (zwp-tablet-pad-v2-device resource) pad)
    (setf (tablet-pad-device-resources pad)
          (append (tablet-pad-device-resources pad) (list resource)))
    (zwp-tablet-seat-v2.pad-added tablet-seat resource)
    (let ((path (tablet-pad-device-path pad)))
      (when (plusp (length path))
        (zwp-tablet-pad-v2.path resource path)))
    (let ((buttons (tablet-pad-device-buttons pad)))
      (when (plusp buttons)
        (zwp-tablet-pad-v2.buttons resource buttons)))
    (loop for spec in (tablet-pad-device-groups pad)
          for index from 0
          do (let ((group (make-resource
                           client
                           (allocate-server-id (client-objects client))
                           (resolve-interface "zwp_tablet_pad_group_v2")
                           :version version
                           :class 'zwp-tablet-pad-group-v2
                           :destroy-function #'destroy-tablet-pad-group-resource)))
               (setf (zwp-tablet-pad-group-v2-pad group) resource
                     (zwp-tablet-pad-group-v2-index group) index
                     (zwp-tablet-pad-group-v2-buttons group)
                     (copy-list (getf spec :buttons))
                     (zwp-tablet-pad-group-v2-modes group)
                     (getf spec :modes)
                     (zwp-tablet-pad-group-v2-mode group)
                     (getf spec :mode))
               (setf (zwp-tablet-pad-v2-groups resource)
                     (append (zwp-tablet-pad-v2-groups resource) (list group)))
               (zwp-tablet-pad-v2.group resource group)
               (zwp-tablet-pad-group-v2.buttons
                group (encode-u32-array (getf spec :buttons)))
               (loop for ring-index below (getf spec :rings)
                     do (make-tablet-ring group ring-index))
               (loop for strip-index below (getf spec :strips)
                     do (make-tablet-strip group strip-index))
               (when (>= version 2)
                 (loop for dial-index below (getf spec :dials)
                       do (make-tablet-dial group dial-index)))
               (let ((modes (getf spec :modes)))
                 (when (> modes 1)
                   (zwp-tablet-pad-group-v2.modes group modes)))
               (zwp-tablet-pad-group-v2.done group)))
    (zwp-tablet-pad-v2.done resource)
    resource))

(defun add-tablet-device
    (seat &key (name "") vid pid paths bustype)
  "Add a physical tablet to SEAT, announce it, and return its record.

NAME, VID, PID, PATHS and BUSTYPE are the static description; any of VID, PID
or BUSTYPE may be NIL, in which case that event is not sent.  Already-bound
tablet seats on SEAT hear the tablet_added sequence at once, and later tablet
seats receive it when they ask for a seat."
  (let ((device (make-instance 'tablet-device
                               :seat seat
                               :name (or name "")
                               :vid vid
                               :pid pid
                               :paths (copy-list paths)
                               :bustype bustype)))
    (setf (seat-tablets seat) (append (seat-tablets seat) (list device)))
    (dolist (tablet-seat (live-tablet-seats seat))
      (announce-tablet-to-seat device tablet-seat))
    (log-message :debug "seat ~A: tablet added~@[ (~A)~]"
                 (seat-name seat) (and (plusp (length (or name ""))) name))
    device))

(defun remove-tablet-device (device)
  "Remove DEVICE from its seat and send removed to its existing resources.

The per-client resources stay alive until their clients destroy them, as the
protocol says a removed tablet object must still be destroyed by its client.
Returns DEVICE."
  (unless (tablet-device-removed-p device)
    (setf (tablet-device-removed-p device) t)
    (let ((seat (tablet-device-seat device)))
      (when seat
        (setf (seat-tablets seat)
              (remove device (seat-tablets seat) :test #'eq))))
    (dolist (resource (copy-list (tablet-device-resources device)))
      (unless (resource-destroyed-p resource)
        (zwp-tablet-v2.removed resource))))
  device)

(defun add-tablet-tool-device
    (seat &key (name "") (tool-type :pen) hardware-serial hardware-id
            capabilities)
  "Add a physical tablet tool to SEAT, announce it, and return its record.

TOOL-TYPE is one of the protocol's tool kinds.  HARDWARE-SERIAL and HARDWARE-ID
are 64-bit values or NIL for a tool that does not report them, and CAPABILITIES
is a list of keywords from :TILT, :PRESSURE, :DISTANCE, :ROTATION, :SLIDER and
:WHEEL.  Existing tablet seats hear tool_added and the description burst at
once; later ones are told when they are created."
  (let ((tool (make-instance 'tablet-tool-device
                             :seat seat
                             :name (or name "")
                             :tool-type tool-type
                             :hardware-serial hardware-serial
                             :hardware-id hardware-id
                             :capabilities (copy-list capabilities))))
    (setf (seat-tablet-tools seat)
          (append (seat-tablet-tools seat) (list tool)))
    (dolist (tablet-seat (live-tablet-seats seat))
      (announce-tablet-tool-to-seat tool tablet-seat))
    (log-message :debug "seat ~A: tablet tool added (~(~A~))"
                 (seat-name seat) tool-type)
    tool))

(defun remove-tablet-tool-device (tool)
  "Remove TOOL from its seat, send proximity_out if needed, then removed.

A tool still in proximity when it goes away hears proximity_out before removed,
which is the order the protocol prescribes so a client's button state is not
left held.  Returns TOOL."
  (unless (tablet-tool-device-removed-p tool)
    (setf (tablet-tool-device-removed-p tool) t)
    (let ((seat (tablet-tool-device-seat tool)))
      (when seat
        (setf (seat-tablet-tools seat)
              (remove tool (seat-tablet-tools seat) :test #'eq))))
    (dolist (resource (copy-list (tablet-tool-device-resources tool)))
      (unless (resource-destroyed-p resource)
        (when (zwp-tablet-tool-v2-proximity-surface resource)
          (let ((surface (zwp-tablet-tool-v2-proximity-surface resource)))
            (setf (surface-tablet-tools surface)
                  (remove resource (surface-tablet-tools surface) :test #'eq)))
          (setf (zwp-tablet-tool-v2-proximity-surface resource) nil
                (zwp-tablet-tool-v2-proximity-tablet resource) nil
                (zwp-tablet-tool-v2-proximity-serial resource) nil)
          (zwp-tablet-tool-v2.proximity-out resource))
        (tablet-tool-cursor-surface-cleared resource)
        (setf (zwp-tablet-tool-v2-cursor-shape resource) nil)
        (zwp-tablet-tool-v2.removed resource))))
  tool)

(defun add-tablet-pad-device
    (seat &key path (buttons nil buttons-p) groups tablet)
  "Add a physical tablet PAD to SEAT, announce it, and return its record.

PATH is the device path or empty.  BUTTONS is the total button count; when
omitted it is the sum of the group button lists.  GROUPS is a list of group
plists (see NORMALIZE-TABLET-PAD-GROUP), defaulting to one empty single-mode
group.  TABLET is the physical tablet the pad is attached to, or NIL.  Existing
tablet seats hear pad_added and the pad description at once."
  (let* ((normalized (normalize-tablet-pad-groups groups))
         (pad (make-instance 'tablet-pad-device
                             :seat seat
                             :path (or path "")
                             :tablet tablet
                             :buttons (if buttons-p
                                          buttons
                                          (tablet-pad-button-total normalized))
                             :groups normalized)))
    (setf (seat-tablet-pads seat)
          (append (seat-tablet-pads seat) (list pad)))
    (dolist (tablet-seat (live-tablet-seats seat))
      (announce-tablet-pad-to-seat pad tablet-seat))
    (log-message :debug "seat ~A: tablet pad added with ~D group~:P"
                 (seat-name seat) (length normalized))
    pad))

(defun remove-tablet-pad-device (pad)
  "Remove PAD from its seat, send leave if focused, then removed.

Returns PAD.  Each focused pad resource hears leave before removed so a client
is not left believing it still owns focus on a surface after the pad is gone."
  (unless (tablet-pad-device-removed-p pad)
    (setf (tablet-pad-device-removed-p pad) t)
    (let ((seat (tablet-pad-device-seat pad)))
      (when seat
        (setf (seat-tablet-pads seat)
              (remove pad (seat-tablet-pads seat) :test #'eq))))
    (dolist (resource (copy-list (tablet-pad-device-resources pad)))
      (unless (resource-destroyed-p resource)
        (let ((surface (zwp-tablet-pad-v2-focus-surface resource)))
          (when surface
            (setf (surface-tablet-pads surface)
                  (remove resource (surface-tablet-pads surface) :test #'eq))
            (let ((display (seat-display (tablet-pad-device-seat pad))))
              (zwp-tablet-pad-v2.leave resource
                                       (display-next-serial display)
                                       surface))
            (setf (zwp-tablet-pad-v2-focus-surface resource) nil
                  (zwp-tablet-pad-v2-focus-tablet resource) nil
                  (zwp-tablet-pad-v2-focus-serial resource) nil)))
        (zwp-tablet-pad-v2.removed resource))))
  pad)

;;; ---------------------------------------------------------------------------
;;; Resource lifetime
;;; ---------------------------------------------------------------------------

(defun destroy-tablet-resource (resource)
  "RESOURCE's id is gone: unlink it from its physical tablet record.

The physical tablet itself is unaffected.  Returns NIL."
  (let ((device (zwp-tablet-v2-device resource)))
    (when device
      (setf (tablet-device-resources device)
            (remove resource (tablet-device-resources device) :test #'eq)
            (zwp-tablet-v2-device resource) nil)))
  (setf (zwp-tablet-v2-tablet-seat resource) nil)
  nil)

(defmethod zwp-tablet-v2.destroy ((resource zwp-tablet-v2))
  "Destroy RESOURCE; the client stops hearing about this tablet."
  (destroy-resource resource))

(defun tablet-tool-cursor-surface-cleared (tool)
  "Drop TOOL's cursor surface and release the surface's tablet-cursor role.

Called when set_cursor names another surface, when a named cursor shape
replaces the surface, and when the tool is destroyed or removed.  The old
surface is free to take another role, as the protocol says its cursor role ends
when it is no longer the cursor.  Returns NIL."
  (let ((surface (zwp-tablet-tool-v2-cursor-surface tool)))
    (when surface
      (when (eq (surface-shell-surface surface) tool)
        (setf (surface-shell-surface surface) nil))
      (setf (zwp-tablet-tool-v2-cursor-surface tool) nil
            (zwp-tablet-tool-v2-cursor-serial tool) nil
            (zwp-tablet-tool-v2-cursor-hotspot-x tool) 0
            (zwp-tablet-tool-v2-cursor-hotspot-y tool) 0)))
  nil)

(defun destroy-tablet-tool-resource (resource)
  "RESOURCE's id is gone: unlink it from its tool record and its surface.

The cursor surface's role and any capability cursor-shape devices are cleaned
up too, so a client's later set_shape on a device made for this tool is inert.
Returns NIL."
  (let ((surface (zwp-tablet-tool-v2-proximity-surface resource)))
    (when surface
      (setf (surface-tablet-tools surface)
            (remove resource (surface-tablet-tools surface) :test #'eq))))
  (tablet-tool-cursor-surface-cleared resource)
  (dolist (device (zwp-tablet-tool-v2-cursor-shape-devices resource))
    (setf (wp-cursor-shape-device-v1-tablet-tool device) nil))
  (setf (zwp-tablet-tool-v2-cursor-shape-devices resource) nil
        (zwp-tablet-tool-v2-cursor-shape resource) nil
        (zwp-tablet-tool-v2-proximity-surface resource) nil
        (zwp-tablet-tool-v2-proximity-tablet resource) nil
        (zwp-tablet-tool-v2-proximity-serial resource) nil)
  (let ((tool (zwp-tablet-tool-v2-device resource)))
    (when tool
      (setf (tablet-tool-device-resources tool)
            (remove resource (tablet-tool-device-resources tool) :test #'eq)
            (zwp-tablet-tool-v2-device resource) nil)))
  (setf (zwp-tablet-tool-v2-tablet-seat resource) nil)
  nil)

(defmethod zwp-tablet-tool-v2.destroy ((resource zwp-tablet-tool-v2))
  "Destroy RESOURCE; the tool object stops sending events to this client."
  (destroy-resource resource))

(defun destroy-tablet-pad-resource (resource)
  "RESOURCE's id is gone: unlink it from its pad and its focus surface.

The group and ring/strip/dial objects made from the pad are unaffected as the
protocol requires; their backlink to the pad becomes NIL.  Returns NIL."
  (let ((surface (zwp-tablet-pad-v2-focus-surface resource)))
    (when surface
      (setf (surface-tablet-pads surface)
            (remove resource (surface-tablet-pads surface) :test #'eq))))
  (dolist (group (zwp-tablet-pad-v2-groups resource))
    (setf (zwp-tablet-pad-group-v2-pad group) nil))
  (setf (zwp-tablet-pad-v2-groups resource) nil
        (zwp-tablet-pad-v2-focus-surface resource) nil
        (zwp-tablet-pad-v2-focus-tablet resource) nil
        (zwp-tablet-pad-v2-focus-serial resource) nil)
  (let ((pad (zwp-tablet-pad-v2-device resource)))
    (when pad
      (setf (tablet-pad-device-resources pad)
            (remove resource (tablet-pad-device-resources pad) :test #'eq)
            (zwp-tablet-pad-v2-device resource) nil)))
  (setf (zwp-tablet-pad-v2-tablet-seat resource) nil)
  nil)

(defmethod zwp-tablet-pad-v2.destroy ((resource zwp-tablet-pad-v2))
  "Destroy RESOURCE; the pad object stops receiving events for this client."
  (destroy-resource resource))

(defun destroy-tablet-pad-group-resource (resource)
  "RESOURCE's id is gone: unlink it from its pad and its rings/strips/dials.

Returns NIL."
  (let ((pad (zwp-tablet-pad-group-v2-pad resource)))
    (when pad
      (setf (zwp-tablet-pad-v2-groups pad)
            (remove resource (zwp-tablet-pad-v2-groups pad) :test #'eq)
            (zwp-tablet-pad-group-v2-pad resource) nil)))
  (dolist (ring (zwp-tablet-pad-group-v2-rings resource))
    (setf (zwp-tablet-pad-ring-v2-group ring) nil))
  (dolist (strip (zwp-tablet-pad-group-v2-strips resource))
    (setf (zwp-tablet-pad-strip-v2-group strip) nil))
  (dolist (dial (zwp-tablet-pad-group-v2-dials resource))
    (setf (zwp-tablet-pad-dial-v2-group dial) nil))
  (setf (zwp-tablet-pad-group-v2-rings resource) nil
        (zwp-tablet-pad-group-v2-strips resource) nil
        (zwp-tablet-pad-group-v2-dials resource) nil)
  nil)

(defmethod zwp-tablet-pad-group-v2.destroy ((resource zwp-tablet-pad-group-v2))
  "Destroy RESOURCE; its ring/strip/dial objects stay alive and destroyable."
  (destroy-resource resource))

(defun destroy-tablet-pad-ring-resource (resource)
  "RESOURCE's id is gone: unlink it from its group.  Returns NIL."
  (let ((group (zwp-tablet-pad-ring-v2-group resource)))
    (when group
      (setf (zwp-tablet-pad-group-v2-rings group)
            (remove resource (zwp-tablet-pad-group-v2-rings group) :test #'eq)
            (zwp-tablet-pad-ring-v2-group resource) nil)))
  nil)

(defmethod zwp-tablet-pad-ring-v2.destroy ((resource zwp-tablet-pad-ring-v2))
  "Destroy RESOURCE; the ring object stops receiving events."
  (destroy-resource resource))

(defun destroy-tablet-pad-strip-resource (resource)
  "RESOURCE's id is gone: unlink it from its group.  Returns NIL."
  (let ((group (zwp-tablet-pad-strip-v2-group resource)))
    (when group
      (setf (zwp-tablet-pad-group-v2-strips group)
            (remove resource (zwp-tablet-pad-group-v2-strips group) :test #'eq)
            (zwp-tablet-pad-strip-v2-group resource) nil)))
  nil)

(defmethod zwp-tablet-pad-strip-v2.destroy ((resource zwp-tablet-pad-strip-v2))
  "Destroy RESOURCE; the strip object stops receiving events."
  (destroy-resource resource))

(defun destroy-tablet-pad-dial-resource (resource)
  "RESOURCE's id is gone: unlink it from its group.  Returns NIL."
  (let ((group (zwp-tablet-pad-dial-v2-group resource)))
    (when group
      (setf (zwp-tablet-pad-group-v2-dials group)
            (remove resource (zwp-tablet-pad-group-v2-dials group) :test #'eq)
            (zwp-tablet-pad-dial-v2-group resource) nil)))
  nil)

(defmethod zwp-tablet-pad-dial-v2.destroy ((resource zwp-tablet-pad-dial-v2))
  "Destroy RESOURCE; the dial object stops receiving events."
  (destroy-resource resource))

;;; ---------------------------------------------------------------------------
;;; Requests on tool and pad objects
;;; ---------------------------------------------------------------------------

(defun tablet-tool-in-proximity-p (tool)
  "True when TOOL currently has a live proximity surface."
  (and (not (resource-destroyed-p tool))
       (let ((surface (zwp-tablet-tool-v2-proximity-surface tool)))
         (and surface (not (resource-destroyed-p surface)) surface t))))

(defmethod zwp-tablet-tool-v2.set-cursor
    ((tool zwp-tablet-tool-v2) serial surface hotspot-x hotspot-y)
  "Set or hide TOOL's cursor surface if SERIAL is its current proximity serial.

SURFACE may be NIL to hide the cursor; otherwise it must be a wl_surface from
TOOL's connection with no other role (a surface already used as this tool's
cursor is allowed).  An existing role or another tool's cursor surface is the
protocol's `role` error on the tool.  A request whose serial is not the serial
of the last proximity_in is ignored, and so is one made outside proximity, as
the protocol requires.  Returns TOOL."
  (let ((client (resource-client tool)))
    (when (and surface
               (not (and (typep surface 'surface)
                         (eq client (resource-client surface)))))
      (protocol-error client (resource-id tool) +error-invalid-object+
                      "set_cursor needs a wl_surface from this connection"))
    (when (and (tablet-tool-in-proximity-p tool)
               (eql serial (zwp-tablet-tool-v2-proximity-serial tool)))
      (when surface
        (let ((existing (surface-shell-surface surface)))
          (when (and existing (not (eq existing tool)))
            (protocol-error client (resource-id tool)
                            +zwp-tablet-tool-v2-error-role+
                            "wl_surface ~D already has the ~(~A~) role"
                            (resource-id surface)
                            (xdg-surface-role-name existing)))))
      (let ((old (zwp-tablet-tool-v2-cursor-surface tool)))
        (when (and old (not (eq old surface))
                   (eq (surface-shell-surface old) tool))
          (setf (surface-shell-surface old) nil)))
      (when surface
        (setf (surface-shell-surface surface) tool))
      (setf (zwp-tablet-tool-v2-cursor-surface tool) surface
            (zwp-tablet-tool-v2-cursor-serial tool) serial
            (zwp-tablet-tool-v2-cursor-hotspot-x tool) hotspot-x
            (zwp-tablet-tool-v2-cursor-hotspot-y tool) hotspot-y)
      (when (zwp-tablet-tool-v2-cursor-shape tool)
        (setf (zwp-tablet-tool-v2-cursor-shape tool) nil)
        (tablet-tool-cursor-shape-changed tool nil))
      (log-message :debug "client ~D: tablet tool ~D cursor ~:[hidden~;surface ~D at ~D,~D~]"
                   (client-id client) (resource-id tool)
                   surface (if surface (resource-id surface) 0)
                   hotspot-x hotspot-y)))
  tool)

(defmethod surface-shell-lost
    ((tool zwp-tablet-tool-v2) surface)
  "SURFACE died while it was TOOL's cursor: clear the cursor link.

Returns NIL."
  (declare (ignore surface))
  (setf (zwp-tablet-tool-v2-cursor-surface tool) nil
        (zwp-tablet-tool-v2-cursor-serial tool) nil
        (zwp-tablet-tool-v2-cursor-hotspot-x tool) 0
        (zwp-tablet-tool-v2-cursor-hotspot-y tool) 0)
  nil)

(defmethod xdg-surface-role-name ((tool zwp-tablet-tool-v2))
  "The role name a surface used as a tablet tool cursor answers with."
  :tablet-tool-cursor)

;;; ---------------------------------------------------------------------------
;;; The cursor-shape hook and the surface cleanup hook
;;; ---------------------------------------------------------------------------

(defgeneric tablet-tool-cursor-shape-changed (tool shape)
  (:documentation
   "TOOL's named cursor shape is now SHAPE, or NIL when a surface replaced it.

SHAPE is a keyword such as :DEFAULT, :TEXT or :CROSSHAIR, named through
wp_cursor_shape_device_v1.set_shape on a device made for TOOL.  The default does
nothing; a compositor that draws its own tablet cursor overrides this.")
  (:method (tool shape)
    (declare (ignore tool shape))
    nil))

(defmethod surface-destroyed :around ((surface surface))
  "Break tablet proximity and pad focus links before SURFACE is destroyed.

A tool in proximity of SURFACE hears proximity_out (that event names no
surface) and loses the link; a focused pad loses its focus without a leave
event, because a leave would have to name the surface whose id is about to be
recycled.  Runs before the default method and returns what it returns."
  (dolist (tool (copy-list (surface-tablet-tools surface)))
    (when (eq (zwp-tablet-tool-v2-proximity-surface tool) surface)
      (unless (resource-destroyed-p tool)
        (zwp-tablet-tool-v2.proximity-out tool))
      (setf (zwp-tablet-tool-v2-proximity-surface tool) nil
            (zwp-tablet-tool-v2-proximity-tablet tool) nil
            (zwp-tablet-tool-v2-proximity-serial tool) nil)))
  (setf (surface-tablet-tools surface) nil)
  (dolist (pad (copy-list (surface-tablet-pads surface)))
    (when (eq (zwp-tablet-pad-v2-focus-surface pad) surface)
      (setf (zwp-tablet-pad-v2-focus-surface pad) nil
            (zwp-tablet-pad-v2-focus-tablet pad) nil
            (zwp-tablet-pad-v2-focus-serial pad) nil)))
  (setf (surface-tablet-pads surface) nil)
  (call-next-method))

;;; ---------------------------------------------------------------------------
;;; Sending tool events
;;; ---------------------------------------------------------------------------

(defun tablet-tool-event-targets (tool)
  "The live tool resources that should hear TOOL's axis, tip and button events.

Only a resource with a live proximity surface is targeted: a tool out of
proximity delivers nothing, which is the protocol's rule and keeps one client
from hearing another's strokes."
  (remove-if-not (lambda (resource)
                   (and (not (resource-destroyed-p resource))
                        (tablet-tool-in-proximity-p resource)))
                 (tablet-tool-device-resources tool)))

(defun send-tablet-tool-proximity-in
    (seat tool surface tablet &key time)
  "Bring TOOL into proximity over SURFACE on TABLET and return the serial.

SURFACE is a live wl_surface from a client that has a tool and tablet resource
for this physical tool and tablet; otherwise nothing is sent and NIL returned.
Any other resource of TOOL currently in proximity over a different surface is
sent proximity_out first.  TIME is accepted for symmetry with the pointer
seams and unused by proximity_in, which carries no timestamp.  Returns the
fresh display serial the proximity_in carried, or NIL when it could not be
sent."
  (declare (ignore time))
  (let* ((client (resource-client surface))
         (targets (tablet-tool-resources-for-client tool client))
         (serial (display-next-serial (seat-display seat))))
    (unless (and targets (tablet-resource-for-client tablet client))
      (return-from send-tablet-tool-proximity-in nil))
    ;; Another surface or another client was focused: end that proximity first.
    (dolist (resource (live-tablet-tool-resources tool))
      (let ((old (zwp-tablet-tool-v2-proximity-surface resource)))
        (when (and old (not (eq old surface)))
          (setf (surface-tablet-tools old)
                (remove resource (surface-tablet-tools old) :test #'eq))
          (setf (zwp-tablet-tool-v2-proximity-surface resource) nil
                (zwp-tablet-tool-v2-proximity-tablet resource) nil
                (zwp-tablet-tool-v2-proximity-serial resource) nil)
          (zwp-tablet-tool-v2.proximity-out resource))))
    (dolist (resource targets)
      (let ((tablet-resource
              (or (find-if (lambda (candidate)
                             (and (eq (zwp-tablet-v2-tablet-seat candidate)
                                      (zwp-tablet-tool-v2-tablet-seat resource))
                                  (eq client (resource-client candidate))))
                           (tablet-device-resources tablet))
                  (tablet-resource-for-client tablet client))))
        (setf (zwp-tablet-tool-v2-proximity-surface resource) surface
              (zwp-tablet-tool-v2-proximity-tablet resource) tablet-resource
              (zwp-tablet-tool-v2-proximity-serial resource) serial)
        (pushnew resource (surface-tablet-tools surface))
        (zwp-tablet-tool-v2.proximity-in resource serial tablet-resource surface)))
    (log-message :debug "seat ~A: tablet tool in proximity on surface ~D (serial ~D)"
                 (seat-name seat) (resource-id surface) serial)
    serial))

(defun send-tablet-tool-proximity-out (seat tool &key time)
  "Take TOOL out of proximity and return how many resources heard proximity_out.

TIME is accepted for symmetry and unused; proximity_out carries no timestamp."
  (declare (ignore time))
  (let ((count 0))
    (dolist (resource (live-tablet-tool-resources tool))
      (let ((surface (zwp-tablet-tool-v2-proximity-surface resource)))
        (when surface
          (when (not (resource-destroyed-p surface))
            (setf (surface-tablet-tools surface)
                  (remove resource (surface-tablet-tools surface) :test #'eq)))
          (setf (zwp-tablet-tool-v2-proximity-surface resource) nil
                (zwp-tablet-tool-v2-proximity-tablet resource) nil
                (zwp-tablet-tool-v2-proximity-serial resource) nil)
          (zwp-tablet-tool-v2.proximity-out resource)
          (incf count))))
    (when (plusp count)
      (log-message :debug "seat ~A: tablet tool out of proximity (~D resource~:P)"
                   (seat-name seat) count))
    count))

(defun send-tablet-tool-motion (seat tool x y &key time)
  "Send TOOL motion to (X, Y) in surface-local coordinates and return how many.

X and Y are fixed-point numbers on the wire.  TIME is accepted for symmetry and
unused; motion carries no timestamp."
  (declare (ignore seat time))
  (let ((count 0))
    (dolist (resource (tablet-tool-event-targets tool))
      (zwp-tablet-tool-v2.motion resource x y)
      (incf count))
    count))

(defun send-tablet-tool-pressure (seat tool pressure &key time)
  "Send TOOL's normalized PRESSURE (0..65535) and return how many heard it."
  (declare (ignore seat time))
  (let ((count 0))
    (dolist (resource (tablet-tool-event-targets tool))
      (zwp-tablet-tool-v2.pressure resource pressure)
      (incf count))
    count))

(defun send-tablet-tool-distance (seat tool distance &key time)
  "Send TOOL's normalized DISTANCE (0..65535) and return how many heard it."
  (declare (ignore seat time))
  (let ((count 0))
    (dolist (resource (tablet-tool-event-targets tool))
      (zwp-tablet-tool-v2.distance resource distance)
      (incf count))
    count))

(defun send-tablet-tool-tilt (seat tool x y &key time)
  "Send TOOL's tilt (X, Y) in degrees and return how many heard it."
  (declare (ignore seat time))
  (let ((count 0))
    (dolist (resource (tablet-tool-event-targets tool))
      (zwp-tablet-tool-v2.tilt resource x y)
      (incf count))
    count))

(defun send-tablet-tool-rotation (seat tool degrees &key time)
  "Send TOOL's clockwise DEGREES rotation and return how many heard it."
  (declare (ignore seat time))
  (let ((count 0))
    (dolist (resource (tablet-tool-event-targets tool))
      (zwp-tablet-tool-v2.rotation resource degrees)
      (incf count))
    count))

(defun send-tablet-tool-slider (seat tool position &key time)
  "Send TOOL's SLIDER POSITION (-65535..65535) and return how many heard it."
  (declare (ignore seat time))
  (let ((count 0))
    (dolist (resource (tablet-tool-event-targets tool))
      (zwp-tablet-tool-v2.slider resource position)
      (incf count))
    count))

(defun send-tablet-tool-wheel (seat tool degrees clicks &key time)
  "Send TOOL's wheel delta DEGREES and CLICKS and return how many heard it."
  (declare (ignore seat time))
  (let ((count 0))
    (dolist (resource (tablet-tool-event-targets tool))
      (zwp-tablet-tool-v2.wheel resource degrees clicks)
      (incf count))
    count))

(defun send-tablet-tool-down (seat tool &key time)
  "Send TOOL's tip-down with a fresh serial and return it, or NIL with no targets.

TIME is accepted for symmetry and unused; the protocol's down event carries
only the serial."
  (declare (ignore time))
  (let ((targets (tablet-tool-event-targets tool)))
    (unless targets
      (return-from send-tablet-tool-down nil))
    (let ((serial (display-next-serial (seat-display seat))))
      (dolist (resource targets)
        (zwp-tablet-tool-v2.down resource serial))
      serial)))

(defun send-tablet-tool-up (seat tool &key time)
  "Send TOOL's tip-up with a fresh serial and return it, or NIL with no targets.

TIME is accepted for symmetry and unused; the protocol's up event carries no
serial even though every client needs the transition's order."
  (declare (ignore time))
  (let ((targets (tablet-tool-event-targets tool)))
    (unless targets
      (return-from send-tablet-tool-up nil))
    (let ((serial (display-next-serial (seat-display seat))))
      (dolist (resource targets)
        (zwp-tablet-tool-v2.up resource))
      serial)))

(defun send-tablet-tool-button (seat tool button state &key time)
  "Send a TOOL button press or release and return its fresh serial or NIL.

BUTTON is the protocol's uint button code and STATE is :PRESSED or :RELEASED.
TIME is accepted for symmetry and unused; the button event carries a serial,
not a timestamp."
  (declare (ignore time))
  (let ((targets (tablet-tool-event-targets tool)))
    (unless targets
      (return-from send-tablet-tool-button nil))
    (let ((serial (display-next-serial (seat-display seat)))
          (value (tablet-tool-button-state-value state)))
      (dolist (resource targets)
        (zwp-tablet-tool-v2.button resource serial button value))
      serial)))

(defun send-tablet-tool-frame (seat tool &key time)
  "Send TOOL's frame event carrying TIME (default SEAT-TIME).

Returns how many resources heard the frame.  Every tool event grouping ends
with a frame, and the time is shared across all resources in the group."
  (declare (ignore seat))
  (let ((now (or time (seat-time)))
        (count 0))
    (dolist (resource (tablet-tool-event-targets tool))
      (zwp-tablet-tool-v2.frame resource now)
      (incf count))
    count))

;;; ---------------------------------------------------------------------------
;;; Sending pad events
;;; ---------------------------------------------------------------------------

(defun tablet-pad-focused-targets (pad)
  "The live pad resources of PAD that currently have focus."
  (remove-if-not (lambda (resource)
                   (and (not (resource-destroyed-p resource))
                        (let ((surface (zwp-tablet-pad-v2-focus-surface resource)))
                          (and surface (not (resource-destroyed-p surface))))))
                 (tablet-pad-device-resources pad)))

(defun tablet-pad-groups-flat (pad-resource)
  "PAD-RESOURCE's group resources in announcement order."
  (remove-if #'resource-destroyed-p (zwp-tablet-pad-v2-groups pad-resource)))

(defun tablet-pad-rings-flat (pad-resource)
  "Every ring resource of PAD-RESOURCE, across its groups in order."
  (loop for group in (tablet-pad-groups-flat pad-resource)
        append (remove-if #'resource-destroyed-p
                          (zwp-tablet-pad-group-v2-rings group))))

(defun tablet-pad-strips-flat (pad-resource)
  "Every strip resource of PAD-RESOURCE, across its groups in order."
  (loop for group in (tablet-pad-groups-flat pad-resource)
        append (remove-if #'resource-destroyed-p
                          (zwp-tablet-pad-group-v2-strips group))))

(defun tablet-pad-dials-flat (pad-resource)
  "Every dial resource of PAD-RESOURCE, across its groups in order."
  (loop for group in (tablet-pad-groups-flat pad-resource)
        append (remove-if #'resource-destroyed-p
                          (zwp-tablet-pad-group-v2-dials group))))

(defun send-tablet-pad-enter
    (seat pad surface tablet &key time)
  "Give PAD focus on SURFACE with TABLET and return the serial, or NIL.

Every pad resource of SURFACE's client receives enter with one fresh serial,
followed by mode_switch on each of its groups so the client learns the current
mode, as the protocol requires after enter.  Any pad resource still focused on
another surface is sent leave first with its own fresh serial.  TABLET may be a
physical tablet record or NIL; it is resolved to that client's zwp_tablet_v2
resource.  Returns the serial when at least one resource heard enter."
  (let* ((client (resource-client surface))
         (targets (tablet-pad-resources-for-client pad client))
         (now (or time (seat-time))))
    (unless targets
      (return-from send-tablet-pad-enter nil))
    (dolist (resource (live-tablet-pad-resources pad))
      (let ((old (zwp-tablet-pad-v2-focus-surface resource)))
        (when (and old (not (eq old surface)))
          (when (not (resource-destroyed-p old))
            (setf (surface-tablet-pads old)
                  (remove resource (surface-tablet-pads old) :test #'eq)))
          (zwp-tablet-pad-v2.leave resource
                                   (display-next-serial (seat-display seat))
                                   old)
          (setf (zwp-tablet-pad-v2-focus-surface resource) nil
                (zwp-tablet-pad-v2-focus-tablet resource) nil
                (zwp-tablet-pad-v2-focus-serial resource) nil))))
    (let* ((tablet-device (or tablet (first (seat-tablets seat))))
           (tablet-resource (and tablet-device
                                 (tablet-resource-for-client tablet-device client))))
      ;; The enter event names a zwp_tablet_v2 object and the protocol does not
      ;; allow a null one, so a pad cannot be focused for a client that has not
      ;; been given the attached tablet: leave the pad unfocused instead of
      ;; sending an id the client cannot resolve.
      (unless tablet-resource
        (return-from send-tablet-pad-enter nil))
      (let ((serial (display-next-serial (seat-display seat))))
        (dolist (resource targets)
          (setf (zwp-tablet-pad-v2-focus-surface resource) surface
                (zwp-tablet-pad-v2-focus-tablet resource) tablet-resource
                (zwp-tablet-pad-v2-focus-serial resource) serial)
          (pushnew resource (surface-tablet-pads surface))
          (zwp-tablet-pad-v2.enter resource serial tablet-resource surface)
          (dolist (group (tablet-pad-groups-flat resource))
            (setf (zwp-tablet-pad-group-v2-mode-serial group) serial)
            (zwp-tablet-pad-group-v2.mode-switch
             group now serial (zwp-tablet-pad-group-v2-mode group))))
        (log-message :debug "seat ~A: tablet pad focused on surface ~D (serial ~D)"
                     (seat-name seat) (resource-id surface) serial)
        serial))))

(defun send-tablet-pad-leave (seat pad)
  "Take PAD's focus away from every focused resource and return how many left.

Each focused pad resource hears leave with a fresh display serial and loses its
focus fields.  Returns the number of resources sent leave."
  (let ((count 0))
    (dolist (resource (tablet-pad-focused-targets pad))
      (let ((surface (zwp-tablet-pad-v2-focus-surface resource)))
        (when (not (resource-destroyed-p surface))
          (setf (surface-tablet-pads surface)
                (remove resource (surface-tablet-pads surface) :test #'eq)))
        (zwp-tablet-pad-v2.leave resource
                                 (display-next-serial (seat-display seat))
                                 surface)
        (setf (zwp-tablet-pad-v2-focus-surface resource) nil
              (zwp-tablet-pad-v2-focus-tablet resource) nil
              (zwp-tablet-pad-v2-focus-serial resource) nil)
        (incf count)))
    (when (plusp count)
      (log-message :debug "seat ~A: tablet pad left focus (~D resource~:P)"
                   (seat-name seat) count))
    count))

(defun send-tablet-pad-button (seat pad button state &key time)
  "Send a PAD button press or release to focused resources and return the count.

BUTTON is the pad's button index and STATE is :PRESSED or :RELEASED.  TIME
defaults to SEAT-TIME."
  (declare (ignore seat))
  (let ((now (or time (seat-time)))
        (value (tablet-pad-button-state-value state))
        (count 0))
    (dolist (resource (tablet-pad-focused-targets pad))
      (zwp-tablet-pad-v2.button resource now button value)
      (incf count))
    count))

(defun send-tablet-pad-ring
    (seat pad index angle &key source time)
  "Send a ring angle event on ring INDEX of PAD and return how many heard it.

INDEX is the pad-wide ring number (groups and their rings flattened in
announcement order).  ANGLE is fixed-point degrees.  SOURCE, when given, is
sent before the angle; a frame with TIME (default SEAT-TIME) ends the group."
  (declare (ignore seat))
  (let ((now (or time (seat-time)))
        (count 0))
    (dolist (resource (tablet-pad-focused-targets pad))
      (let ((ring (nth index (tablet-pad-rings-flat resource))))
        (when ring
          (when source
            (zwp-tablet-pad-ring-v2.source ring (tablet-pad-source-value source)))
          (zwp-tablet-pad-ring-v2.angle ring angle)
          (zwp-tablet-pad-ring-v2.frame ring now)
          (incf count))))
    count))

(defun send-tablet-pad-ring-stop (seat pad index &key source time)
  "Send a ring stop on ring INDEX of PAD and return how many heard it.

SOURCE, when given, is sent before stop; TIME defaults to SEAT-TIME.  A stop is
what ends a finger interaction so a client can start kinetic scrolling."
  (declare (ignore seat))
  (let ((now (or time (seat-time)))
        (count 0))
    (dolist (resource (tablet-pad-focused-targets pad))
      (let ((ring (nth index (tablet-pad-rings-flat resource))))
        (when ring
          (when source
            (zwp-tablet-pad-ring-v2.source ring (tablet-pad-source-value source)))
          (zwp-tablet-pad-ring-v2.stop ring)
          (zwp-tablet-pad-ring-v2.frame ring now)
          (incf count))))
    count))

(defun send-tablet-pad-strip
    (seat pad index position &key source time)
  "Send a strip position on strip INDEX of PAD and return how many heard it.

INDEX is the pad-wide strip number, POSITION is 0..65535, SOURCE when given is
sent before the position, and TIME defaults to SEAT-TIME."
  (declare (ignore seat))
  (let ((now (or time (seat-time)))
        (count 0))
    (dolist (resource (tablet-pad-focused-targets pad))
      (let ((strip (nth index (tablet-pad-strips-flat resource))))
        (when strip
          (when source
            (zwp-tablet-pad-strip-v2.source strip (tablet-pad-source-value source)))
          (zwp-tablet-pad-strip-v2.position strip position)
          (zwp-tablet-pad-strip-v2.frame strip now)
          (incf count))))
    count))

(defun send-tablet-pad-strip-stop (seat pad index &key source time)
  "Send a strip stop on strip INDEX of PAD and return how many heard it."
  (declare (ignore seat))
  (let ((now (or time (seat-time)))
        (count 0))
    (dolist (resource (tablet-pad-focused-targets pad))
      (let ((strip (nth index (tablet-pad-strips-flat resource))))
        (when strip
          (when source
            (zwp-tablet-pad-strip-v2.source strip (tablet-pad-source-value source)))
          (zwp-tablet-pad-strip-v2.stop strip)
          (zwp-tablet-pad-strip-v2.frame strip now)
          (incf count))))
    count))

(defun send-tablet-pad-dial (seat pad index value120 &key time)
  "Send a dial delta of VALUE120 on dial INDEX of PAD; return how many heard it.

The dial interface exists at protocol version 2, so a version-1 client has no
dial objects and hears nothing.  TIME defaults to SEAT-TIME."
  (declare (ignore seat))
  (let ((now (or time (seat-time)))
        (count 0))
    (dolist (resource (tablet-pad-focused-targets pad))
      (let ((dial (nth index (tablet-pad-dials-flat resource))))
        (when dial
          (zwp-tablet-pad-dial-v2.delta dial value120)
          (zwp-tablet-pad-dial-v2.frame dial now)
          (incf count))))
    count))

(defun send-tablet-pad-mode-switch (seat pad group-index mode &key time)
  "Switch group GROUP-INDEX of PAD to MODE and return the serial, or NIL.

Each focused pad resource with that group receives mode_switch carrying TIME
(default SEAT-TIME), one fresh serial shared by the resources, and MODE; the
group's current mode and mode-serial are updated so ring, strip and dial
set_feedback requests must echo this serial.  Returns the serial when at least
one group heard it."
  (let ((targets (tablet-pad-focused-targets pad)))
    (when (null targets)
      (return-from send-tablet-pad-mode-switch nil))
    (let ((now (or time (seat-time)))
          (serial (display-next-serial (seat-display seat)))
          (count 0))
      (dolist (resource targets)
        (let ((group (nth group-index (tablet-pad-groups-flat resource))))
          (when group
            (setf (zwp-tablet-pad-group-v2-mode group) mode
                  (zwp-tablet-pad-group-v2-mode-serial group) serial)
            (zwp-tablet-pad-group-v2.mode-switch group now serial mode)
            (incf count))))
      (when (plusp count)
        (log-message :debug "seat ~A: tablet pad group ~D mode ~D (serial ~D)"
                     (seat-name seat) group-index mode serial))
      (and (plusp count) serial))))

;;; ---------------------------------------------------------------------------
;;; Feedback requests
;;; ---------------------------------------------------------------------------

(defmethod zwp-tablet-pad-v2.set-feedback
    ((pad zwp-tablet-pad-v2) button description serial)
  "Record the client's feedback DESCRIPTION for BUTTON if SERIAL is current.

The protocol ties feedback to the group's latest mode_switch serial; a request
with any other serial describes an old mode and is ignored.  The description
is stored in the pad's button-feedback alist.  Returns PAD."
  (let ((group (find-if (lambda (group)
                          (member button (zwp-tablet-pad-group-v2-buttons group)))
                        (zwp-tablet-pad-v2-groups pad))))
    (when (and group
               (not (resource-destroyed-p group))
               (eql serial (zwp-tablet-pad-group-v2-mode-serial group)))
      (let ((entry (assoc button (zwp-tablet-pad-v2-button-feedback pad))))
        (if entry
            (setf (cdr entry) (cons description serial))
            (push (cons button (cons description serial))
                  (zwp-tablet-pad-v2-button-feedback pad))))
      (log-message :debug "client ~D: pad ~D button ~D feedback ~S"
                   (client-id (resource-client pad)) (resource-id pad)
                   button description)))
  pad)

(defun record-tablet-pad-axis-feedback (object description serial)
  "Store DESCRIPTION on OBJECT if SERIAL is its group's latest mode serial.

OBJECT is a ring, strip or dial resource.  Returns OBJECT."
  (let* ((accessor (etypecase object
                     (zwp-tablet-pad-ring-v2 #'zwp-tablet-pad-ring-v2-group)
                     (zwp-tablet-pad-strip-v2 #'zwp-tablet-pad-strip-v2-group)
                     (zwp-tablet-pad-dial-v2 #'zwp-tablet-pad-dial-v2-group)))
         (group (funcall accessor object)))
    (when (and group
               (not (resource-destroyed-p group))
               (eql serial (zwp-tablet-pad-group-v2-mode-serial group)))
      (etypecase object
        (zwp-tablet-pad-ring-v2
         (setf (zwp-tablet-pad-ring-v2-feedback object) description))
        (zwp-tablet-pad-strip-v2
         (setf (zwp-tablet-pad-strip-v2-feedback object) description))
        (zwp-tablet-pad-dial-v2
         (setf (zwp-tablet-pad-dial-v2-feedback object) description)))))
  object)

(defmethod zwp-tablet-pad-ring-v2.set-feedback
    ((ring zwp-tablet-pad-ring-v2) description serial)
  "Record the ring's feedback DESCRIPTION if SERIAL matches its group mode."
  (record-tablet-pad-axis-feedback ring description serial))

(defmethod zwp-tablet-pad-strip-v2.set-feedback
    ((strip zwp-tablet-pad-strip-v2) description serial)
  "Record the strip's feedback DESCRIPTION if SERIAL matches its group mode."
  (record-tablet-pad-axis-feedback strip description serial))

(defmethod zwp-tablet-pad-dial-v2.set-feedback
    ((dial zwp-tablet-pad-dial-v2) description serial)
  "Record the dial's feedback DESCRIPTION if SERIAL matches its group mode."
  (record-tablet-pad-axis-feedback dial description serial))
