;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; cf.backend.xcursor: reading a theme's files, and resizing what comes out.
;;;;
;;;; The files below are written by the tests, byte by byte, from the format's own
;;;; description: magic, header, a table of contents and one image chunk per size.  That
;;;; is what makes this testable at all -- a theme on the machine is not an oracle, and
;;;; what the reader has to get right is the layout of the file, the byte order of its
;;;; words, and the premultiplication of its pixels, none of which a real theme would
;;;; state.

(in-package #:cl-user)

(defpackage #:wayland.test.xcursor
  (:use #:cl #:rove)
  (:local-nicknames (#:xc #:cf.backend.xcursor))
  (:documentation "Tests for cf.backend.xcursor: the file format, sizing and themes."))

(in-package #:wayland.test.xcursor)

;;; ---------------------------------------------------------------------------
;;; Fixtures: xcursor files the tests write
;;; ---------------------------------------------------------------------------

(defvar *directory-counter* 0)

(defun make-test-directory ()
  (let ((path (format nil "/tmp/cl-wayland-xcursor-test-~D-~D/"
                      (get-universal-time) (incf *directory-counter*))))
    (ensure-directories-exist path)
    (wayland.ffi:chmod-path (string-right-trim "/" path) #o700)
    path))

(defmacro with-directory ((directory) &body body)
  `(let ((,directory (make-test-directory)))
     (unwind-protect (locally ,@body)
       (ignore-errors (uiop:delete-directory-tree (pathname ,directory) :validate t)))))

(defun put-le32 (bytes offset value)
  "Write VALUE, a 32-bit integer, at OFFSET in BYTES, little-endian."
  (setf (aref bytes offset)       (ldb (byte 8 0) value)
        (aref bytes (+ offset 1)) (ldb (byte 8 8) value)
        (aref bytes (+ offset 2)) (ldb (byte 8 16) value)
        (aref bytes (+ offset 3)) (ldb (byte 8 24) value)))

(defun xcursor-file-bytes (images)
  "The bytes of an Xcursor file holding IMAGES.

IMAGES is a list of plists of :NOMINAL, :WIDTH, :HEIGHT, :HOTSPOT-X, :HOTSPOT-Y and
:PIXELS, where PIXELS is the ARGB words row-major.  The file has a 16-byte header, one
table-of-contents entry per image and one image chunk per image, which is the smallest
thing a theme reader has to accept."
  (let* ((count (length images))
         (header-size 16)
         (toc-size (* 12 count))
         (first-image (+ header-size toc-size))
         (total (+ first-image
                   (reduce #'+ images
                           :key (lambda (image)
                                  (+ 36 (* 4 (getf image :width) (getf image :height)))))))
         (bytes (make-array total :element-type '(unsigned-byte 8))))
    (put-le32 bytes 0 #x72756358)               ; "Xcur"
    (put-le32 bytes 4 header-size)
    (put-le32 bytes 8 #x00010000)               ; version 1.0
    (put-le32 bytes 12 count)
    (loop with position = first-image
          for image in images
          for index from 0
          for entry = (+ header-size (* 12 index))
          do (put-le32 bytes entry #xfffd0002)  ; image chunk
             (put-le32 bytes (+ entry 4) (getf image :nominal))
             (put-le32 bytes (+ entry 8) position)
             (put-le32 bytes position 36)
             (put-le32 bytes (+ position 4) #xfffd0002)
             (put-le32 bytes (+ position 8) (getf image :nominal))
             (put-le32 bytes (+ position 12) 1)
             (put-le32 bytes (+ position 16) (getf image :width))
             (put-le32 bytes (+ position 20) (getf image :height))
             (put-le32 bytes (+ position 24) (or (getf image :hotspot-x) 0))
             (put-le32 bytes (+ position 28) (or (getf image :hotspot-y) 0))
             (put-le32 bytes (+ position 32) 0)
             (loop for pixel in (getf image :pixels)
                   for offset from (+ position 36) by 4
                   do (put-le32 bytes offset pixel))
             (incf position (+ 36 (* 4 (getf image :width) (getf image :height)))))
    bytes))

(defun write-xcursor (path images)
  "Write IMAGES as an Xcursor file at PATH and return PATH."
  (with-open-file (stream path :direction :output :if-exists :supersede
                               :if-does-not-exist :create
                               :element-type '(unsigned-byte 8))
    (write-sequence (xcursor-file-bytes images) stream))
  path)

(defun solid-image (&key (nominal 24) (width 2) (height 1) (hotspot-x 1) (hotspot-y 0)
                          (pixel #x80FF0000))
  "One image of WIDTH x HEIGHT pixels all of PIXEL, which defaults to half-alpha red."
  (list :nominal nominal :width width :height height
        :hotspot-x hotspot-x :hotspot-y hotspot-y
        :pixels (make-list (* width height) :initial-element pixel)))

;;; ---------------------------------------------------------------------------
;;; The file
;;; ---------------------------------------------------------------------------

(deftest a-cursor-file-is-read-into-its-pictures
  (with-directory (directory)
    (let* ((path (write-xcursor (merge-pathnames "left_ptr" directory)
                                (list (solid-image :nominal 24 :width 2 :height 1
                                                   :hotspot-x 1 :hotspot-y 0))))
           (images (xc:read-xcursor-file path)))
      (ok (= 1 (length images)) "one image chunk, one picture")
      (let ((image (first images)))
        (ok (= 24 (xc:cursor-image-nominal image)) "the nominal size is kept")
        (ok (and (= 2 (xc:cursor-image-width image))
                 (= 1 (xc:cursor-image-height image)))
            "and so are the pixels' own dimensions")
        (ok (and (= 1 (xc:cursor-image-hotspot-x image))
                 (= 0 (xc:cursor-image-hotspot-y image)))
            "and the hotspot")))))

(deftest a-cursor-file-is-little-endian-and-premultiplied
  (with-directory (directory)
    (let* ((path (write-xcursor (merge-pathnames "left_ptr" directory)
                                (list (solid-image :width 1 :height 1
                                                   ;; A=0x80, R=0xFF, G=0x80, B=0x00
                                                   :pixel #x80FF8000))))
           (octets (xc:cursor-image-octets (first (xc:read-xcursor-file path)))))
      (ok (= 128 (aref octets 3)) "the alpha is the file's alpha")
      (ok (= 128 (aref octets 2))
          "red is 0xFF times 0x80 over 0xFF")
      (ok (= 64 (aref octets 1)) "green is 0x80 times 0x80 over 0xFF")
      (ok (= 0 (aref octets 0)) "and blue stays blue, which is the file's low byte"))))

(deftest a-transparent-pixel-contributes-nothing
  (with-directory (directory)
    (let* ((path (write-xcursor (merge-pathnames "left_ptr" directory)
                                (list (solid-image :width 1 :height 1 :pixel 0))))
           (octets (xc:cursor-image-octets (first (xc:read-xcursor-file path)))))
      (ok (every #'zerop octets)
          "a transparent pixel is four zero bytes, not a black one"))))

(deftest the-size-a-caller-asks-for-picks-the-closest-picture
  (with-directory (directory)
    (let* ((path (write-xcursor (merge-pathnames "left_ptr" directory)
                                (list (solid-image :nominal 24)
                                      (solid-image :nominal 32)
                                      (solid-image :nominal 48))))
           (images (xc:read-xcursor-file path)))
      (ok (equal '(24 32 48) (mapcar #'xc:cursor-image-nominal images))
          "the pictures come back smallest first, whatever order the file wrote them")
      (ok (= 32 (xc:cursor-image-nominal (xc:choose-cursor-image images 30)))
          "30 is nearer 32 than 24")
      (ok (= 24 (xc:cursor-image-nominal (xc:choose-cursor-image images 20)))
          "20 is nearest the smallest")
      (ok (= 48 (xc:cursor-image-nominal (xc:choose-cursor-image images 60)))
          "and a size past every picture takes the largest")
      (ok (= 32 (xc:cursor-image-nominal (xc:choose-cursor-image images 28)))
          "a tie goes to the larger picture"))))

(deftest a-file-that-is-not-a-cursor-is-refused
  (with-directory (directory)
    (let ((path (merge-pathnames "not-a-cursor" directory)))
      (with-open-file (stream path :direction :output :if-exists :supersede
                                   :if-does-not-exist :create)
        (write-string "hello, this is not a cursor" stream))
      (ok (handler-case (progn (xc:read-xcursor-file path) nil)
            (xc:xcursor-error () t))
          "a file with no magic is a condition, not a cursor"))
    (let ((path (merge-pathnames "short" directory)))
      (with-open-file (stream path :direction :output :if-exists :supersede
                                   :if-does-not-exist :create
                                   :element-type '(unsigned-byte 8))
        (write-sequence (make-array 4 :element-type '(unsigned-byte 8)
                                      :initial-element 0)
                        stream))
      (ok (handler-case (progn (xc:read-xcursor-file path) nil)
            (xc:xcursor-error () t))
          "and so is a file too short to hold a header"))))

(deftest a-file-with-no-picture-in-it-is-refused
  (with-directory (directory)
    (let* ((path (merge-pathnames "empty" directory))
           (bytes (make-array 16 :element-type '(unsigned-byte 8))))
      (put-le32 bytes 0 #x72756358)
      (put-le32 bytes 4 16)
      (put-le32 bytes 8 #x00010000)
      (put-le32 bytes 12 0)
      (with-open-file (stream path :direction :output :if-exists :supersede
                                   :if-does-not-exist :create
                                   :element-type '(unsigned-byte 8))
        (write-sequence bytes stream))
      (ok (handler-case (progn (xc:read-xcursor-file path) nil)
            (xc:xcursor-error () t))
          "a theme file with only comments is not a picture"))))

(deftest a-picture-with-pixels-missing-is-refused
  (with-directory (directory)
    (let* ((path (merge-pathnames "truncated" directory))
           (bytes (xcursor-file-bytes (list (solid-image :width 4 :height 4)))))
      ;; Cut the file two pixels short: the header promises more than the file has.
      (with-open-file (stream path :direction :output :if-exists :supersede
                                   :if-does-not-exist :create
                                   :element-type '(unsigned-byte 8))
        (write-sequence (subseq bytes 0 (- (length bytes) 8)) stream))
      (ok (handler-case (progn (xc:read-xcursor-file path) nil)
            (xc:xcursor-error () t))
          "a truncated image is reported rather than read past the end"))))

;;; ---------------------------------------------------------------------------
;;; Sizes
;;; ---------------------------------------------------------------------------

(deftest a-cursor-picture-can-be-made-bigger
  (let ((octets (make-array 16 :element-type '(unsigned-byte 8) :initial-element 7)))
    ;; A 2x2 picture, all 7s, at twice its size: each pixel is a 2x2 block.
    (multiple-value-bind (scaled width height hotspot-x hotspot-y)
        (xc:scale-cursor-image octets 2 2 4 :hotspot-x 1 :hotspot-y 1)
      (ok (and (= 4 width) (= 4 height)) "the picture is the size asked for")
      (ok (= 64 (length scaled)) "four bytes per pixel")
      (ok (every (lambda (byte) (= 7 byte)) scaled) "and every pixel was copied")
      (ok (and (= 2 hotspot-x) (= 2 hotspot-y))
          "the hotspot travels with its pixel")))
  (multiple-value-bind (scaled width height hotspot-x hotspot-y)
      (xc:scale-cursor-image (make-array 16 :element-type '(unsigned-byte 8)) 2 2 2
                             :hotspot-x 1 :hotspot-y 1)
    (declare (ignore width height hotspot-x hotspot-y))
    (ok (= 16 (length scaled)) "a picture already the right size comes back unchanged")))

(deftest a-cursor-size-must-be-a-positive-whole-number
  (ok (handler-case (progn (xc:scale-cursor-image (make-array 16 :element-type '(unsigned-byte 8))
                                                  2 2 0)
                            nil)
        (error () t))
      "zero is not a size")
  (ok (handler-case (progn (xc:scale-cursor-image (make-array 16 :element-type '(unsigned-byte 8))
                                                  0 2 4)
                            nil)
        (error () t))
      "and a picture with no width is not a picture"))

;;; ---------------------------------------------------------------------------
;;; Themes on disk
;;; ---------------------------------------------------------------------------

(deftest a-theme-is-a-directory-of-named-files
  (with-directory (directory)
    (let ((cursors (merge-pathnames "Test/cursors/" directory)))
      (ensure-directories-exist cursors)
      (write-xcursor (merge-pathnames "left_ptr" cursors) (list (solid-image)))
      (ok (equal (merge-pathnames "Test/cursors/left_ptr" directory)
                 (xc:cursor-theme-file "Test" "left_ptr" :directories (list directory)))
          "the file is found under <dir>/<theme>/cursors/<name>")
      (write-xcursor (merge-pathnames "Mixed_Case" cursors) (list (solid-image)))
      (ok (probe-file (xc:cursor-theme-file "Test" "Mixed_Case" :directories (list directory)))
          "the exact name is tried first")
      (ok (null (xc:cursor-theme-file "Test" "hand2" :directories (list directory)))
          "a name the theme does not have is NIL, not an error")
      (ok (null (xc:cursor-theme-file "NoSuchTheme" "left_ptr" :directories (list directory)))
          "and so is a theme that is not there"))))

(deftest a-theme-name-cannot-walk-out-of-the-directory
  (with-directory (directory)
    (dolist (theme '(".." "." "a/b" "/etc" "a\\b"))
      (ok (null (xc:cursor-theme-file theme "left_ptr" :directories (list directory)))
          (format nil "~S is not a theme name" theme)))))

(deftest a-theme-file-is-read-at-the-size-a-caller-wants
  (with-directory (directory)
    (let ((path (write-xcursor (merge-pathnames "left_ptr" directory)
                               (list (solid-image :nominal 24 :width 24 :height 24)
                                     (solid-image :nominal 48 :width 48 :height 48)))))
      (let ((image (xc:xcursor-file-image path :size 48)))
        (ok (= 48 (xc:cursor-image-width image))
            "the picture filed at 48 is the one a 48-pixel request gets")))))

(defun set-test-environment (name value)
  "Set the environment variable NAME to VALUE, or remove it when VALUE is NIL."
  (if value
      (setf (uiop:getenv name) value)
      #+sbcl (sb-posix:unsetenv name)
      #-sbcl (setf (uiop:getenv name) "")))

(defmacro with-test-environment ((&rest pairs) &body body)
  "Run BODY with environment variables set from PAIRS, restoring them after."
  (let ((previous (gensym "PREVIOUS")))
    `(let ((,previous (list
                       ,@(mapcar (lambda (pair)
                                   `(cons ,(first pair)
                                          (uiop:getenv ,(first pair))))
                                 pairs))))
       (unwind-protect
            (progn
              ,@(mapcar (lambda (pair)
                          `(set-test-environment ,(first pair) ,(second pair)))
                        pairs)
              ,@body)
         (dolist (entry ,previous)
           (set-test-environment (car entry) (cdr entry)))))))

(deftest theme-directories-join-onto-each-base
  (with-test-environment (("XCURSOR_PATH" "/opt/xc:/more/xc")
                          ("HOME" "/home/tester")
                          ("XDG_DATA_HOME" "/data/tester")
                          ("XDG_DATA_DIRS" "/usr/local/share:/usr/share"))
    (ok (equal '("/opt/xc/" "/more/xc/" "/home/tester/.icons/"
                 "/data/tester/icons/" "/home/tester/.local/share/icons/"
                 "/usr/local/share/icons/" "/usr/share/icons/"
                 "/usr/share/pixmaps/")
               (xc:cursor-theme-directories))
        "each relative part is appended to its base directory, not merged into its name")))

(deftest a-theme-is-found-through-the-default-directories
  (with-directory (directory)
    (let* ((home (merge-pathnames "home/" directory))
           (data (merge-pathnames "data/" directory))
           (share (merge-pathnames "dirs/share/" directory)))
      (ensure-directories-exist home)
      (ensure-directories-exist data)
      (ensure-directories-exist share)
      (let ((under-home (merge-pathnames ".icons/HomeTheme/cursors/" home))
            (under-data (merge-pathnames "icons/DataTheme/cursors/" data))
            (under-share (merge-pathnames "icons/ShareTheme/cursors/" share)))
        (ensure-directories-exist under-home)
        (ensure-directories-exist under-data)
        (ensure-directories-exist under-share)
        (write-xcursor (merge-pathnames "hand2" under-home) (list (solid-image)))
        (write-xcursor (merge-pathnames "left_ptr" under-data) (list (solid-image)))
        (write-xcursor (merge-pathnames "left_ptr" under-share) (list (solid-image)))
        (with-test-environment (("XCURSOR_PATH" nil)
                                ("HOME" (namestring home))
                                ("XDG_DATA_HOME" (namestring data))
                                ("XDG_DATA_DIRS" (namestring share)))
          (ok (probe-file (xc:cursor-theme-file "HomeTheme" "hand2"))
              "$HOME/.icons is searched")
          (ok (probe-file (xc:cursor-theme-file "DataTheme" "left_ptr"))
              "$XDG_DATA_HOME/icons is searched")
          (ok (probe-file (xc:cursor-theme-file "ShareTheme" "left_ptr"))
              "$XDG_DATA_DIRS/icons is searched"))))))
