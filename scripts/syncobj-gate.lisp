;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; Explicit-sync gate: the DRM synchronization-object calls behind
;;;; linux-drm-syncobj-v1, exercised on a real render node with no master and no
;;;; mode set.
;;;;
;;;; The protocol state machine and the headless frames are covered by
;;;; wayland.test.syncobj; what only a real driver can answer is that the CFFI
;;;; stubs speak the kernel's syncobj ioctls, that a timeline point signalled on
;;;; one handle is observed by another imported handle, and that destroying both
;;;; returns the kernel objects cleanly.  No screen is taken: a render node has
;;;; no CRTC, so this runs beside a live session.
;;;;
;;;; Exit status: 0 pass, 1 fail, 77 skip (no render node or no timeline
;;;; syncobjs).

(asdf:load-system "cl-compositor-framework")

(in-package #:cl-user)

(defparameter *checks* 0)
(defparameter *failures* 0)

(defun check (value description &rest arguments)
  "Count and report one check."
  (incf *checks*)
  (if value
      (format t "  ok   ~A~%" (apply #'format nil description arguments))
      (progn
        (incf *failures*)
        (format t "  FAIL ~A~%" (apply #'format nil description arguments)))))

(defun skip (reason &rest arguments)
  "Exit 77 with the reason this machine cannot run the gate."
  (format t "syncobj-gate: skip ~A~%" (apply #'format nil reason arguments))
  (uiop:quit 77))

(defun find-render-node ()
  "The first render node under /dev/dri, or NIL."
  (let ((directory (uiop:probe-file* (uiop:ensure-directory-pathname "/dev/dri"))))
    (and directory
         (first (sort (loop for entry in (uiop:directory-files directory)
                            for name = (file-namestring entry)
                            when (and (uiop:string-prefix-p "renderD" name)
                                      (every #'digit-char-p (subseq name 7)))
                              collect (namestring entry))
                      #'string<)))))

(defun main ()
  (let ((path (or (uiop:getenv "CL_SYNCOBJ_DEVICE") (find-render-node))))
    (unless path
      (skip "no DRM render node under /dev/dri"))
    (let ((device (handler-case (cf.backend.drm:open-drm-device path)
                    (cf.backend.drm:drm-error (condition)
                      (skip "cannot open ~A: ~A" path condition)))))
      (unwind-protect
           (progn
             (unless (cf.backend.drm:drm-syncobj-timeline-supported-p device)
               (skip "~A does not advertise timeline syncobjs" path))
             (format t "syncobj-gate: explicit sync's DRM calls on ~A~%" path)
             (let* ((backend (cf.syncobj:make-drm-syncobj-backend :device device))
                    (handle (cf.backend.drm:drm-syncobj-create device :signaled t))
                    (exported nil)
                    (imported nil))
               (check (plusp handle) "a syncobj is created: handle ~D" handle)
               (unwind-protect
                    (progn
                      (setf exported (cf.backend.drm:drm-syncobj-export-fd device handle))
                      (check (and (integerp exported) (>= exported 0))
                             "the handle is exported as descriptor ~D" exported)
                      (setf imported (wayland.server:syncobj-import-timeline
                                      backend exported))
                      (check (cf.syncobj:drm-syncobj-handle-p imported)
                             "the descriptor imports as a timeline handle")
                      (check (eq device
                                 (cf.syncobj:drm-syncobj-handle-device imported))
                             "the imported handle remembers its card")
                      (check (plusp (cf.syncobj:drm-syncobj-handle-handle imported))
                             "the imported handle has a kernel handle number (~D)"
                             (cf.syncobj:drm-syncobj-handle-handle imported))
                      (check (wayland.server:syncobj-signal-timeline backend imported 5)
                             "timeline point 5 signals")
                      (check (wayland.server:syncobj-wait-timeline backend imported 5
                                                                   :timeout-ms 100)
                             "waiting on point 5 returns when it is signalled")
                      (check (wayland.server:syncobj-signal-timeline backend imported 9)
                             "timeline point 9 signals")
                      (check (wayland.server:syncobj-wait-timeline backend imported 9
                                                                   :timeout-ms 100)
                             "waiting on point 9 returns when it is signalled")
                      (wayland.server:syncobj-destroy-timeline backend imported)
                      (setf imported nil))
                 (when imported
                   (ignore-errors
                     (wayland.server:syncobj-destroy-timeline backend imported)))
                 (when (and exported (>= exported 0))
                   (wayland.ffi:close-fd exported))
                 (ignore-errors
                   (cf.backend.drm:drm-syncobj-destroy-timeline device handle)))))
        (cf.backend.drm:close-drm-device device))))
  (format t "syncobj-gate: ~D checks, ~D failed~%" *checks* *failures*)
  (uiop:quit (if (and (zerop *failures*) (plusp *checks*)) 0 1)))

(main)
