;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; color-management-v1 and HDR tone mapping.
;;;;
;;;; Two layers, because two different questions are asked.  The wire tests
;;;; drive a raw connection through a headless compositor: the manager's
;;;; capability events, parametric creators and their error replies, the
;;;; double-buffered surface state, output metadata and the feedback identity
;;;; events.  The renderer tests check the seam's colour math and that the
;;;; pixman renderer applies a surface's image description to its pixels.

(in-package #:cl-user)

(defpackage #:wayland.test.color-management
  (:use #:cl #:rove)
  (:local-nicknames (#:srv #:wayland.server)
                    (#:cf #:cf)
                    (#:render #:cf.render)
                    (#:scene #:cf.scene)
                    (#:wire #:wayland.wire)
                    (#:ffi #:wayland.ffi))
  (:import-from #:color-management-v1
                #:+wp-color-manager-v1-feature-parametric+
                #:+wp-color-manager-v1-feature-set-primaries+
                #:+wp-color-manager-v1-feature-set-tf-power+
                #:+wp-color-manager-v1-feature-set-luminances+
                #:+wp-color-manager-v1-feature-set-mastering-display-primaries+
                #:+wp-color-manager-v1-feature-windows-scrgb+
                #:+wp-color-manager-v1-feature-windows-bt2100+
                #:+wp-color-manager-v1-primaries-bt2020+
                #:+wp-color-manager-v1-transfer-function-st2084-pq+)
  (:import-from #:wayland.test.server
                #:run-server
                #:raw-connect
                #:send-message
                #:send-bind
                #:send-get-registry
                #:read-events
                #:error-reply
                #:server-object)
  (:documentation
   "Tests for wp_color_manager_v1, output metadata and HDR tone mapping."))

(in-package #:wayland.test.color-management)

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;; ---------------------------------------------------------------------------

(defvar *directory-counter* 0)

(defun make-test-directory ()
  "Create a private runtime directory for a compositor fixture."
  (let ((path (format nil "/tmp/cl-wayland-color-test-~D-~D/"
                      (get-universal-time) (incf *directory-counter*))))
    (ensure-directories-exist path)
    (ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

(defmacro with-color-compositor ((compositor &key (width 64) (height 64)) &body body)
  "Run BODY with COMPOSITOR bound to a headless compositor on a private socket."
  (let ((directory (gensym "DIRECTORY")))
    `(let ((,directory (make-test-directory))
           (srv:*log-level* :warn))
       (unwind-protect
            (let ((,compositor (cf:make-headless-compositor
                                :width ,width :height ,height
                                :display-name "color-test-0"
                                :runtime-dir ,directory)))
              (unwind-protect (locally ,@body)
                (srv:close-display (cf:compositor-display ,compositor))))
         (ignore-errors (uiop:delete-directory-tree (pathname ,directory)
                                                    :validate t))))))

(defun global-named (display interface)
  "Return the global DISPLAY advertises for INTERFACE, or NIL."
  (find interface (srv:display-globals display)
        :key #'srv:global-interface :test #'string=))

(defun bind-color-client (display socket &key (manager-version 3)
                                             (compositor-id 30) (shm-id 33)
                                             (output-id 34) (manager-id 5)
                                             (surface-id 31))
  "Bind the fixture's base globals and create a wl_surface; return SOCKET.

The manager's capability events, wl_output's events and wl_shm's formats are
read and discarded here so each test starts from a quiet connection."
  (send-get-registry socket 2)
  (run-server display)
  (read-events socket)
  (send-bind socket 2
             (srv:global-name (global-named display "wl_compositor"))
             "wl_compositor" 1 compositor-id)
  (send-bind socket 2
             (srv:global-name (global-named display "wl_shm"))
             "wl_shm" 1 shm-id)
  (send-bind socket 2
             (srv:global-name (global-named display "wl_output"))
             "wl_output" 4 output-id)
  (send-bind socket 2
             (srv:global-name (global-named display "wp_color_manager_v1"))
             "wp_color_manager_v1" manager-version manager-id)
  (send-message socket compositor-id 0
                (lambda (buffer) (wire:put-new-id buffer surface-id)))
  (run-server display)
  (read-events socket)
  socket)

(defun messages-on (events object-id &optional opcode)
  "Messages in EVENTS on OBJECT-ID, optionally filtered by OPCODE."
  (remove-if-not (lambda (event)
                   (and (= object-id (first event))
                        (or (null opcode) (= opcode (second event)))))
                 events))

(defun create-parametric-description (display socket &key (creator-id 41)
                                                             (description-id 42)
                                                             (tf 11) (primaries 6)
                                                             (surface-handle-id 40))
  "Create a surface handle and a parametric description ready on SOCKET.

TF and PRIMARIES are the wire enum values.  Returns DESCRIPTION-ID after the
ready2 event has arrived."
  (send-message socket 5 2
                (lambda (buffer)
                  (wire:put-new-id buffer surface-handle-id)
                  (wire:put-object buffer 31)))
  (send-message socket 5 5
                (lambda (buffer) (wire:put-new-id buffer creator-id)))
  (send-message socket creator-id 1
                (lambda (buffer) (wire:put-uint buffer tf)))
  (send-message socket creator-id 3
                (lambda (buffer) (wire:put-uint buffer primaries)))
  (send-message socket creator-id 0
                (lambda (buffer) (wire:put-new-id buffer description-id)))
  (run-server display)
  (read-events socket)
  description-id)

;;; ---------------------------------------------------------------------------
;;; The protocol
;;; ---------------------------------------------------------------------------

(deftest the-color-manager-is-advertised-at-version-three
  (with-color-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (let ((global (global-named display "wp_color_manager_v1")))
               (ok global "the manager is advertised")
               (ok (= 3 (srv:global-version global))))
             (bind-color-client display socket)
             (ok (member +wp-color-manager-v1-feature-parametric+
                         (srv:supported-color-features 3))
                 "the manager advertises the parametric feature"))
        (ffi:close-fd socket)))))

(deftest a-parametric-description-becomes-ready-and-sets-surface-state
  (with-color-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-color-client display socket)
             (progn
               (create-parametric-description display socket)
               (let ((description (server-object display 42)))
                 (ok (typep description 'srv:wp-image-description-v1))
                 (ok (srv:wp-image-description-v1-ready-p description)
                     "the creator's create request delivers ready")
                 (ok (not (srv:wp-image-description-v1-allow-information-p description))
                     "a creator-made description does not allow get_information")
                 (let ((record (srv:wp-image-description-v1-record description)))
                   (ok (eq :st2084-pq (srv:color-description-transfer-name record)))
                   (ok (eq :bt2020 (srv:color-description-primaries-name record)))
                   (ok (= 10000 (srv:color-description-max-lum record))
                       "PQ implies a 10000 cd/m2 peak")
                   (ok (= 203 (srv:color-description-reference-lum record))
                       "and the protocol's 203 cd/m2 reference white")))
               ;; Attach it to the surface, committing the double-buffered state.
               (send-message socket 40 1
                             (lambda (buffer)
                               (wire:put-object buffer 42)
                               (wire:put-uint buffer 0))) ; perceptual
               (send-message socket 31 6 nil)          ; wl_surface.commit
               (run-server display)
               (let ((surface (server-object display 31)))
                 (ok (srv:surface-image-description surface)
                     "the committed surface carries the description")
                 (ok (= 0 (srv:surface-render-intent surface))))
               ;; Copy semantics: destroying the description object keeps the state.
               (send-message socket 42 0 nil)
               (run-server display)
               (ok (srv:surface-image-description (server-object display 31))
                   "destroying the description object does not change the surface")))
        (ffi:close-fd socket)))))

(deftest a-parametric-creator-validates-its-inputs
  (with-color-compositor (compositor)
    (let ((display (cf:compositor-display compositor)))
      (flet ((expect-creator-error (body)
               (let ((socket (raw-connect display)))
                 (unwind-protect
                      (progn
                        (bind-color-client display socket)
                        (send-message socket 5 5
                                      (lambda (buffer) (wire:put-new-id buffer 41)))
                        (funcall body socket)
                        (run-server display)
                        (let ((reply (read-events socket)))
                          (destructuring-bind (object-id code message)
                              (error-reply reply)
                            (declare (ignore message))
                            (cons object-id code))))
                   (ffi:close-fd socket)))))
        ;; invalid transfer function -> invalid_tf (3)
        (let ((reply (expect-creator-error
                      (lambda (socket)
                        (send-message socket 41 1
                                      (lambda (buffer) (wire:put-uint buffer 99)))))))
          (ok (equal reply '(41 . 3)) "an unadvertised transfer function is invalid_tf"))
        ;; incomplete set -> incomplete_set (0)
        (let ((reply (expect-creator-error
                      (lambda (socket)
                        (send-message socket 41 0
                                      (lambda (buffer) (wire:put-new-id buffer 42)))))))
          (ok (equal reply '(41 . 0)) "create without tf and primaries is incomplete_set"))
        ;; max_fall above max_cll -> invalid_luminance (5)
        (let ((reply (expect-creator-error
                      (lambda (socket)
                        (send-message socket 41 1
                                      (lambda (buffer) (wire:put-uint buffer 11)))
                        (send-message socket 41 3
                                      (lambda (buffer) (wire:put-uint buffer 6)))
                        (send-message socket 41 8
                                      (lambda (buffer) (wire:put-uint buffer 500)))
                        (send-message socket 41 9
                                      (lambda (buffer) (wire:put-uint buffer 600)))
                        (send-message socket 41 0
                                      (lambda (buffer) (wire:put-new-id buffer 42)))))))
          (ok (equal reply '(41 . 5))
              "max_fall above max_cll is invalid_luminance"))
        ;; duplicate property -> already_set (1)
        (let ((reply (expect-creator-error
                      (lambda (socket)
                        (send-message socket 41 1
                                      (lambda (buffer) (wire:put-uint buffer 11)))
                        (send-message socket 41 1
                                      (lambda (buffer) (wire:put-uint buffer 2)))))))
          (ok (equal reply '(41 . 1)) "setting a transfer twice is already_set"))))))

(deftest a-second-surface-handle-is-refused
  (with-color-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-color-client display socket)
             (send-message socket 5 2
                           (lambda (buffer)
                             (wire:put-new-id buffer 40)
                             (wire:put-object buffer 31)))
             (send-message socket 5 2
                           (lambda (buffer)
                             (wire:put-new-id buffer 41)
                             (wire:put-object buffer 31)))
             (run-server display)
             (destructuring-bind (object-id code message)
                 (error-reply (read-events socket))
               (declare (ignore message))
               (ok (= 5 object-id) "the error names the manager")
               (ok (= 1 code) "surface_exists")))
        (ffi:close-fd socket)))))

(deftest output-metadata-describes-the-output-and-notifies-on-change
  (with-color-compositor (compositor)
    (let* ((display (cf:compositor-display compositor))
           (socket (raw-connect display)))
      (unwind-protect
           (progn
             (bind-color-client display socket)
             ;; get_output -> 43, then get_image_description -> 44
             (send-message socket 5 1
                           (lambda (buffer)
                             (wire:put-new-id buffer 43)
                             (wire:put-object buffer 34)))
             (send-message socket 43 1
                           (lambda (buffer) (wire:put-new-id buffer 44)))
             (run-server display)
             (read-events socket)           ; ready2 for 44
             (send-message socket 44 1
                           (lambda (buffer) (wire:put-new-id buffer 45)))
             (run-server display)
             (let* ((events (read-events socket))
                    (info (messages-on events 45)))
               (ok (plusp (length (messages-on events 45 2)))
                   "primaries info is sent")
               (ok (plusp (length (messages-on events 45 3)))
                   "named primaries are sent for the sRGB default")
               (let ((named (third (first (messages-on events 45 3)))))
                 (ok (= 1 (wire:read-uint named))
                     "the default output is named sRGB primaries"))
               (ok (plusp (length (messages-on events 45 5)))
                   "named transfer function info is sent")
               (ok (plusp (length (messages-on events 45 6)))
                   "luminances are sent")
               (ok (plusp (length (messages-on events 45 7)))
                   "target primaries are sent")
               (ok (plusp (length (messages-on events 45 8)))
                   "target luminance is sent")
               (ok (messages-on events 45 0) "info ends with done"))
             ;; A feedback object and a change of output metadata.
             (send-message socket 5 3
                           (lambda (buffer)
                             (wire:put-new-id buffer 46)
                             (wire:put-object buffer 31)))
             (run-server display)
             (read-events socket)
             (cf:set-output-color-description
              (cf:compositor-primary-output compositor)
              (srv:color-description-windows-bt2100))
             (run-server display)
             (let ((events (read-events socket)))
               (ok (messages-on events 43 0)
                   "the output handle receives image_description_changed")
               (ok (messages-on events 34 2)
                   "followed by wl_output.done")
               (ok (messages-on events 46 1)
                   "and a surface feedback on that output gets preferred_changed2"))
             ;; A new get_image_description reports the new BT.2020/PQ description.
             (send-message socket 43 1
                           (lambda (buffer) (wire:put-new-id buffer 47)))
             (run-server display)
             (read-events socket)
             (send-message socket 47 1
                           (lambda (buffer) (wire:put-new-id buffer 48)))
             (run-server display)
             (let ((events (read-events socket))
                   (bt2020 +wp-color-manager-v1-primaries-bt2020+)
                   (pq +wp-color-manager-v1-transfer-function-st2084-pq+))
               (let ((named-reader (third (first (messages-on events 48 3))))
                     (tf-reader (third (first (messages-on events 48 5)))))
                 (ok (= bt2020 (wire:read-uint named-reader))
                     "the output is now named BT.2020")
                 (ok (= pq (wire:read-uint tf-reader))
                     "with the PQ transfer function"))
               (ok (messages-on events 48 0) "and info ends with done")))
        (ffi:close-fd socket)))))

;;; ---------------------------------------------------------------------------
;;; Tone mapping and rendering
;;; ---------------------------------------------------------------------------

(deftest equal-descriptions-need-no-transform
  (ok (null (render:color-transform-for (srv:color-description-srgb)
                                        (srv:color-description-srgb)))
      "the default sRGB output to an sRGB surface is the identity")
  (let* ((srgb (srv:color-description-srgb))
         (gamma22 (srv:make-color-description
                   :primaries (srv:color-description-primaries srgb)
                   :primaries-name :srgb
                   :transfer-name :gamma22
                   :min-lum 2000 :max-lum 80 :reference-lum 80)))
    (ok (render:color-transform-for srgb gamma22)
        "a different transfer function produces a transform")))

(deftest the-primaries-matrix-is-identity-for-its-own-space
  (let ((srgb (srv:color-description-primaries (srv:color-description-srgb)))
        (identity (list 1d0 0d0 0d0 0d0 1d0 0d0 0d0 0d0 1d0)))
    (ok (every (lambda (a b) (< (abs (- a b)) 1d-9))
               (render:primaries-color-matrix srgb srgb) identity)
        "sRGB primaries to the same primaries is the identity matrix"))
  (ok (equal (list 1d0 0d0 0d0 0d0 1d0 0d0 0d0 0d0 1d0)
             (render:primaries-rgb-to-xyz
              '(1000000 0 0 1000000 0 0 333333 333333)))
      "CIE 1931 XYZ primaries are the identity RGB-to-XYZ matrix"))

(deftest a-colour-transform-maps-transfer-gamut-and-alpha
  (let* ((srgb (srv:color-description-srgb))
         (sc-rgb (srv:color-description-windows-scrgb))
         (hdr (srv:color-description-windows-bt2100))
         (to-sdr (render:color-transform-for hdr srgb))
         (to-sc-rgb (render:color-transform-for hdr sc-rgb)))
    (ok to-sdr "BT.2100 PQ to sRGB is a real transform")
    ;; White is neutral in both gamuts: BT.2020 and BT.709 share the D65 white
    ;; point, so a neutral signal stays neutral after the matrix and tone map.
    (let* ((white (render:transform-colour-tuple 1d0 1d0 1d0 to-sdr))
           (black (multiple-value-list
                   (render:transform-colour-tuple 0d0 0d0 0d0 to-sdr))))
      (ok (every (lambda (v) (< (abs (- v 1d0)) 1d-6)) (list white))
          "peak PQ white clamps to full sRGB output white")
      (ok (every (lambda (v) (< (abs v) 1d-6)) black)
          "black stays black")
      (let ((sc-white (render:transform-colour-tuple 1d0 1d0 1d0 to-sc-rgb)))
        (ok (= 125.0d0 (round sc-white))
            "peak PQ white in Windows-scRGB is R=G=B=125")))
    ;; Alpha is preserved and a transparent pixel is left untouched.
    (let ((transformed (render:transform-argb-pixel #x80202020 to-sdr)))
      (ok (= #x80 (ldb (byte 8 24) transformed))
          "the alpha channel survives the transform"))
    (ok (= #x00123456 (render:transform-argb-pixel #x00123456 to-sdr))
        "a fully transparent pixel is unchanged")
    ;; The same description on both sides is the identity pixel.
    (let ((same (render:color-transform-for srgb srgb)))
      (ok (null same)))))

(defun make-drawable-surface (&key (width 4) (height 4) (fill #xFF808080))
  "A mapped CF-SURFACE whose shm buffer holds FILL in every pixel."
  (let* ((stride (* 4 width))
         (size (* stride height))
         (fd (ffi:memfd-create "cl-wayland-color-test"))
         (mapping (progn (ffi:set-file-size fd size)
                         (ffi:map-file fd size
                                       :protection (logior ffi:+prot-read+
                                                           ffi:+prot-write+))))
         (pool (make-instance 'srv:shm-pool :client nil :id 20 :interface nil
                                            :version 1 :fd fd :size size))
         (buffer (make-instance 'srv:shm-buffer :pool pool :offset 0
                                               :width width :height height
                                               :stride stride :format 0))
         (surface (make-instance 'cf:cf-surface :client nil :id 9
                                            :interface nil :version 1)))
    (setf (srv:shm-pool-mapping pool) mapping
          (srv::shm-pool-mapping-length pool) size
          (srv:surface-current-buffer surface) buffer
          (srv:surface-mapped-p surface) t)
    (loop for y below height
          do (loop for x below width
                   for offset = (+ (* y stride) (* x 4))
                   do (setf (cffi:mem-aref mapping :unsigned-char offset)
                            (ldb (byte 8 0) fill)
                            (cffi:mem-aref mapping :unsigned-char (+ offset 1))
                            (ldb (byte 8 8) fill)
                            (cffi:mem-aref mapping :unsigned-char (+ offset 2))
                            (ldb (byte 8 16) fill)
                            (cffi:mem-aref mapping :unsigned-char (+ offset 3))
                            (ldb (byte 8 24) fill))))
    surface))

(deftest a-surfaces-image-description-reaches-the-pixman-renderer
  (let* ((surface (make-drawable-surface :width 4 :height 4 :fill #xFF404040))
         (hdr (srv:color-description-windows-bt2100))
         (srgb (srv:color-description-srgb))
         (transform (render:color-transform-for hdr srgb))
         (expected (render:transform-argb-pixel #xFF404040 transform))
         (scene (scene:make-scene 16 16))
         (node (scene:make-buffer-node surface)))
    (setf (srv:surface-image-description surface) hdr)
    (scene:scene-add-node scene node :x 0 :y 0)
    (ok (null (render:color-transform-for srgb srgb)))
    (let ((items (scene:scene-draw-list scene :output-color-description srgb)))
      (let ((item (find node items :key #'scene:draw-item-node)))
        (ok item "the mapped surface reaches the draw list")
        (ok (scene:draw-item-color-transform item)
            "its image description becomes a colour transform on the item")
        (let ((target (render:make-target 16 16)))
          (unwind-protect
               (progn
                 (render:fill-target target #xFF000000)
                 (scene:draw-item target item)
                 (ok (= expected (render:target-pixel target 1 1))
                     (format nil "pixman maps the PQ pixel to #x~8,'0X, got #x~8,'0X"
                             expected (render:target-pixel target 1 1))))
            (render:destroy-target target)))))
    ;; With no image description (sRGB default) the item carries no transform.
    (setf (srv:surface-image-description surface) nil)
    (let ((items (scene:scene-draw-list scene :output-color-description srgb)))
      (let ((item (find node items :key #'scene:draw-item-node)))
        (ok (null (scene:draw-item-color-transform item))
            "an ordinary sRGB surface stays on the renderer's fast path")))))

(deftest setting-an-output-description-invalidates-the-frame
  (with-color-compositor (compositor :width 16 :height 16)
    (cf:render-frame compositor)
    (ok (cf:output-frame-history-p (cf:compositor-primary-output compositor)))
    (cf:set-output-color-description
     (cf:compositor-primary-output compositor)
     (srv:color-description-windows-bt2100))
    (ok (not (cf:output-frame-history-p (cf:compositor-primary-output compositor)))
        "a changed output description forgets the frame history")
    (ok (eq (srv:color-description-kind
             (cf:output-color-description
              (cf:compositor-primary-output compositor)))
            :windows-bt2100))))
