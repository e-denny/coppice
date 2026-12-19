;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; Tablet input in the framework: virtual tablet injection and the translation
;;;; from libinput's tablet-tool and tablet-pad events to server tablet-v2 events.
;;;;
;;;; The server owns the tablet-v2 protocol state: it knows which clients have a
;;;; tablet seat, a tablet, a tool or a pad object, and which surface has focus.
;;;; This file is the policy seam above it.  A test or a nested backend injects a
;;;; virtual tablet, tool, pad or event through the INJECT-TABLET-* calls; a real
;;;; libinput device arrives through HANDLE-TABLET-INPUT, which creates the same
;;;; server records from the device description and routes each event to the
;;;; surface that currently has pointer or keyboard focus.
;;;;
;;;; libinput delivers normalized double axes while tablet-v2 carries pressure and
;;;; distance as 0..65535, tilt and rotation in degrees, slider as a signed
;;;; 16-bit-ish range, pad ring/strip positions as 0..65535 and dial deltas as
;;;; value120 integers.  The scaling helpers below are the one place those units
;;;; change, and the virtual injection calls take protocol units directly so a
;;;; test can name exactly what it expects on the wire.

(in-package #:cf.backend.headless)

;;; ---------------------------------------------------------------------------
;;; Unit conversions from libinput
;;; ---------------------------------------------------------------------------

(defun tablet-unit-axis (value)
  "VALUE normalized to 0..1 as the protocol's 0..65535 integer, clamped."
  (max 0 (min 65535 (round (* value 65535)))))

(defun tablet-signed-unit-axis (value)
  "VALUE normalized to -1..1 as the protocol's -65535..65535 integer, clamped."
  (max -65535 (min 65535 (round (* value 65535)))))

;;; ---------------------------------------------------------------------------
;;; Virtual tablet injection
;;; ---------------------------------------------------------------------------
;;
;; These are the calls a test, a gate or a nested backend use in place of a real
;; device.  Each returns what the server returned: the physical record for an
;; add, the display serial for an event that carries one, or the number of
;; resources that heard the event.

(defun inject-tablet-add (compositor &key (name "") vid pid paths bustype)
  "Add a virtual tablet to COMPOSITOR's seat and return its physical record.

NAME is the tablet's descriptive name, VID and PID its vendor/product ids (NIL
omits the id event), PATHS a list of device paths or a single string, and
BUSTYPE one of :USB, :BLUETOOTH, :VIRTUAL, :SERIAL, :I2C, a bus number, or NIL."
  (srv:add-tablet-device (compositor-seat compositor)
                         :name name
                         :vid vid
                         :pid pid
                         :paths (if (stringp paths) (list paths) paths)
                         :bustype bustype))

(defun inject-tablet-remove (compositor tablet)
  "Remove virtual TABLET from COMPOSITOR and send removed to its clients."
  (declare (ignore compositor))
  (srv:remove-tablet-device tablet))

(defun inject-tablet-tool-add
    (compositor &key (name "") (tool-type :pen) hardware-serial hardware-id
                  capabilities)
  "Add a virtual tablet tool to COMPOSITOR's seat and return its physical record.

TOOL-TYPE is one of the protocol's tool kinds, HARDWARE-SERIAL and HARDWARE-ID
are 64-bit integers or NIL, and CAPABILITIES is a list of :TILT, :PRESSURE,
:DISTANCE, :ROTATION, :SLIDER and :WHEEL."
  (srv:add-tablet-tool-device (compositor-seat compositor)
                              :name name
                              :tool-type tool-type
                              :hardware-serial hardware-serial
                              :hardware-id hardware-id
                              :capabilities capabilities))

(defun inject-tablet-tool-remove (compositor tool)
  "Remove virtual TOOL from COMPOSITOR and send proximity_out/removed as needed."
  (declare (ignore compositor))
  (srv:remove-tablet-tool-device tool))

