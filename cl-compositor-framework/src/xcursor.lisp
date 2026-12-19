;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; cf.backend.xcursor: cursor pictures out of a theme
;;;;
;;;; An X cursor theme is a directory of files under <theme>/cursors/, each named after
;;;; the X cursor name a toolkit asks for -- left_ptr, sb_h_double_arrow, hand2 -- and
;;;; each is an Xcursor file: a small binary containing the same picture at several
;;;; nominal sizes.  There is no library here and no fork: the format is four integers of
;;;; header, a table of chunks and one chunk per size, so reading it is reading bytes.
;;;;
;;;; Three things about the format are worth stating, because getting one wrong is a
;;;; cursor that is the wrong colour rather than an error.
;;;;
;;;;   1. Every integer is little-endian, whatever the machine.  The files travel
;;;;      between machines, so the format fixes the byte order rather than inheriting
;;;;      it, and a reader that trusted the host would work on x86 and nowhere else.
;;;;
;;;;   2. The pixels are ARGB32 with straight alpha.  Wayland's shm format is
;;;;      premultiplied, so every pixel is multiplied by its own alpha on the way in;
;;;;      skipping that step makes a translucent cursor glow.
;;;;
;;;;   3. A size is a *nominal* number: themes ship what they ship, often 24 and 32 and
;;;;      nothing else, so a request for 26 picks the closest picture rather than failing.
;;;;      The image's own width and height are the truth about its pixels.
;;;;
;;;; The file format: magic "Xcur", header size, version, number of chunks; then each
;;;; chunk is (type, subtype, offset) and the offset points at a chunk header
;;;; (header size, type, subtype, version, width, height, hotspot X, hotspot Y, delay)
;;;; followed by width x height pixels.  Only image chunks are read; a comment chunk is
;;;; skipped, which is what makes the reader work on the themes that carry one.

