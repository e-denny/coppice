;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; color-management version 3 on the server side: wp_color_manager_v1, the
;;;; output and surface handles, image descriptions and the parametric creator.
;;;;
;;;; An image description is an immutable value: primaries, transfer function,
;;;; luminance range, target volume and optional CTA-861 light metadata.  A
;;;; client can create one parametrically or pick a predefined Windows encoding;
;;;; it can query an output's description and attach one to a surface.  The
;;;; description attached to a surface is double-buffered with the surface's
;;;; other state and becomes current at wl_surface.commit.
;;;;
;;;; What the compositor *does* with two descriptions -- how it turns a pixel
;;;; from the surface's encoding into the output's -- is rendering policy and
;;;; lives in cf.render.  This file owns the protocol state machine, the value
;;;; type both sides share, and the hooks (COLOR-OUTPUT-DESCRIPTION,
;;;; SURFACE-PREFERRED-IMAGE-DESCRIPTION) that a compositor answers.

(in-package #:wayland.server)

(defconstant +color-management-version+ 3
  "The newest wp_color_manager_v1 version implemented.

Version 2 added get_image_description, ready2/preferred_changed2 and
compound_power_2_4; version 3 added create_windows_bt2100.  All of them are
implemented, so version 3 promises nothing that is not delivered.")

;;; ---------------------------------------------------------------------------
;;; Named primaries and transfer functions
;;; ---------------------------------------------------------------------------
;;
;; The protocol names well-known RGB spaces and transfer curves by enum value.
;; The compositor needs the actual chromaticities and curve parameters, so these
;; tables are the one place a name becomes numbers.  Coordinates are in the
;; protocol's units (CIE 1931 xy multiplied by one million) so they round-trip
;; through wp_image_description_info_v1 without a second conversion.

(defparameter +color-primaries-table+
  (list (list :srgb +wp-color-manager-v1-primaries-srgb+
              '(640000 330000 300000 600000 150000 60000 312700 329000))
        (list :pal-m +wp-color-manager-v1-primaries-pal-m+
              '(640000 330000 210000 710000 150000 60000 310100 316200))
        (list :pal +wp-color-manager-v1-primaries-pal+
              '(640000 330000 290000 600000 150000 60000 312700 329000))
        (list :ntsc +wp-color-manager-v1-primaries-ntsc+
              '(670000 330000 210000 710000 140000 80000 310100 316200))
        (list :generic-film +wp-color-manager-v1-primaries-generic-film+
              '(681000 319000 243000 692000 145000 59000 310100 316200))
        (list :bt2020 +wp-color-manager-v1-primaries-bt2020+
              '(708000 292000 170000 797000 131000 46000 312700 329000))
        (list :cie1931-xyz +wp-color-manager-v1-primaries-cie1931-xyz+
              '(1000000 0 0 1000000 0 0 333333 333333))
        (list :dci-p3 +wp-color-manager-v1-primaries-dci-p3+
              '(680000 320000 265000 690000 150000 60000 314000 351000))
        (list :display-p3 +wp-color-manager-v1-primaries-display-p3+
              '(680000 320000 265000 690000 150000 60000 312700 329000))
        (list :adobe-rgb +wp-color-manager-v1-primaries-adobe-rgb+
              '(640000 330000 210000 710000 150000 60000 312700 329000)))
  "Named primary sets: (NAME WIRE-VALUE COORDS), COORDS in protocol units.")

(defparameter +color-transfer-table+
  (list (list :bt1886 +wp-color-manager-v1-transfer-function-bt1886+ 1)
        (list :gamma22 +wp-color-manager-v1-transfer-function-gamma22+ 1)
        (list :gamma28 +wp-color-manager-v1-transfer-function-gamma28+ 1)
        (list :ext-linear +wp-color-manager-v1-transfer-function-ext-linear+ 1)
        (list :st2084-pq +wp-color-manager-v1-transfer-function-st2084-pq+ 1)
        (list :hlg +wp-color-manager-v1-transfer-function-hlg+ 1)
        (list :compound-power-2-4
              +wp-color-manager-v1-transfer-function-compound-power-2-4+ 2))
  "Supported named transfer functions: (NAME WIRE-VALUE SINCE-VERSION).")

(defun color-primaries-coords (name)
  "The eight chromaticity integers for named primaries NAME, or NIL if unknown."
  (let ((entry (assoc name +color-primaries-table+)))
    (and entry (copy-list (third entry)))))

(defun color-primaries-value (name)
  "The wp_color_manager_v1.primaries wire value for keyword NAME, or NIL."
  (second (assoc name +color-primaries-table+)))

(defun color-primaries-keyword (value)
  "The keyword naming VALUE's wire number, or NIL."
  (car (find value +color-primaries-table+ :key #'second)))

(defun color-transfer-value (name)
  "The transfer_function wire value for NAME, or NIL."
  (second (assoc name +color-transfer-table+)))

(defun color-transfer-keyword (value)
  "The keyword for transfer_function VALUE, or NIL."
  (car (find value +color-transfer-table+ :key #'second)))

(defun supported-transfer-names (version)
  "The supported transfer functions a client bound at VERSION may name."
  (loop for (name nil since) in +color-transfer-table+
        when (<= since version)
          collect name))

(defun supported-primary-names ()
  "The named primary sets the parametric creator accepts."
  (mapcar #'first +color-primaries-table+))

(defun default-luminances-for-transfer (transfer-name)
  "Default (MIN-LUM MAX-LUM REFERENCE-LUM) for a parametric description.

MIN-LUM is cd/m2 * 10000, MAX-LUM and REFERENCE-LUM are cd/m2.  Named
luminances that the protocol defines for a transfer function override the
generic sRGB defaults of 0.2 / 80 / 80."
  (case transfer-name
    (:bt1886 (values 100 100 100))
    (:st2084-pq (values 50 10000 203))
    (:hlg (values 50 1000 203))
    (otherwise (values 2000 80 80))))

;;; ---------------------------------------------------------------------------
;;; The colour description value
;;; ---------------------------------------------------------------------------

(defvar *color-image-description-next-id* 0
  "The next 64-bit identity for an image description record.

The protocol forbids recycling an identity, so one process-wide counter is simplest
and cannot collide across clients; identity zero is reserved and never issued.")

(defun allocate-color-description-identity ()
  "Return a fresh non-zero 64-bit image-description identity."
  (let ((id (incf *color-image-description-next-id*)))
    (if (<= id #xFFFFFFFFFFFFFFFF)
        id
        (error "image description identity space exhausted"))))

(defstruct (color-description
            (:constructor %make-color-description
                (&key identity kind primaries primaries-name
                      transfer-name transfer-power
                      min-lum max-lum reference-lum
                      target-primaries target-min-lum target-max-lum
                      max-cll max-fall)))
  "An immutable colour-space description (wp_image_description_v1's value).

PRIMARIES and TARGET-PRIMARIES are eight integers (r-x r-y g-x g-y b-x b-y w-x w-y)
in CIE 1931 xy times one million.  TRANSFER is either a named keyword in
TRANSFER-NAME or an exponent times 10000 in TRANSFER-POWER.  Luminances and
MAX-CLL/MAX-FALL use the protocol's units so information events round-trip
exactly.  KIND distinguishes the two predefined Windows encodings whose signal
scaling is not the generic reference-white anchoring."
  identity
  kind
  primaries
  primaries-name
  transfer-name
  transfer-power
  min-lum
  max-lum
  reference-lum
  target-primaries
  target-min-lum
  target-max-lum
  max-cll
  max-fall)

(defun make-color-description (&key (kind :parametric)
                                    (primaries (color-primaries-coords :srgb))
                                    (primaries-name :srgb)
                                    (transfer-name :compound-power-2-4)
                                    transfer-power
                                    (min-lum 2000) (max-lum 80) (reference-lum 80)
                                    target-primaries
                                    (target-min-lum min-lum)
                                    (target-max-lum max-lum)
                                    max-cll max-fall)
  "Make a colour description, filling the target volume from the primary volume.

The target volume defaults to the primary volume, as the protocol says for an
unset mastering display.  The returned structure carries a fresh identity."
  (%make-color-description
   :identity (allocate-color-description-identity)
   :kind kind
   :primaries (copy-list primaries)
   :primaries-name primaries-name
   :transfer-name transfer-name
   :transfer-power transfer-power
   :min-lum min-lum :max-lum max-lum :reference-lum reference-lum
   :target-primaries (copy-list (or target-primaries primaries))
   :target-min-lum target-min-lum :target-max-lum target-max-lum
   :max-cll max-cll :max-fall max-fall))

(defun color-description-equal-p (a b)
  "True when descriptions A and B encode the same colourimetry.

Identity is deliberately not compared: a new protocol object may wrap an equal
record, and the output cache uses this to decide whether the description changed."
  (and (eq (color-description-kind a) (color-description-kind b))
       (equal (color-description-primaries a) (color-description-primaries b))
       (eq (color-description-primaries-name a) (color-description-primaries-name b))
       (eq (color-description-transfer-name a) (color-description-transfer-name b))
       (equal (color-description-transfer-power a) (color-description-transfer-power b))
       (= (color-description-min-lum a) (color-description-min-lum b))
       (= (color-description-max-lum a) (color-description-max-lum b))
       (= (color-description-reference-lum a) (color-description-reference-lum b))
       (equal (color-description-target-primaries a)
              (color-description-target-primaries b))
       (= (color-description-target-min-lum a) (color-description-target-min-lum b))
       (= (color-description-target-max-lum a) (color-description-target-max-lum b))
       (equal (color-description-max-cll a) (color-description-max-cll b))
       (equal (color-description-max-fall a) (color-description-max-fall b))))

(defparameter *srgb-color-description*
  (make-color-description :kind :srgb
                          :primaries (color-primaries-coords :srgb)
                          :primaries-name :srgb
                          :transfer-name :compound-power-2-4
                          :min-lum 2000 :max-lum 80 :reference-lum 80)
  "The default SDR output description: BT.709 primaries and the sRGB encoding.

The protocol's own sRGB parametric defaults are 0.2/80/80 cd/m2; the sRGB
transfer curve is compound_power_2_4 (the modern non-deprecated name).")

(defparameter *windows-scrgb-description*
  (make-color-description :kind :windows-scrgb
                          :primaries (color-primaries-coords :srgb)
                          :primaries-name :srgb
                          :transfer-name :ext-linear
                          :min-lum 0 :max-lum 10000 :reference-lum 203)
  "Windows-scRGB: BT.709 primaries, extended linear, signal 1.0 = 80 cd/m2.")

(defparameter *windows-bt2100-description*
  (make-color-description :kind :windows-bt2100
                          :primaries (color-primaries-coords :bt2020)
                          :primaries-name :bt2020
                          :transfer-name :st2084-pq
                          :min-lum 0 :max-lum 10000 :reference-lum 203)
  "Windows-BT.2100: BT.2020 primaries and the PQ transfer function.")

(defun color-description-srgb ()
  "The default SDR description (BT.709/sRGB, 80 cd/m2 reference white)."
  *srgb-color-description*)

(defun color-description-windows-scrgb ()
  "The predefined Windows-scRGB description."
  *windows-scrgb-description*)

(defun color-description-windows-bt2100 ()
  "The predefined Windows-BT.2100 description."
  *windows-bt2100-description*)

(defun color-description-requires-version-2-p (description)
  "True when DESCRIPTION uses a feature only interface version 2 can express."
  (eq (color-description-transfer-name description) :compound-power-2-4))

;;; ---------------------------------------------------------------------------
;;; What a compositor answers
;;; ---------------------------------------------------------------------------

(defgeneric color-output-key (output)
  (:documentation
   "The stable identity of the output behind wl_output resource OUTPUT.

A wl_output resource is per-client and can be destroyed while a colour output
object survives; a framework maps this to its own output state.  The default
is the resource itself, which is enough for a server with no framework output.")
  (:method ((output output))
    output))

(defgeneric color-output-description (key)
  (:documentation
   "KEY's current colour description, as a COLOR-DESCRIPTION.

A transport-only server answers the sRGB default; a compositor with an output
model returns that output's description.")
  (:method (key)
    (declare (ignore key))
    *srgb-color-description*))

(defgeneric color-output-live-p (key)
  (:documentation
   "True while the output KEY names still exists.

A colour output object becomes inert when the compositor removes its output
global; the framework overrides this to ask its output list.")
  (:method (key)
    (declare (ignore key))
    t))

(defgeneric surface-color-output-key (surface)
  (:documentation
   "The key of the output SURFACE currently belongs to, or NIL when unknown.

Used to avoid telling a surface on another output that its preferred encoding
changed when a different output changed.  The default is NIL, meaning \"not
known here\", so a transport-only server notifies every feedback.")
  (:method (surface)
    (declare (ignore surface))
    nil))

(defgeneric surface-preferred-image-description (surface)
  (:documentation
   "The image description the compositor prefers for SURFACE's content.

It is normally the description of the output the surface is on, so a client that
can draw straight into the output's encoding avoids a conversion.  The default
for a bare server is the sRGB description.")
  (:method (surface)
    (declare (ignore surface))
    *srgb-color-description*))

;;; ---------------------------------------------------------------------------
;;; The global
;;; ---------------------------------------------------------------------------

(defun add-color-management-global (display &key (version +color-management-version+))
  "Register wp_color_manager_v1 on DISPLAY and return the GLOBAL.

VERSION is advertised to clients.  Bind sends the rendering intents, features,
named transfer functions and named primaries this implementation supports,
ending with done."
  (add-global display
              :interface "wp_color_manager_v1"
              :version version
              :resource-class 'wp-color-manager-v1
              :bind (lambda (resource)
                      (let ((bound (resource-version resource)))
                        (wp-color-manager-v1.supported-intent
                         resource +wp-color-manager-v1-render-intent-perceptual+)
                        (dolist (feature (supported-color-features bound))
                          (wp-color-manager-v1.supported-feature resource feature))
                        (dolist (tf (supported-transfer-names bound))
                          (wp-color-manager-v1.supported-tf-named
                           resource (color-transfer-value tf)))
                        (dolist (primaries (supported-primary-names))
                          (wp-color-manager-v1.supported-primaries-named
                           resource (color-primaries-value primaries)))
                        (wp-color-manager-v1.done resource)))))

(defun supported-color-features (version)
  "The wp_color_manager_v1.feature values supported at VERSION."
  (append (list +wp-color-manager-v1-feature-parametric+
                +wp-color-manager-v1-feature-set-primaries+
                +wp-color-manager-v1-feature-set-tf-power+
                +wp-color-manager-v1-feature-set-luminances+
                +wp-color-manager-v1-feature-set-mastering-display-primaries+
                +wp-color-manager-v1-feature-windows-scrgb+)
          (when (>= version 3)
            (list +wp-color-manager-v1-feature-windows-bt2100+))))

;;; ---------------------------------------------------------------------------
;;; Helpers: descriptions, ready/failed, records
;;; ---------------------------------------------------------------------------

(defun send-image-description-ready (object)
  "Send OBJECT's ready (or ready2) event and mark it ready."
  (let ((identity (color-description-identity
                   (wp-image-description-v1-record object))))
    (if (>= (resource-version object) 2)
        (wp-image-description-v1.ready2 object
                                        (ldb (byte 32 32) identity)
                                        (ldb (byte 32 0) identity))
        (wp-image-description-v1.ready object (ldb (byte 32 0) identity)))
    (setf (wp-image-description-v1-ready-p object) t))
  object)

(defun send-image-description-failed (object cause message)
  "Send OBJECT's failed event with CAUSE and MESSAGE and mark it failed."
  (wp-image-description-v1.failed object cause message)
  (setf (wp-image-description-v1-failed-p object) t)
  object)

(defun make-image-description-object (client version description
                                      &key allow-information-p)
  "Create a wp_image_description_v1 resource wrapping DESCRIPTION.

The object is marked ready and the ready event is sent before returning.  When
DESCRIPTION needs protocol version 2 and VERSION is 1, the failed event with
low_version is sent instead."
  (let ((object (allocate-resource
                 client
                 (resolve-interface "wp_image_description_v1")
                 :version version
                 :class 'wp-image-description-v1)))
    (setf (wp-image-description-v1-record object) description
          (wp-image-description-v1-allow-information-p object)
          (and allow-information-p t))
    (if (and (< version 2)
             (color-description-requires-version-2-p description))
        (send-image-description-failed
         object +wp-image-description-v1-cause-low-version+
         "this description needs a version 2 client")
        (send-image-description-ready object))
    object))

(defun current-color-output-record (display key)
  "Display DISPLAY's cached description record for output KEY.

The cache keeps a stable identity for an unchanged description, and makes a new
record (with a new identity) the first time the output reports a different one."
  (let* ((description (color-output-description key))
         (table (display-color-output-records display))
         (cached (gethash key table)))
    (if (and cached (color-description-equal-p cached description))
        cached
        (let ((record (if (color-description-p description)
                          description
                          *srgb-color-description*)))
          (setf (gethash key table) record)))))

(defun output-key-live-p (key)
  "True when KEY still names an output that has not been removed."
  (color-output-live-p key))

;;; ---------------------------------------------------------------------------
;;; The manager
;;; ---------------------------------------------------------------------------

(defmethod wp-color-manager-v1.destroy ((manager wp-color-manager-v1))
  "Destroy MANAGER; every object it made stays alive, as the spec says."
  (destroy-resource manager))

(defmethod wp-color-manager-v1.get-output ((manager wp-color-manager-v1) output)
  "Create a colour-management handle for wl_output OUTPUT."
  (let ((client (resource-client manager)))
    (unless (and (typep output 'output)
                 (eq client (resource-client output)))
      (protocol-error client (resource-id manager) +error-invalid-object+
                      "get_output needs a wl_output from this connection"))
    (let ((object (allocate-resource
                   client
                   (resolve-interface "wp_color_management_output_v1")
                   :version (resource-version manager)
                   :class 'wp-color-management-output-v1
                   :destroy-function #'destroy-color-output)))
      (setf (wp-color-management-output-v1-key object) (color-output-key output)
            (wp-color-management-output-v1-output object) output)
      (push object (display-color-outputs (client-display client)))
      (log-message :debug "client ~D: color output ~D for wl_output ~D"
                   (client-id client) (resource-id object) (resource-id output))
      object)))

(defmethod wp-color-manager-v1.get-surface ((manager wp-color-manager-v1) surface)
  "Create a colour-management handle for wl_surface SURFACE."
  (let ((client (resource-client manager)))
    (unless (and (typep surface 'surface)
                 (eq client (resource-client surface)))
      (protocol-error client (resource-id manager) +error-invalid-object+
                      "get_surface needs a wl_surface from this connection"))
    (let ((existing (surface-color-surface surface)))
      (when (and existing (not (resource-destroyed-p existing)))
        (protocol-error client (resource-id manager)
                        +wp-color-manager-v1-error-surface-exists+
                        "wl_surface ~D already has color management object ~D"
                        (resource-id surface) (resource-id existing))))
    (let ((object (allocate-resource
                   client
                   (resolve-interface "wp_color_management_surface_v1")
                   :version (resource-version manager)
                   :class 'wp-color-management-surface-v1
                   :destroy-function #'destroy-color-surface-handle)))
      (setf (wp-color-management-surface-v1-surface object) surface
            (surface-color-surface surface) object)
      (log-message :debug "client ~D: color surface ~D for wl_surface ~D"
                   (client-id client) (resource-id object) (resource-id surface))
      object)))

(defmethod wp-color-manager-v1.get-surface-feedback ((manager wp-color-manager-v1)
                                                    surface)
  "Create a feedback object asking for SURFACE's preferred description."
  (let ((client (resource-client manager)))
    (unless (and (typep surface 'surface)
                 (eq client (resource-client surface)))
      (protocol-error client (resource-id manager) +error-invalid-object+
                      "get_surface_feedback needs a wl_surface from this connection"))
    (let ((object (allocate-resource
                   client
                   (resolve-interface "wp_color_management_surface_feedback_v1")
                   :version (resource-version manager)
                   :class 'wp-color-management-surface-feedback-v1
                   :destroy-function #'destroy-color-feedback)))
      (setf (wp-color-management-surface-feedback-v1-surface object) surface)
      (setf (surface-color-feedbacks surface)
            (append (surface-color-feedbacks surface) (list object)))
      (pushnew surface (display-color-feedback-surfaces
                        (client-display client))
               :test #'eq)
      (log-message :debug "client ~D: color feedback ~D for wl_surface ~D"
                   (client-id client) (resource-id object) (resource-id surface))
      object)))

(defmethod wp-color-manager-v1.create-icc-creator ((manager wp-color-manager-v1))
  "Refuse an ICC creator: this compositor advertises no ICC support.

The request exists in every version, so it cannot be omitted; the protocol's
answer when the icc_v2_v4 feature is not advertised is unsupported_feature."
  (protocol-error (resource-client manager) (resource-id manager)
                  +wp-color-manager-v1-error-unsupported-feature+
                  "ICC image descriptions are not supported"))

(defmethod wp-color-manager-v1.create-parametric-creator
    ((manager wp-color-manager-v1))
  "Create a parametric image-description creator."
  (allocate-resource (resource-client manager)
                     (resolve-interface "wp_image_description_creator_params_v1")
                     :version (resource-version manager)
                     :class 'wp-image-description-creator-params-v1))

(defmethod wp-color-manager-v1.create-windows-scrgb ((manager wp-color-manager-v1))
  "Create the predefined Windows-scRGB image description."
  (make-image-description-object (resource-client manager)
                                 (resource-version manager)
                                 *windows-scrgb-description*))

(defmethod wp-color-manager-v1.create-windows-bt2100 ((manager wp-color-manager-v1))
  "Create the predefined Windows-BT.2100 image description."
  (let ((client (resource-client manager)))
    (unless (member +wp-color-manager-v1-feature-windows-bt2100+
                    (supported-color-features (resource-version manager)))
      (protocol-error client (resource-id manager)
                      +wp-color-manager-v1-error-unsupported-feature+
                      "windows_bt2100 is not supported at version ~D"
                      (resource-version manager)))
    (make-image-description-object client
                                   (resource-version manager)
                                   *windows-bt2100-description*)))

(defmethod wp-color-manager-v1.get-image-description
    ((manager wp-color-manager-v1) reference)
  "Create a new description object from another protocol's reference."
  (let ((client (resource-client manager)))
    (unless (and (typep reference 'wp-image-description-reference-v1)
                 (eq client (resource-client reference)))
      (protocol-error client (resource-id manager) +error-invalid-object+
                      "get_image_description needs an image-description reference from this connection"))
    (let ((record (wp-image-description-reference-v1-record reference)))
      (unless record
        (protocol-error client (resource-id manager) +error-invalid-object+
                        "the reference names no image description"))
      (make-image-description-object
       client (resource-version manager) record
       :allow-information-p
       (wp-image-description-reference-v1-allow-information-p reference)))))

;;; ---------------------------------------------------------------------------
;;; Output handle
;;; ---------------------------------------------------------------------------

(defmethod wp-color-management-output-v1.destroy
    ((object wp-color-management-output-v1))
  "Destroy OBJECT; its output is unaffected."
  (destroy-resource object))

(defun destroy-color-output (object)
  "Unlink OBJECT from its display's list of color outputs."
  (let ((client (resource-client object)))
    (when client
      (let ((display (client-display client)))
        (when display
          (setf (display-color-outputs display)
                (remove object (display-color-outputs display) :test #'eq)))))
    (setf (wp-color-management-output-v1-key object) nil
          (wp-color-management-output-v1-output object) nil))
  nil)

(defmethod wp-color-management-output-v1.get-image-description
    ((object wp-color-management-output-v1))
  "Return a new description object for OBJECT's output."
  (let ((key (wp-color-management-output-v1-key object))
        (client (resource-client object)))
    (if (or (null key) (not (output-key-live-p key)))
        (let ((description (allocate-resource
                            client
                            (resolve-interface "wp_image_description_v1")
                            :version (resource-version object)
                            :class 'wp-image-description-v1)))
          (send-image-description-failed description
                                         +wp-image-description-v1-cause-no-output+
                                         "the output no longer exists")
          description)
        (let* ((display (client-display client))
               (record (current-color-output-record display key)))
          (make-image-description-object client
                                         (resource-version object)
                                         record
                                         :allow-information-p t)))))

(defun notify-color-output-changed (display key)
  "Tell every colour output object for KEY that its description changed.

Each object receives image_description_changed followed by wl_output.done, the
protocol's shared output-synchronisation event.  KEY's cached record is refreshed
first so a later get_image_description observes the new description.  Returns
count of objects notified."
  (let ((record (current-color-output-record display key))
        (count 0))
    (declare (ignore record))
    (dolist (object (copy-list (display-color-outputs display)))
      (when (and (eql key (wp-color-management-output-v1-key object))
                 (not (resource-destroyed-p object)))
        (wp-color-management-output-v1.image-description-changed object)
        (let ((output (wp-color-management-output-v1-output object)))
          (when (and output (not (resource-destroyed-p output)))
            (wl-output.done output)))
        (incf count)))
    (dolist (surface (copy-list (display-color-feedback-surfaces display)))
      (when (and (not (resource-destroyed-p surface))
                 (or (null (surface-color-output-key surface))
                     (eql (surface-color-output-key surface) key)))
        (incf count (notify-surface-color-preference-changed surface))))
    count))

;;; ---------------------------------------------------------------------------
;;; Surface handle
;;; ---------------------------------------------------------------------------

(defun color-surface-active-p (object)
  "True when OBJECT still points at a live surface."
  (let ((surface (wp-color-management-surface-v1-surface object)))
    (and surface (not (resource-destroyed-p surface)))))

(defmethod wp-color-management-surface-v1.destroy
    ((object wp-color-management-surface-v1))
  "Destroy OBJECT, queueing the same state change as unset_image_description."
  (when (color-surface-active-p object)
    (let ((surface (wp-color-management-surface-v1-surface object)))
      (setf (surface-pending-image-description surface) nil
            (surface-pending-render-intent surface) nil
            (surface-pending-image-description-p surface) t)))
  (destroy-resource object))

(defun destroy-color-surface-handle (object)
  "Unlink OBJECT from its surface when the client destroys it."
  (let ((surface (wp-color-management-surface-v1-surface object)))
    (when surface
      (when (eq object (surface-color-surface surface))
        (setf (surface-color-surface surface) nil))
      (setf (wp-color-management-surface-v1-surface object) nil)))
  nil)

(defmethod wp-color-management-surface-v1.set-image-description
    ((object wp-color-management-surface-v1) image-description render-intent)
  "Set IMAGE-DESCRIPTION and RENDER-INTENT as OBJECT's pending surface state."
  (let ((client (resource-client object)))
    (unless (color-surface-active-p object)
      (protocol-error client (resource-id object)
                      +wp-color-management-surface-v1-error-inert+
                      "set_image_description on an inert object"))
    (unless (and (typep image-description 'wp-image-description-v1)
                 (eq client (resource-client image-description)))
      (protocol-error client (resource-id object)
                      +wp-color-management-surface-v1-error-image-description+
                      "set_image_description needs a ready wp_image_description_v1 from this connection"))
    (unless (wp-image-description-v1-ready-p image-description)
      (protocol-error client (resource-id object)
                      +wp-color-management-surface-v1-error-image-description+
                      "image description ~D is not ready"
                      (resource-id image-description)))
    (unless (= render-intent +wp-color-manager-v1-render-intent-perceptual+)
      (protocol-error client (resource-id object)
                      +wp-color-management-surface-v1-error-render-intent+
                      "render intent ~D is not advertised" render-intent))
    (let ((surface (wp-color-management-surface-v1-surface object)))
      (setf (surface-pending-image-description surface)
            (wp-image-description-v1-record image-description)
            (surface-pending-render-intent surface) render-intent
            (surface-pending-image-description-p surface) t)))
  nil)

(defmethod wp-color-management-surface-v1.unset-image-description
    ((object wp-color-management-surface-v1))
  "Clear OBJECT's surface image description at the next commit."
  (unless (color-surface-active-p object)
    (protocol-error (resource-client object) (resource-id object)
                    +wp-color-management-surface-v1-error-inert+
                    "unset_image_description on an inert object"))
  (let ((surface (wp-color-management-surface-v1-surface object)))
    (setf (surface-pending-image-description surface) nil
          (surface-pending-render-intent surface) nil
          (surface-pending-image-description-p surface) t))
  nil)

(defmethod surface-color-commit ((surface surface))
  "Make SURFACE's pending colour state current at commit."
  (when (surface-pending-image-description-p surface)
    (setf (surface-image-description surface)
          (surface-pending-image-description surface)
          (surface-render-intent surface)
          (surface-pending-render-intent surface)
          (surface-pending-image-description surface) nil
          (surface-pending-render-intent surface) nil
          (surface-pending-image-description-p surface) nil))
  nil)

;;; ---------------------------------------------------------------------------
;;; Surface feedback handle
;;; ---------------------------------------------------------------------------

(defun color-feedback-active-p (object)
  "True when OBJECT still points at a live surface."
  (let ((surface (wp-color-management-surface-feedback-v1-surface object)))
    (and surface (not (resource-destroyed-p surface)))))

(defmethod wp-color-management-surface-feedback-v1.destroy
    ((object wp-color-management-surface-feedback-v1))
  "Destroy OBJECT."
  (destroy-resource object))

(defun destroy-color-feedback (object)
  "Unlink OBJECT from its surface's feedback list."
  (let ((surface (wp-color-management-surface-feedback-v1-surface object)))
    (when surface
      (setf (surface-color-feedbacks surface)
            (remove object (surface-color-feedbacks surface) :test #'eq))
      (when (null (surface-color-feedbacks surface))
        (let ((client (resource-client object)))
          (when (and client (not (resource-destroyed-p surface)))
            (setf (display-color-feedback-surfaces (client-display client))
                  (remove surface (display-color-feedback-surfaces
                                   (client-display client))
                          :test #'eq)))))
      (setf (wp-color-management-surface-feedback-v1-surface object) nil)))
  nil)

(defun preferred-color-description-for-surface (surface)
  "SURFACE's preferred colour description, as a recorded value."
  (let ((description (surface-preferred-image-description surface)))
    (if (color-description-p description)
        description
        *srgb-color-description*)))

(defmethod wp-color-management-surface-feedback-v1.get-preferred
    ((object wp-color-management-surface-feedback-v1))
  "Create a description object for OBJECT's surface's preferred description."
  (unless (color-feedback-active-p object)
    (protocol-error (resource-client object) (resource-id object)
                    +wp-color-management-surface-feedback-v1-error-inert+
                    "get_preferred on an inert object"))
  (let ((surface (wp-color-management-surface-feedback-v1-surface object)))
    (make-image-description-object
     (resource-client object)
     (resource-version object)
     (preferred-color-description-for-surface surface)
     :allow-information-p t)))

(defmethod wp-color-management-surface-feedback-v1.get-preferred-parametric
    ((object wp-color-management-surface-feedback-v1))
  "Return the preferred description, guaranteed to be parametric.

This compositor's preferred descriptions are parametric output descriptions, so
the request answers the same record as get_preferred."
  (unless (color-feedback-active-p object)
    (protocol-error (resource-client object) (resource-id object)
                    +wp-color-management-surface-feedback-v1-error-inert+
                    "get_preferred_parametric on an inert object"))
  (unless (member +wp-color-manager-v1-feature-parametric+
                  (supported-color-features (resource-version object)))
    (protocol-error (resource-client object) (resource-id object)
                    +wp-color-management-surface-feedback-v1-error-unsupported-feature+
                    "parametric image descriptions are not supported"))
  (let ((surface (wp-color-management-surface-feedback-v1-surface object)))
    (make-image-description-object
     (resource-client object)
     (resource-version object)
     (preferred-color-description-for-surface surface)
     :allow-information-p t)))

(defun notify-surface-color-preference-changed (surface)
  "Send SURFACE's feedback objects its current preferred-description identity.

Called by a compositor when the output a surface is on changes its description.
Returns the number of objects told."
  (let ((record (preferred-color-description-for-surface surface))
        (count 0))
    (when record
      (let ((identity (color-description-identity record)))
        (dolist (object (copy-list (surface-color-feedbacks surface)))
          (unless (resource-destroyed-p object)
            (if (>= (resource-version object) 2)
                (wp-color-management-surface-feedback-v1.preferred-changed2
                 object
                 (ldb (byte 32 32) identity)
                 (ldb (byte 32 0) identity))
                (wp-color-management-surface-feedback-v1.preferred-changed
                 object (ldb (byte 32 0) identity)))
            (incf count)))))
    count))

(defun forget-surface-color-management (surface)
  "The surface died: make its colour management handles inert.  Returns NIL.

The handles keep their protocol ids and remain destroyable; they simply no
longer refer to a surface."
  (let ((handle (surface-color-surface surface)))
    (when handle
      (setf (wp-color-management-surface-v1-surface handle) nil
            (surface-color-surface surface) nil)))
  (dolist (object (surface-color-feedbacks surface))
    (setf (wp-color-management-surface-feedback-v1-surface object) nil))
  (let ((client (resource-client surface)))
    (when client
      (setf (display-color-feedback-surfaces (client-display client))
            (remove surface (display-color-feedback-surfaces (client-display client))
                    :test #'eq))))
  (setf (surface-color-feedbacks surface) nil
        (surface-pending-image-description surface) nil
        (surface-pending-render-intent surface) nil
        (surface-pending-image-description-p surface) nil
        (surface-image-description surface) nil
        (surface-render-intent surface) nil)
  nil)

;;; ---------------------------------------------------------------------------
;;; Parametric image-description creator
;;; ---------------------------------------------------------------------------

(defun creator-params-feature-supported-p (creator feature)
  "True when FEATURE is advertised at CREATOR's bound version."
  (member feature (supported-color-features (resource-version creator))))

(defun creator-params-require-feature (creator feature)
  "Raise unsupported_feature on CREATOR unless FEATURE is supported."
  (unless (creator-params-feature-supported-p creator feature)
    (protocol-error (resource-client creator) (resource-id creator)
                    +wp-image-description-creator-params-v1-error-unsupported-feature+
                    "feature ~D is not supported" feature)))

(defmethod wp-image-description-creator-params-v1.set-tf-named
    ((creator wp-image-description-creator-params-v1) tf)
  "Set CREATOR's transfer function to the named function TF."
  (when (creator-params-tf-set-p creator)
    (protocol-error (resource-client creator) (resource-id creator)
                    +wp-image-description-creator-params-v1-error-already-set+
                    "transfer function is already set"))
  (let ((name (color-transfer-keyword tf)))
    (unless (and name (member name (supported-transfer-names (resource-version creator))))
      (protocol-error (resource-client creator) (resource-id creator)
                      +wp-image-description-creator-params-v1-error-invalid-tf+
                      "transfer function ~D is not advertised" tf))
    (setf (creator-params-tf-set-p creator) t
          (creator-params-tf-name creator) name
          (creator-params-tf-power creator) nil))
  nil)

(defmethod wp-image-description-creator-params-v1.set-tf-power
    ((creator wp-image-description-creator-params-v1) eexp)
  "Set CREATOR's transfer function to a power curve with exponent EEXP / 10000."
  (creator-params-require-feature creator
                                  +wp-color-manager-v1-feature-set-tf-power+)
  (when (creator-params-tf-set-p creator)
    (protocol-error (resource-client creator) (resource-id creator)
                    +wp-image-description-creator-params-v1-error-already-set+
                    "transfer function is already set"))
  (unless (<= 10000 eexp 100000)
    (protocol-error (resource-client creator) (resource-id creator)
                    +wp-image-description-creator-params-v1-error-invalid-tf+
                    "transfer exponent ~D is outside 1.0..10.0" eexp))
  (setf (creator-params-tf-set-p creator) t
        (creator-params-tf-name creator) nil
        (creator-params-tf-power creator) eexp)
  nil)

(defmethod wp-image-description-creator-params-v1.set-primaries-named
    ((creator wp-image-description-creator-params-v1) primaries)
  "Set CREATOR's primaries to the named set PRIMARIES."
  (when (creator-params-primaries-set-p creator)
    (protocol-error (resource-client creator) (resource-id creator)
                    +wp-image-description-creator-params-v1-error-already-set+
                    "primaries are already set"))
  (let ((name (color-primaries-keyword primaries)))
    (unless (and name (member name (supported-primary-names)))
      (protocol-error (resource-client creator) (resource-id creator)
                      +wp-image-description-creator-params-v1-error-invalid-primaries-named+
                      "primaries ~D are not advertised" primaries))
    (setf (creator-params-primaries-set-p creator) t
          (creator-params-primaries-name creator) name
          (creator-params-primaries creator) (color-primaries-coords name)))
  nil)

(defmethod wp-image-description-creator-params-v1.set-primaries
    ((creator wp-image-description-creator-params-v1)
     r-x r-y g-x g-y b-x b-y w-x w-y)
  "Set CREATOR's primaries from explicit CIE 1931 xy coordinates."
  (creator-params-require-feature creator
                                  +wp-color-manager-v1-feature-set-primaries+)
  (when (creator-params-primaries-set-p creator)
    (protocol-error (resource-client creator) (resource-id creator)
                    +wp-image-description-creator-params-v1-error-already-set+
                    "primaries are already set"))
  (setf (creator-params-primaries-set-p creator) t
        (creator-params-primaries-name creator) nil
        (creator-params-primaries creator)
        (list r-x r-y g-x g-y b-x b-y w-x w-y))
  nil)

(defmethod wp-image-description-creator-params-v1.set-luminances
    ((creator wp-image-description-creator-params-v1) min-lum max-lum reference-lum)
  "Set CREATOR's primary luminance range and reference white."
  (creator-params-require-feature creator
                                  +wp-color-manager-v1-feature-set-luminances+)
  (when (creator-params-luminances-set-p creator)
    (protocol-error (resource-client creator) (resource-id creator)
                    +wp-image-description-creator-params-v1-error-already-set+
                    "luminances are already set"))
  (unless (and (> (* max-lum 10000) min-lum)
               (> (* reference-lum 10000) min-lum))
    (protocol-error (resource-client creator) (resource-id creator)
                    +wp-image-description-creator-params-v1-error-invalid-luminance+
                    "luminance range ~D/~D/~D is invalid"
                    min-lum max-lum reference-lum))
  (setf (creator-params-luminances-set-p creator) t
        (creator-params-min-lum creator) min-lum
        (creator-params-max-lum creator) max-lum
        (creator-params-reference-lum creator) reference-lum)
  nil)

(defmethod wp-image-description-creator-params-v1.set-mastering-display-primaries
    ((creator wp-image-description-creator-params-v1)
     r-x r-y g-x g-y b-x b-y w-x w-y)
  "Set CREATOR's mastering-display primaries."
  (creator-params-require-feature
   creator +wp-color-manager-v1-feature-set-mastering-display-primaries+)
  (when (creator-params-mastering-primaries-set-p creator)
    (protocol-error (resource-client creator) (resource-id creator)
                    +wp-image-description-creator-params-v1-error-already-set+
                    "mastering primaries are already set"))
  (setf (creator-params-mastering-primaries-set-p creator) t
        (creator-params-mastering-primaries creator)
        (list r-x r-y g-x g-y b-x b-y w-x w-y))
  nil)

(defmethod wp-image-description-creator-params-v1.set-mastering-luminance
    ((creator wp-image-description-creator-params-v1) min-lum max-lum)
  "Set CREATOR's mastering-display luminance range."
  (creator-params-require-feature
   creator +wp-color-manager-v1-feature-set-mastering-display-primaries+)
  (when (creator-params-mastering-luminance-set-p creator)
    (protocol-error (resource-client creator) (resource-id creator)
                    +wp-image-description-creator-params-v1-error-already-set+
                    "mastering luminance is already set"))
  (unless (> (* max-lum 10000) min-lum)
    (protocol-error (resource-client creator) (resource-id creator)
                    +wp-image-description-creator-params-v1-error-invalid-luminance+
                    "mastering luminance range ~D/~D is invalid" min-lum max-lum))
  (setf (creator-params-mastering-luminance-set-p creator) t
        (creator-params-mastering-min-lum creator) min-lum
        (creator-params-mastering-max-lum creator) max-lum)
  nil)

(defmethod wp-image-description-creator-params-v1.set-max-cll
    ((creator wp-image-description-creator-params-v1) max-cll)
  "Set CREATOR's maximum content light level."
  (when (creator-params-max-cll-set-p creator)
    (protocol-error (resource-client creator) (resource-id creator)
                    +wp-image-description-creator-params-v1-error-already-set+
                    "max_cll is already set"))
  (setf (creator-params-max-cll-set-p creator) t
        (creator-params-max-cll creator) max-cll)
  nil)

(defmethod wp-image-description-creator-params-v1.set-max-fall
    ((creator wp-image-description-creator-params-v1) max-fall)
  "Set CREATOR's maximum frame-average light level."
  (when (creator-params-max-fall-set-p creator)
    (protocol-error (resource-client creator) (resource-id creator)
                    +wp-image-description-creator-params-v1-error-already-set+
                    "max_fall is already set"))
  (setf (creator-params-max-fall-set-p creator) t
        (creator-params-max-fall creator) max-fall)
  nil)

(defun creator-params-description (creator)
  "Validate CREATOR and return the description it describes.

Signals the protocol errors the XML defines for an incomplete or inconsistent
parameter set."
  (unless (and (creator-params-tf-set-p creator)
               (creator-params-primaries-set-p creator))
    (protocol-error (resource-client creator) (resource-id creator)
                    +wp-image-description-creator-params-v1-error-incomplete-set+
                    "transfer function and primaries are both required"))
  (let* ((max-cll (and (creator-params-max-cll-set-p creator)
                       (creator-params-max-cll creator)))
         (max-fall (and (creator-params-max-fall-set-p creator)
                        (creator-params-max-fall creator)))
         (version (resource-version creator)))
    (when (and max-cll max-fall (> max-fall max-cll))
      (protocol-error (resource-client creator) (resource-id creator)
                      +wp-image-description-creator-params-v1-error-invalid-luminance+
                      "max_fall ~D exceeds max_cll ~D" max-fall max-cll))
    (multiple-value-bind (min-lum max-lum reference-lum)
        (if (creator-params-luminances-set-p creator)
            (values (creator-params-min-lum creator)
                    (creator-params-max-lum creator)
                    (creator-params-reference-lum creator))
            (default-luminances-for-transfer (creator-params-tf-name creator)))
      (when (eq (creator-params-tf-name creator) :st2084-pq)
        ;; The PQ transfer function defines a 10000 cd/m2 swing from min L; the
        ;; client's max_lum is ignored for PQ as the protocol says.
        (setf max-lum (+ (round min-lum 10000) 10000)))
      (let ((target-min-lum (if (creator-params-mastering-luminance-set-p creator)
                                (creator-params-mastering-min-lum creator)
                                min-lum))
            (target-max-lum (if (creator-params-mastering-luminance-set-p creator)
                                (creator-params-mastering-max-lum creator)
                                max-lum)))
        (when (< version 2)
          (dolist (value (remove nil (list max-cll max-fall)))
            (unless (and (> (* value 10000) target-min-lum)
                         (<= (* value 10000) (* target-max-lum 10000)))
              (protocol-error (resource-client creator) (resource-id creator)
                              +wp-image-description-creator-params-v1-error-invalid-luminance+
                              "light level ~D is outside the target luminance range"
                              value))))
        (make-color-description
         :kind :parametric
         :primaries (creator-params-primaries creator)
         :primaries-name (creator-params-primaries-name creator)
         :transfer-name (creator-params-tf-name creator)
         :transfer-power (creator-params-tf-power creator)
         :min-lum min-lum :max-lum max-lum :reference-lum reference-lum
         :target-primaries (or (creator-params-mastering-primaries creator)
                               (creator-params-primaries creator))
         :target-min-lum target-min-lum :target-max-lum target-max-lum
         :max-cll max-cll :max-fall max-fall)))))

(defmethod wp-image-description-creator-params-v1.create
    ((creator wp-image-description-creator-params-v1))
  "Validate CREATOR's parameters and create a ready image description object."
  (let* ((client (resource-client creator))
         (description (creator-params-description creator))
         (object (make-image-description-object client
                                                (resource-version creator)
                                                description
                                                :allow-information-p nil)))
    ;; create is a destructor request; the new description object survives.
    (destroy-resource creator)
    object))

;;; ---------------------------------------------------------------------------
;;; Image description and information objects
;;; ---------------------------------------------------------------------------

(defmethod wp-image-description-v1.destroy ((object wp-image-description-v1))
  "Destroy OBJECT; the underlying description value has no lifetime."
  (destroy-resource object))

(defmethod wp-image-description-v1.get-information ((object wp-image-description-v1))
  "Create a wp_image_description_info_v1 and send OBJECT's parameters on it."
  (let ((client (resource-client object)))
    (unless (wp-image-description-v1-ready-p object)
      (protocol-error client (resource-id object)
                      +wp-image-description-v1-error-not-ready+
                      "get_information on a description that is not ready"))
    (unless (wp-image-description-v1-allow-information-p object)
      (protocol-error client (resource-id object)
                      +wp-image-description-v1-error-no-information+
                      "this image description does not allow get_information"))
    (let ((info (allocate-resource
                 client
                 (resolve-interface "wp_image_description_info_v1")
                 :version (resource-version object)
                 :class 'wp-image-description-info-v1))
          (record (wp-image-description-v1-record object)))
      (destructuring-bind (r-x r-y g-x g-y b-x b-y w-x w-y)
          (color-description-primaries record)
        (wp-image-description-info-v1.primaries
         info r-x r-y g-x g-y b-x b-y w-x w-y))
      (when (color-description-primaries-name record)
        (wp-image-description-info-v1.primaries-named
         info (color-primaries-value (color-description-primaries-name record))))
      (if (color-description-transfer-name record)
          (wp-image-description-info-v1.tf-named
           info (color-transfer-value (color-description-transfer-name record)))
          (wp-image-description-info-v1.tf-power
           info (color-description-transfer-power record)))
      (wp-image-description-info-v1.luminances
       info
       (color-description-min-lum record)
       (color-description-max-lum record)
       (color-description-reference-lum record))
      (destructuring-bind (r-x r-y g-x g-y b-x b-y w-x w-y)
          (color-description-target-primaries record)
        (wp-image-description-info-v1.target-primaries
         info r-x r-y g-x g-y b-x b-y w-x w-y))
      (wp-image-description-info-v1.target-luminance
       info
       (color-description-target-min-lum record)
       (color-description-target-max-lum record))
      (when (color-description-max-cll record)
        (wp-image-description-info-v1.target-max-cll
         info (color-description-max-cll record)))
      (when (color-description-max-fall record)
        (wp-image-description-info-v1.target-max-fall
         info (color-description-max-fall record)))
      (wp-image-description-info-v1.done info)
      (destroy-resource info)
      info)))

(defmethod wp-image-description-reference-v1.destroy
    ((reference wp-image-description-reference-v1))
  "Destroy REFERENCE; the description it names is unaffected."
  (destroy-resource reference))