(defun inject-tablet-pad-add
    (compositor &key path (buttons nil buttons-p) groups tablet)
  "Add a virtual tablet pad to COMPOSITOR's seat and return its physical record.

PATH is the device path, BUTTONS the total button count (defaulting to the sum of
the group button lists), GROUPS a list of group plists with :BUTTONS, :RINGS,
:STRIPS, :DIALS, :MODES and :MODE, and TABLET the physical tablet it attaches
to."
  (let ((seat (compositor-seat compositor)))
    (if buttons-p
        (srv:add-tablet-pad-device seat
                                   :path path
                                   :buttons buttons
                                   :groups groups
                                   :tablet tablet)
        (srv:add-tablet-pad-device seat
                                   :path path
                                   :groups groups
                                   :tablet tablet))))

(defun inject-tablet-pad-remove (compositor pad)
  "Remove virtual PAD from COMPOSITOR and send leave/removed as needed."
  (declare (ignore compositor))
  (srv:remove-tablet-pad-device pad))

(defun inject-tablet-tool-proximity-in
    (compositor tool surface tablet &key time)
  "Bring TOOL into proximity over SURFACE on TABLET; return the proximity serial.

SURFACE is a wl_surface resource, not an id, and TABLET the physical tablet
record."
  (srv:send-tablet-tool-proximity-in (compositor-seat compositor)
                                     tool surface tablet :time time))

(defun inject-tablet-tool-proximity-out (compositor tool &key time)
  "Take TOOL out of proximity and return how many resources heard it."
  (srv:send-tablet-tool-proximity-out (compositor-seat compositor)
                                      tool :time time))

(defun inject-tablet-tool-motion (compositor tool x y &key time)
  "Send TOOL motion to surface-local (X, Y); return how many heard it."
  (srv:send-tablet-tool-motion (compositor-seat compositor) tool x y :time time))

(defun inject-tablet-tool-pressure (compositor tool pressure &key time)
  "Send TOOL's normalized PRESSURE (0..65535); return how many heard it."
  (srv:send-tablet-tool-pressure (compositor-seat compositor)
                                 tool pressure :time time))

(defun inject-tablet-tool-distance (compositor tool distance &key time)
  "Send TOOL's normalized DISTANCE (0..65535); return how many heard it."
  (srv:send-tablet-tool-distance (compositor-seat compositor)
                                 tool distance :time time))

(defun inject-tablet-tool-tilt (compositor tool x y &key time)
  "Send TOOL's tilt (X, Y) in degrees; return how many heard it."
  (srv:send-tablet-tool-tilt (compositor-seat compositor) tool x y :time time))

(defun inject-tablet-tool-rotation (compositor tool degrees &key time)
  "Send TOOL's clockwise DEGREES rotation; return how many heard it."
  (srv:send-tablet-tool-rotation (compositor-seat compositor)
                                  tool degrees :time time))

(defun inject-tablet-tool-slider (compositor tool position &key time)
  "Send TOOL's SLIDER POSITION (-65535..65535); return how many heard it."
  (srv:send-tablet-tool-slider (compositor-seat compositor)
                               tool position :time time))

(defun inject-tablet-tool-wheel (compositor tool degrees clicks &key time)
  "Send TOOL's wheel delta DEGREES and CLICKS; return how many heard it."
  (srv:send-tablet-tool-wheel (compositor-seat compositor)
                              tool degrees clicks :time time))

(defun inject-tablet-tool-down (compositor tool &key time)
  "Send TOOL's tip-down and return its serial, or NIL out of proximity."
  (srv:send-tablet-tool-down (compositor-seat compositor) tool :time time))

(defun inject-tablet-tool-up (compositor tool &key time)
  "Send TOOL's tip-up and return its serial, or NIL out of proximity."
  (srv:send-tablet-tool-up (compositor-seat compositor) tool :time time))