(in-package #:cl-user)

(in-package #:cf.backend.xcursor)

;;; ---------------------------------------------------------------------------
;;; Conditions
;;; ---------------------------------------------------------------------------

(define-condition xcursor-error (error)
  ((path :initarg :path :initform nil :reader xcursor-error-path)
   (detail :initarg :detail :initform nil :reader xcursor-error-detail))
  (:report
   (lambda (condition stream)
     (format stream "~@[~A: ~]~A"
             (xcursor-error-path condition)
             (or (xcursor-error-detail condition) "the cursor file cannot be read"))))
  (:documentation
   "An Xcursor file that is not one, or one that cannot be believed.

PATH is the file, when there is one, and DETAIL says what was wrong with it.  A caller
that would rather draw its own picture catches this and does: a theme is a preference,
and a broken one is not worth a session."))

(defun xcursor-fail (path control &rest arguments)
  "Signal XCURSOR-ERROR about PATH, formatted from CONTROL and ARGUMENTS."
  (error 'xcursor-error :path (and path (namestring path))
                        :detail (apply #'format nil control arguments)))

;;; ---------------------------------------------------------------------------
;;; The file
;;; ---------------------------------------------------------------------------

(defconstant +xcursor-magic+ #x72756358 "The four bytes \"Xcur\", little-endian.")
(defconstant +xcursor-image-type+ #xfffd0002
  "The chunk type of an image.  Comments are #xFFFE0001 and are skipped.")
(defconstant +xcursor-file-header-size+ 16
  "The minimum file header: magic, header size, version, chunk count.")
(defconstant +xcursor-toc-entry-size+ 12 "One table-of-contents entry: type, subtype, offset.")
(defconstant +xcursor-image-header-size+ 36
  "An image chunk's header, before its pixels.")

(defstruct (cursor-image (:constructor make-cursor-image
                            (&key nominal width height hotspot-x hotspot-y octets)))
  "One picture out of a theme: its nominal size, its pixels and where it points.

NOMINAL is the size the theme filed it under, which is what a request is matched against;
WIDTH and HEIGHT are its actual pixels.  HOTSPOT-X and HOTSPOT-Y are in pixels, from the
top left.  OCTETS are premultiplied ARGB8888, row-major, four bytes per pixel."
  (nominal 0 :type (unsigned-byte 32))
  (width 0 :type (unsigned-byte 32))
  (height 0 :type (unsigned-byte 32))
  (hotspot-x 0 :type (integer 0))
  (hotspot-y 0 :type (integer 0))
  octets)

(defun read-le32 (bytes offset)
  "The 32-bit little-endian integer at OFFSET in BYTES."
  (unless (<= (+ offset 4) (length bytes))
    (xcursor-fail nil "the file ends in the middle of a word"))
  (logior (aref bytes offset)
          (ash (aref bytes (+ offset 1)) 8)
          (ash (aref bytes (+ offset 2)) 16)
          (ash (aref bytes (+ offset 3)) 24)))

(defun premultiply-pixels (bytes offset count)
  "COUNT premultiplied ARGB8888 pixels read from BYTES at OFFSET.

The file holds straight ARGB32 and Wayland's shm format is premultiplied, so each channel
is multiplied by the pixel's own alpha.  A fully transparent pixel becomes zero, which is
what makes a cursor's transparent border transparent rather than black."
  (let ((octets (make-array (* 4 count) :element-type '(unsigned-byte 8))))
    (loop for index below count
          for source = (+ offset (* 4 index))
          for pixel = (read-le32 bytes source)
          for alpha = (ldb (byte 8 24) pixel)
          for destination = (* 4 index)
          ;; The file's word is AARRGGBB with the blue channel in the low byte, which is
          ;; the same order the octets take; only the three colour channels are scaled.
          do (setf (aref octets destination)
                   (if (zerop alpha) 0 (floor (* (ldb (byte 8 0) pixel) alpha) 255))
                   (aref octets (+ destination 1))
                   (if (zerop alpha) 0 (floor (* (ldb (byte 8 8) pixel) alpha) 255))
                   (aref octets (+ destination 2))
                   (if (zerop alpha) 0 (floor (* (ldb (byte 8 16) pixel) alpha) 255))
                   (aref octets (+ destination 3))
                   alpha))
    octets))

(defun read-xcursor-file (path)
  "The pictures in the Xcursor file at PATH, smallest nominal size first.

Signals XCURSOR-ERROR when the file is not an Xcursor file, when a chunk points outside
it, or when it holds no image at all.  Comment chunks are skipped, because a theme is
allowed to explain itself."
  (let ((bytes (with-open-file (stream path :element-type '(unsigned-byte 8)
                                           :if-does-not-exist nil)
                 (unless stream
                   (xcursor-fail path "there is no such file"))
                 (let ((bytes (make-array (file-length stream)
                                          :element-type '(unsigned-byte 8))))
                   (read-sequence bytes stream)
                   bytes))))
    (when (< (length bytes) +xcursor-file-header-size+)
      (xcursor-fail path "the file is too short to be a cursor"))
    (unless (= +xcursor-magic+ (read-le32 bytes 0))
      (xcursor-fail path "the file does not start with the Xcursor magic"))
    (let* ((header-size (read-le32 bytes 4))
           (count (read-le32 bytes 12))
           (images '()))
      (when (< header-size +xcursor-file-header-size+)
        (xcursor-fail path "the file's header size is ~D" header-size))
      (loop for index below count
            for entry = (+ header-size (* index +xcursor-toc-entry-size+))
            do (when (> (+ entry +xcursor-toc-entry-size+) (length bytes))
                 (xcursor-fail path "the table of contents runs past the end"))
               (let ((type (read-le32 bytes entry))
                     (position (read-le32 bytes (+ entry 8))))
                 (when (= type +xcursor-image-type+)
                   (push (read-image-chunk path bytes position) images))))
      (when (null images)
        (xcursor-fail path "the file holds no cursor image"))
      (stable-sort images #'< :key #'cursor-image-nominal))))

(defun read-image-chunk (path bytes position)
  "The picture whose image chunk starts at POSITION in BYTES."
  (when (> (+ position +xcursor-image-header-size+) (length bytes))
    (xcursor-fail path "an image chunk starts past the end of the file"))
  (let* ((header-size (read-le32 bytes position))
         (type (read-le32 bytes (+ position 4)))
         (nominal (read-le32 bytes (+ position 8)))
         (width (read-le32 bytes (+ position 16)))
         (height (read-le32 bytes (+ position 20)))
         (hotspot-x (read-le32 bytes (+ position 24)))
         (hotspot-y (read-le32 bytes (+ position 28))))
    (unless (= type +xcursor-image-type+)
      (xcursor-fail path "an image chunk is not an image"))
    (unless (and (plusp width) (plusp height))
      (xcursor-fail path "an image is ~D by ~D pixels" width height))
    (when (< header-size +xcursor-image-header-size+)
      (xcursor-fail path "an image header is ~D bytes" header-size))
    (let ((pixels (+ position header-size))
          (count (* width height)))
      (when (> (+ pixels (* 4 count)) (length bytes))
        (xcursor-fail path "an image's pixels run past the end of the file"))
      (make-cursor-image :nominal (if (plusp nominal) nominal (max width height))
                         :width width :height height
                         :hotspot-x (min hotspot-x (1- width))
                         :hotspot-y (min hotspot-y (1- height))
                         :octets (premultiply-pixels bytes pixels count)))))

(defun choose-cursor-image (images size)
  "The picture in IMAGES that suits SIZE best, or NIL when there are none.

The closest nominal size wins, and a tie goes to the larger picture, because a cursor
drawn a little too big looks like a cursor and one drawn too small looks like a smudge.
SIZE is in the theme's nominal units, which are pixels at scale 1."
  (when images
    (reduce (lambda (best image)
              (let ((best-distance (abs (- (cursor-image-nominal best) size)))
                    (image-distance (abs (- (cursor-image-nominal image) size))))
                (cond ((< image-distance best-distance) image)
                      ((and (= image-distance best-distance)
                            (or (> (cursor-image-nominal image)
                                   (cursor-image-nominal best))
                                (and (= (cursor-image-nominal image)
                                        (cursor-image-nominal best))
                                     (> (cursor-image-width image)
                                        (cursor-image-width best)))))
                       image)
                      (t best))))
            images)))

(defun xcursor-file-image (path &key (size 24))
  "The picture the Xcursor file at PATH has for SIZE, as a CURSOR-IMAGE."
  (choose-cursor-image (read-xcursor-file path) size))

;;; ---------------------------------------------------------------------------
;;; Sizes
;;; ---------------------------------------------------------------------------

(defun scale-cursor-image (octets width height size &key (hotspot-x 0) (hotspot-y 0))
  "OCTETS, WIDTH x HEIGHT, resampled to SIZE x SIZE and returned with its new hotspot.

Returns five values: the octets, the new width and height, and the hotspot.  The
resampling is nearest neighbour, which is what a pixel-art cursor wants: a 16-pixel table
at 32 is each pixel twice, not a blur.  A hotspot is moved with its pixel, so an arrow
whose tip is the corner keeps the corner and a centred shape stays centred."
  (unless (and (plusp width) (plusp height))
    (error "a cursor image is ~D by ~D pixels" width height))
  (unless (and (integerp size) (plusp size))
    (error "a cursor size is a positive integer, not ~S" size))
  (if (and (= size width) (= size height))
      (values octets width height hotspot-x hotspot-y)
      (let ((scaled (make-array (* 4 size size) :element-type '(unsigned-byte 8))))
        (loop for y below size
              for source-y = (min (1- height) (floor (* y height) size))
              do (loop for x below size
                       for source-x = (min (1- width) (floor (* x width) size))
                       for source = (* 4 (+ source-x (* width source-y)))
                       for destination = (* 4 (+ x (* size y)))
                       do (setf (aref scaled destination) (aref octets source)
                                (aref scaled (+ destination 1)) (aref octets (+ source 1))
                                (aref scaled (+ destination 2)) (aref octets (+ source 2))
                                (aref scaled (+ destination 3)) (aref octets (+ source 3)))))
        (values scaled size size
                (min (1- size) (floor (* hotspot-x (/ size width))))
                (min (1- size) (floor (* hotspot-y (/ size height))))))))

;;; ---------------------------------------------------------------------------
;;; Themes on disk
;;; ---------------------------------------------------------------------------

(defun cursor-theme-directories ()
  "The directories a theme may live in, most specific first.

$XCURSOR_PATH comes first when it is set -- it is the variable libXcursor honours, with
one directory per colon-separated entry -- and then the places a person's icons are:
$HOME/.icons, $XDG_DATA_HOME/icons, $HOME/.local/share/icons, each entry of
$XDG_DATA_DIRS/icons, and /usr/share/pixmaps.  Duplicates are dropped and a directory
that does not exist is still listed: the caller only cares whether a file is under it.

Every base is made a directory pathname before the relative part is merged, because
MERGE-PATHNAMES reads a bare string like \"/usr/share\" as a *file name* and would
join it to \"icons/\" as \"/usr/icons/share\" -- a path no theme lives under.  That
bug hid /usr/share/icons and made SET-CURSOR fall back to the built-in tables."
  (let ((directories '()))
    (labels ((add (directory)
               (when directory
                 (let* ((text (if (stringp directory) directory (namestring directory)))
                        (directory (and (plusp (length text))
                                        (namestring
                                         (uiop:ensure-directory-pathname text)))))
                   (when (and directory
                              (not (member directory directories :test #'string=)))
                     (push directory directories)))))
             (under (base relative)
               (when (and base (plusp (length base)))
                 (merge-pathnames relative (uiop:ensure-directory-pathname base)))))
      (dolist (directory (uiop:split-string (or (uiop:getenv "XCURSOR_PATH") "")
                                            :separator ":"))
        (add directory))
      (let ((home (uiop:getenv "HOME"))
            (data-home (uiop:getenv "XDG_DATA_HOME")))
        (add (under home ".icons/"))
        (add (under data-home "icons/"))
        (add (under home ".local/share/icons/")))
      (dolist (base (uiop:split-string
                     (or (uiop:getenv "XDG_DATA_DIRS") "/usr/local/share:/usr/share")
                     :separator ":"))
        (add (under base "icons/")))
      (add "/usr/share/pixmaps"))
    (nreverse directories)))

(defun cursor-theme-file (theme name &key directories)
  "The file in THEME called NAME, or NIL: an exact name, then the name in lower case.

NAME is one X cursor name; DIRECTORIES defaults to CURSOR-THEME-DIRECTORIES.  The exact
name is tried first because some themes ship a file called README, and a lower-case copy
only because a few ship none and a case-insensitive filesystem makes the question moot.
Returns the pathname or NIL."
  (when (or (null theme) (zerop (length theme))
            (find #\/ theme) (find #\\ theme) (string= theme ".") (string= theme ".."))
    (return-from cursor-theme-file nil))
  (let ((directories (or directories (cursor-theme-directories))))
    (dolist (directory directories)
      (dolist (candidate (remove-duplicates (list name (string-downcase name))
                                            :test #'string=))
        (let ((path (merge-pathnames (format nil "~A/cursors/~A" theme candidate)
                                     (uiop:ensure-directory-pathname directory))))
          (when (probe-file path)
            (return-from cursor-theme-file path))))))
  nil)