(defun inject-tablet-tool-button (compositor tool button state &key time)
  "Send TOOL button press/release; return its serial or NIL."
  (srv:send-tablet-tool-button (compositor-seat compositor)
                               tool button state :time time))

(defun inject-tablet-tool-frame (compositor tool &key time)
  "End a TOOL event group with frame at TIME; return how many heard it."
  (srv:send-tablet-tool-frame (compositor-seat compositor) tool :time time))

(defun inject-tablet-pad-enter (compositor pad surface tablet &key time)
  "Focus PAD on SURFACE with TABLET and return the serial or NIL."
  (srv:send-tablet-pad-enter (compositor-seat compositor)
                             pad surface tablet :time time))

(defun inject-tablet-pad-leave (compositor pad)
  "Unfocus PAD from its focused resources and return how many left."
  (srv:send-tablet-pad-leave (compositor-seat compositor) pad))

(defun inject-tablet-pad-button (compositor pad button state &key time)
  "Send PAD button press/release to focused resources; return the count."
  (srv:send-tablet-pad-button (compositor-seat compositor)
                              pad button state :time time))

(defun inject-tablet-pad-ring (compositor pad index angle &key source time)
  "Send a ring angle on pad ring INDEX; return how many heard it."
  (srv:send-tablet-pad-ring (compositor-seat compositor)
                            pad index angle :source source :time time))

(defun inject-tablet-pad-ring-stop (compositor pad index &key source time)
  "Send a ring stop on pad ring INDEX; return how many heard it."
  (srv:send-tablet-pad-ring-stop (compositor-seat compositor)
                                 pad index :source source :time time))

(defun inject-tablet-pad-strip (compositor pad index position &key source time)
  "Send a strip position on pad strip INDEX; return how many heard it."
  (srv:send-tablet-pad-strip (compositor-seat compositor)
                             pad index position :source source :time time))

(defun inject-tablet-pad-strip-stop (compositor pad index &key source time)
  "Send a strip stop on pad strip INDEX; return how many heard it."
  (srv:send-tablet-pad-strip-stop (compositor-seat compositor)
                                  pad index :source source :time time))

(defun inject-tablet-pad-dial (compositor pad index value120 &key time)
  "Send a dial delta of VALUE120 on pad dial INDEX; return how many heard it."
  (srv:send-tablet-pad-dial (compositor-seat compositor)
                            pad index value120 :time time))

(defun inject-tablet-pad-mode-switch (compositor pad group-index mode &key time)
  "Switch group GROUP-INDEX of PAD to MODE; return the serial or NIL."
  (srv:send-tablet-pad-mode-switch (compositor-seat compositor)
                                   pad group-index mode :time time))

;;; ---------------------------------------------------------------------------
;;; libinput events into the same seam
;;; ---------------------------------------------------------------------------
;;
;; A real tablet device announces itself through LIBINPUT_EVENT_DEVICE_ADDED;
;; its tools appear when the first event names one; its pad's groups come from
;; the device description.  There is no pointer position for a pen, so proximity
;; goes to the surface that currently has pointer focus, or keyboard focus when
;; the pointer is over no client surface: that is the framework's focus policy
;; until a compositor provides a tablet-to-output mapping of its own.

(defun tablet-focus-surface (compositor)
  "The surface a tablet tool's proximity should go to, or NIL.

The pointer-focused surface is preferred because it is the one under the
cursor; keyboard focus is the fallback when the pointer is outside every
client surface."
  (let ((seat (compositor-seat compositor)))
    (or (srv:seat-pointer-focus seat)
        (srv:seat-keyboard-focus seat))))

(defun tablet-device-path (device-info)
  "The device path announced for DEVICE-INFO, or NIL without a sysname."
  (let ((sysname (getf device-info :sysname)))
    (and (stringp sysname)
         (plusp (length sysname))
         (list (format nil "/dev/input/~A" sysname)))))

(defun ensure-tablet-device (compositor seat device-info)
  "Return the physical tablet record for libinput's DEVICE-INFO, creating it.

DEVICE-INFO is the plist a device-added event carried; a device with no
tablet-tool capability returns NIL, because there is no tablet to announce."
  (let* ((sysname (getf device-info :sysname))
         (existing (and sysname
                        (gethash sysname (compositor-tablet-devices compositor)))))
    (or existing
        (when (member :tablet-tool (getf device-info :caps))
          (let ((tablet (srv:add-tablet-device
                         seat
                         :name (or (getf device-info :name) "")
                         :vid (getf device-info :vendor)
                         :pid (getf device-info :product)
                         :paths (tablet-device-path device-info)
                         :bustype (getf device-info :bustype))))
            (when sysname
              (setf (gethash sysname (compositor-tablet-devices compositor))
                    tablet))
            tablet)))))

(defun ensure-tablet-pad (compositor seat device-info)
  "Return the physical pad record for libinput's DEVICE-INFO, creating it.

The pad description comes from the :TABLET-PAD plist device-info built; a
device without the pad capability returns NIL.  The pad is attached to the
device's tablet when the same sysname has one, otherwise to the seat's first
tablet, which is the common Wacom case of a pad node without its own tablet."
  (let* ((sysname (getf device-info :sysname))
         (existing (and sysname
                        (gethash sysname (compositor-tablet-pads compositor))))
         (pad-info (getf device-info :tablet-pad)))
    (or existing
        (when (and (member :tablet-pad (getf device-info :caps)) pad-info)
          (let* ((tablet (or (and sysname
                                  (gethash sysname
                                           (compositor-tablet-devices compositor)))
                             (first (srv:seat-tablets seat))))
                 (pad (srv:add-tablet-pad-device
                       seat
                       :path (or (first (tablet-device-path device-info)) "")
                       :buttons (getf pad-info :buttons)
                       :groups (getf pad-info :groups)
                       :tablet tablet)))
            (when sysname
              (setf (gethash sysname (compositor-tablet-pads compositor)) pad))
            (loop for spec in (srv:tablet-pad-device-groups pad)
                  for index from 0
                  do (setf (gethash (cons pad index)
                                    (compositor-tablet-pad-modes compositor))
                           (getf spec :mode)))
            pad)))))

(defun ensure-tablet-tool (compositor seat tool-info sysname)
  "Return the physical tool record for libinput's TOOL-INFO, creating it.

TOOL-INFO's :KEY is libinput's tool pointer address, which identifies the
physical tool across events; the value stored beside the record keeps the
sysname so removing its device can remove the tool too.  A totem has no
tablet-v2 tool type and is announced as :pen, the nearest protocol kind."
  (let* ((key (getf tool-info :key))
         (entry (and key (gethash key (compositor-tablet-tools compositor))))
         (tool (car entry)))
    (or tool
        (let* ((raw-type (getf tool-info :tool-type))
               (tool-type (if (or (null raw-type) (eq raw-type :totem))
                              :pen
                              raw-type))
               (tool (srv:add-tablet-tool-device
                      seat
                      :name (or (getf tool-info :name) "")
                      :tool-type tool-type
                      :hardware-serial (getf tool-info :hardware-serial)
                      :hardware-id (getf tool-info :hardware-id)
                      :capabilities (getf tool-info :capabilities))))
          (when key
            (setf (gethash key (compositor-tablet-tools compositor))
                  (cons tool sysname)))
          tool))))

(defun send-tablet-tool-payload-axes (seat tool payload)
  "Send every axis present in PAYLOAD's libinput tool event to TOOL.

PAYLOAD comes from CF.BACKEND.LIBINPUT's tablet-tool decoder: x/y are already
transformed to output pixels, pressure and distance are 0..1 doubles, tilt and
rotation are degrees, slider is -1..1 and wheel carries degrees and clicks."
  (when (getf payload :x)
    (srv:send-tablet-tool-motion seat tool
                                 (getf payload :x) (getf payload :y)))
  (when (getf payload :pressure)
    (srv:send-tablet-tool-pressure seat tool
                                   (tablet-unit-axis (getf payload :pressure))))
  (when (getf payload :distance)
    (srv:send-tablet-tool-distance seat tool
                                   (tablet-unit-axis (getf payload :distance))))
  (when (getf payload :tilt-x)
    (srv:send-tablet-tool-tilt seat tool
                               (getf payload :tilt-x)
                               (getf payload :tilt-y)))
  (when (getf payload :rotation)
    (srv:send-tablet-tool-rotation seat tool (getf payload :rotation)))
  (when (getf payload :slider)
    (srv:send-tablet-tool-slider seat tool
                                 (tablet-signed-unit-axis
                                  (getf payload :slider))))
  (when (getf payload :wheel-degrees)
    (srv:send-tablet-tool-wheel seat tool
                                (getf payload :wheel-degrees)
                                (or (getf payload :wheel-clicks) 0)))
  nil)

(defun handle-tablet-tool-event (compositor seat payload)
  "Translate one libinput tablet-tool PAYLOAD into tablet-v2 events.

A new device or tool is announced first, so a client that was listening gets
its tablet_added or tool_added sequence before the event naming it.  Proximity
goes to the current focus surface; axis, tip and button events follow the
protocol's grouping with a frame after each libinput event."
  (let* ((device-info (getf payload :device))
         (sysname (getf device-info :sysname))
         (tablet (ensure-tablet-device compositor seat device-info))
         (tool (ensure-tablet-tool compositor seat
                                   (getf payload :tool) sysname))
         (time (getf payload :time))
         (event (getf payload :event)))
    (when tool
      (case event
        (:proximity
         (if (eq (getf payload :proximity) :in)
             (let ((surface (tablet-focus-surface compositor)))
               (when (and surface tablet)
                 (srv:send-tablet-tool-proximity-in seat tool surface tablet
                                                    :time time)
                 (send-tablet-tool-payload-axes seat tool payload)
                 (srv:send-tablet-tool-frame seat tool :time time)))
             (progn
               (srv:send-tablet-tool-proximity-out seat tool :time time)
               (srv:send-tablet-tool-frame seat tool :time time))))
        (:axis
         (send-tablet-tool-payload-axes seat tool payload)
         (srv:send-tablet-tool-frame seat tool :time time))
        (:tip
         (ecase (getf payload :tip)
           (:down (srv:send-tablet-tool-down seat tool :time time))
           (:up (srv:send-tablet-tool-up seat tool :time time)))
         (send-tablet-tool-payload-axes seat tool payload)
         (srv:send-tablet-tool-frame seat tool :time time))
        (:button
         (srv:send-tablet-tool-button seat tool
                                      (getf payload :button)
                                      (getf payload :button-state)
                                      :time time)
         (srv:send-tablet-tool-frame seat tool :time time)))))
  nil)

(defun pad-focused-on-p (pad surface)
  "True when one of PAD's live resources is focused on SURFACE."
  (some (lambda (resource)
          (and (not (srv:resource-destroyed-p resource))
               (eq surface (srv:zwp-tablet-pad-v2-focus-surface resource))))
        (srv:tablet-pad-device-resources pad)))

(defun handle-tablet-pad-event (compositor seat payload)
  "Translate one libinput tablet-pad PAYLOAD into tablet-v2 events.

The pad is focused lazily on the current tablet focus surface when it is not
focused there already, which gives real hardware a focus without a separate
tablet-pad focus policy.  Mode changes are sent once per change, and a pad key
(which tablet-v2 has no event for) is ignored."
  (let* ((device-info (getf payload :device))
         (pad (ensure-tablet-pad compositor seat device-info))
         (time (getf payload :time))
         (surface (tablet-focus-surface compositor))
         (event (getf payload :event)))
    (when pad
      (when (and surface (not (pad-focused-on-p pad surface)))
        (let ((tablet (or (srv:tablet-pad-device-tablet pad)
                          (first (srv:seat-tablets seat)))))
          (srv:send-tablet-pad-enter seat pad surface tablet :time time)))
      (let ((mode (getf payload :mode))
            (group-index (getf payload :mode-group)))
        (when (and mode (integerp group-index))
          (let ((key (cons pad group-index))
                (modes (compositor-tablet-pad-modes compositor)))
            (unless (eql mode (gethash key modes))
              (setf (gethash key modes) mode)
              (srv:send-tablet-pad-mode-switch seat pad group-index mode
                                                 :time time)))))
      (case event
        (:button
         (srv:send-tablet-pad-button seat pad
                                     (getf payload :button)
                                     (getf payload :button-state)
                                     :time time))
        (:ring
         (srv:send-tablet-pad-ring
          seat pad (getf payload :ring-number)
          (tablet-unit-axis (getf payload :ring-position))
          :source (getf payload :ring-source) :time time))
        (:strip
         (srv:send-tablet-pad-strip
          seat pad (getf payload :strip-number)
          (tablet-unit-axis (getf payload :strip-position))
          :source (getf payload :strip-source) :time time))
        (:dial
         (srv:send-tablet-pad-dial
          seat pad (getf payload :dial-number)
          (round (getf payload :dial-delta))
          :time time))
        (:key
         ;; tablet-v2 v2 has no pad-key event; libinput's semantic keys are
         ;; compositor shortcuts, not something this protocol can transmit.
         nil))))
  nil)

(defun handle-tablet-device-added (compositor seat device-info)
  "Announce a libinput device's tablet and pad halves, if it has them."
  (ensure-tablet-device compositor seat device-info)
  (ensure-tablet-pad compositor seat device-info)
  nil)

(defun handle-tablet-device-removed (compositor seat device-info)
  "Remove the physical tablet, pad and tools libinput just removed.

Tools are removed with the device whose events first named them; removing the
device's pad and tablet first sends leave/removed before the tool's own
proximity_out/removed, which mirrors a physical unplug."
  (declare (ignore seat))
  (let ((sysname (getf device-info :sysname))
        (pads (compositor-tablet-pads compositor))
        (devices (compositor-tablet-devices compositor))
        (tools (compositor-tablet-tools compositor)))
    (when sysname
      (let ((pad (gethash sysname pads)))
        (when pad
          (srv:remove-tablet-pad-device pad)
          (remhash sysname pads)))
      (let ((tool-keys '()))
        (maphash (lambda (key entry)
                   (when (equal sysname (cdr entry))
                     (push key tool-keys)))
                 tools)
        (dolist (key tool-keys)
          (let ((entry (gethash key tools)))
            (when entry
              (srv:remove-tablet-tool-device (car entry))
              (remhash key tools)))))
      (let ((tablet (gethash sysname devices)))
        (when tablet
          (srv:remove-tablet-device tablet)
          (remhash sysname devices)))))
  nil)

(defun handle-tablet-input (compositor kind payload)
  "Feed one libinput tablet KIND and PAYLOAD to COMPOSITOR.

KIND is :DEVICE-ADDED, :DEVICE-REMOVED, :TABLET-TOOL or :TABLET-PAD, the sink
kinds CF.BACKEND.LIBINPUT's decoder uses for tablet devices.  Returns NIL."
  (let ((seat (compositor-seat compositor)))
    (when seat
      (case kind
        (:device-added (handle-tablet-device-added compositor seat payload))
        (:device-removed (handle-tablet-device-removed compositor seat payload))
        (:tablet-tool (handle-tablet-tool-event compositor seat payload))
        (:tablet-pad (handle-tablet-pad-event compositor seat payload))
        (t nil))))
  nil)
