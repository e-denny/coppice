;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; Pictures for the cursor shapes a client can name (cursor-shape-v1).
;;;;
;;;; The protocol names a shape; the compositor draws the pixels.  This file is the
;;;; framework's default drawing: 16 x 16 tables in the same convention the built-in
;;;; arrow uses (X opaque black outline, W opaque white, anything else transparent),
;;;; turned into premultiplied ARGB8888 once and cached.  A compositor with its own
;;;; cursor theme specialises CURSOR-SHAPE-IMAGE or sets the scene's image itself.
;;;;
;;;; The shapes are grouped rather than drawn thirty-six times: the eight edge
;;;; resizes use the four double arrows, the four diagonal resizes use the two
;;;; diagonal arrows, and names with no distinct picture of their own -- a context
;;;; menu, help, a drag-and-drop alias -- fall back to the arrow.  What matters to a
;;;; client is that the shape it named is honoured and that the pointer points with
;;;; the right corner, not that every CSS name has unique art.

(in-package #:cf.backend.headless)

(defparameter +cursor-shape-size+ 16
  "The side of every cursor-shape picture, in layout pixels.

The same size as the built-in arrow, so the scene scales it the same way and a
hotspot in the middle of the box means the middle of the pointer.")

(defparameter +cursor-shape-tables+
  '((:text . ("................"
              "....XXXXXXXX...."
              "....XWWWWWWX...."
              "......XWWX......"
              "......XWWX......"
              "......XWWX......"
              "......XWWX......"
              "......XWWX......"
              "......XWWX......"
              "......XWWX......"
              "......XWWX......"
              "......XWWX......"
              "....XWWWWWWX...."
              "....XXXXXXXX...."
              "................"
              "................"))
    (:pointer . ("................"
                 "................"
                 "......XX........"
                 ".....XWWX......."
                 ".....XWWX......."
                 ".....XWWX......."
                 "..XX.XWWX.XX...."
                 ".XWWXXWWXXWWX..."
                 ".XWWXXWWXXWWX..."
                 ".XWWXXWWXXWWX..."
                 ".XWWXXWWXXWWX..."
                 "..XWWWWWWWWWX..."
                 "...XWWWWWWWX...."
                 "....XXXXXXX....."
                 "................"
                 "................"))
    (:grabbing . ("................"
                  "................"
                  "................"
                  "...XX.XX.XX....."
                  "..XWWXWWXWWX...."
                  "..XWWXWWXWWX...."
                  "..XWWWWWWWWXX..."
                  "..XWWWWWWWWWX..."
                  "..XWWWWWWWWWX..."
                  "...XWWWWWWWWX..."
                  "....XWWWWWWX...."
                  "....XXXXXXXX...."
                  "................"
                  "................"
                  "................"
                  "................"))
    (:crosshair . ("................"
                   "......X..X......"
                   "......X..X......"
                   "......X..X......"
                   "......X..X......"
                   "......X..X......"
                   "..XXXXXXXXXXXX.."
                   "..XWWWWWWWWWWX.."
                   "..XXXXXXXXXXXX.."
                   "......X..X......"
                   "......X..X......"
                   "......X..X......"
                   "......X..X......"
                   "......X..X......"
                   "................"
                   "................"))
    (:wait . ("................"
              "..XXXXXXXXXXXX.."
              "..XWWWWWWWWWWX.."
              "..XWWXXXXXXWWX.."
              "...XWWXXXXWWX..."
              "....XWWXXWWX...."
              ".....XWWWWX....."
              "......XWWX......"
              ".....XWWWWX....."
              "....XWWXXWWX...."
              "...XWWXXXXWWX..."
              "..XWWXXXXXXWWX.."
              "..XWWWWWWWWWWX.."
              "..XXXXXXXXXXXX.."
              "................"
              "................"))
    (:move . ("................"
              ".......X........"
              "......XWX......."
              ".....XWWWX......"
              "....XWWWWWX....."
              "...XWWXWWWWX...."
              "..XWWX.XWWWWX..."
              ".XWWWWXWWWWWWX.."
              "..XWWWWWWWWWX..."
              "...XWWWWWWWX...."
              "....XWWWWWX....."
              ".....XWWWX......"
              "......XWX......."
              ".......X........"
              "................"
              "................"))
    (:not-allowed . ("................"
                     ".....XXXXXX....."
                     "...XXWWWWWWXX..."
                     "..XWWWWWWWWWWX.."
                     ".XWWWWXXWWWWWWX."
                     ".XWWWXXWWWWWWWX."
                     "XWWWXXWWWWWWWWWX"
                     "XWWXXWWWWWWWWWWX"
                     "XWWXXWWWWWWWWWWX"
                     "XWWWXXWWWWWWWWWX"
                     ".XWWWXXWWWWWWWX."
                     ".XWWWWXXWWWWWWX."
                     "..XWWWWWWWWWWX.."
                     "...XXWWWWWWXX..."
                     ".....XXXXXX....."
                     "................"))
    (:ew-resize . ("................"
                   "................"
                   "................"
                   ".....X.....X...."
                   "....XWX...XWX..."
                   "...XWWX...XWWX.."
                   "..XWWWX...XWWWX."
                   ".XWWWWXWWWWWWWWX"
                   "..XWWWX...XWWWX."
                   "...XWWX...XWWX.."
                   "....XWX...XWX..."
                   ".....X.....X...."
                   "................"
                   "................"
                   "................"
                   "................"))
    (:ns-resize . ("......X..X......"
                   ".....XWXXWX....."
                   "....XWWXXWWX...."
                   "...XWWWXXWWWX..."
                   "..XWWWWXXWWWWX.."
                   ".XWWWWWXXWWWWWX."
                   ".XXXXXX..XXXXXX."
                   "................"
                   "................"
                   ".XXXXXX..XXXXXX."
                   ".XWWWWWXXWWWWWX."
                   "..XWWWWXXWWWWX.."
                   "...XWWWXXWWWX..."
                   "....XWWXXWWX...."
                   ".....XWXXWX....."
                   "......X..X......"))
    (:nwse-resize . ("................"
                     ".XXXXXXX........"
                     ".XWWWWX........."
                     ".XWWWX.........."
                     ".XWWWX.........."
                     ".XWXXWX........."
                     ".XX..XWX........"
                     ".X....XWX....X.."
                     ".......XWX..XX.."
                     "........XWXXWX.."
                     ".........XWWWX.."
                     ".........XWWWX.."
                     "........XWWWWX.."
                     ".......XXXXXXX.."
                     "................"
                     "................"))
    (:nesw-resize . ("................"
                     ".......XXXXXXX.."
                     "........XWWWWX.."
                     ".........XWWWX.."
                     "..........XWWX.."
                     ".........XWXWX.."
                     "........XWX.XX.."
                     ".X.....XWX...X.."
                     ".XX...XWX......."
                     ".XWX.XWX........"
                     ".XWWXWX........."
                     ".XWWWX.........."
                     ".XWWWWX........."
                     ".XXXXXXX........"
                     "................"
                     "................")))
  "The cursor pictures the framework draws, as ASCII tables.

Each is 16 rows of 16 characters.  The resize arrows are centred on the pointer;
the I-beam's hotspot is its middle; the hand's is the fingertip.")

(defparameter +cursor-shape-aliases+
  '((:vertical-text . :text)
    (:cell . :crosshair)
    (:grab . :pointer)
    (:progress . :wait)
    (:all-scroll . :move)
    (:all-resize . :move)
    (:no-drop . :not-allowed)
    (:e-resize . :ew-resize)
    (:w-resize . :ew-resize)
    (:col-resize . :ew-resize)
    (:n-resize . :ns-resize)
    (:s-resize . :ns-resize)
    (:row-resize . :ns-resize)
    (:ne-resize . :nesw-resize)
    (:sw-resize . :nesw-resize)
    (:nw-resize . :nwse-resize)
    (:se-resize . :nwse-resize)
    (:context-menu . :default)
    (:help . :default)
    (:alias . :default)
    (:copy . :default)
    (:dnd-ask . :default)
    (:zoom-in . :default)
    (:zoom-out . :default))
  "Names that share another shape's picture, so no name is left without an answer.")

(defparameter +cursor-shape-hotspots+
  '((:pointer . (6 2))
    (:grabbing . (7 7)))
  "The hotspot of shapes that do not point with the middle of their box.

Every shape not named here is centred on the pointer, which is right for a cross,
a resize arrow and a busy sign; the hand points with its fingertip and the arrow
with its corner (0,0).")

(defvar *cursor-shape-octets* (make-hash-table :test #'eq)
  "The octets each canonical shape was turned into, so a picture is built once.")

(defun resolve-cursor-shape (shape)
  "SHAPE with every alias followed to the picture that draws it."
  (let ((seen '()))
    (loop for alias = (cdr (assoc shape +cursor-shape-aliases+))
          while alias
          do (when (member shape seen)
               (error "cursor shape aliases form a cycle at ~S" shape))
             (push shape seen)
             (setf shape alias))
    shape))

(defun cursor-shape-table-octets (rows)
  "The premultiplied ARGB8888 octets ROWS describes, row-major."
  (unless (= (length rows) +cursor-shape-size+)
    (error "a cursor shape has ~D rows, not ~D" (length rows)
           +cursor-shape-size+))
  (let ((octets (make-array (* 4 +cursor-shape-size+ +cursor-shape-size+)
                            :element-type '(unsigned-byte 8)
                            :initial-element 0)))
    (loop for row in rows
          for y from 0
          do (unless (= (length row) +cursor-shape-size+)
               (error "a cursor row is ~D characters long, not ~D"
                      (length row) +cursor-shape-size+))
             (loop for character across row
                   for x from 0
                   for argb = (case character
                                (#\X #xFF000000)
                                (#\W #xFFFFFFFF)
                                (t 0))
                   when (plusp argb)
                     do (let ((offset (* 4 (+ x (* +cursor-shape-size+ y)))))
                          (setf (aref octets offset)       (ldb (byte 8 0) argb)
                                (aref octets (+ offset 1))  (ldb (byte 8 8) argb)
                                (aref octets (+ offset 2))  (ldb (byte 8 16) argb)
                                (aref octets (+ offset 3))  (ldb (byte 8 24) argb)))))
    octets))

(defgeneric cursor-shape-image-for (compositor shape)
  (:documentation
   "The picture COMPOSITOR draws for the cursor-shape name SHAPE.

SHAPE is a keyword from the cursor-shape protocol, such as :TEXT or :EW-RESIZE.  The
default answers the framework's own 16-pixel table (CURSOR-SHAPE-IMAGE), which is what a
session with no cursor theme and no size draws; a compositor that loads a theme or draws
bigger gives its own answers here, and the scene is told whichever picture comes back.

Answers five values -- octets, width, height, hotspot X and Y -- and a themed answer may
add SOURCE-WIDTH and SOURCE-HEIGHT, the picture's own pixel size when it is not the layout
box it is shown in (a 24-pixel theme picture in a 16-pixel box on a 3/2 output).

The seam exists because the protocol names a shape while the *art* is the session's: two
sessions on one machine may want their own theme, and a compositor that themed its arrow
and not its I-beam would be half a cursor.")
  (:method (compositor shape)
    (declare (ignore compositor))
    (cursor-shape-image shape)))

(defun cursor-shape-image (shape)
  "The picture for SHAPE as five values: octets, width, height, hotspot X and Y.

SHAPE is a keyword from the cursor-shape protocol.  :DEFAULT is the framework's
arrow, with its corner as the hotspot; every other name is drawn from a 16 x 16
table or aliased to one that is, and its hotspot is the shape's own (the middle of
an I-beam, the tip of a hand, the middle of a resize arrow).  An unknown name
answers the arrow rather than an error: the server has already refused values the
protocol does not define, and a compositor should not lose a pointer over art.
The octets are premultiplied ARGB8888 and cached until the image is rebuilt."
  (let ((canonical (resolve-cursor-shape shape)))
    (if (eq canonical :default)
        (values (scene:make-cursor-image) +cursor-shape-size+
                +cursor-shape-size+ 0 0)
        (let ((rows (cdr (assoc canonical +cursor-shape-tables+))))
          (unless rows
            (return-from cursor-shape-image (cursor-shape-image :default)))
          (let* ((octets (or (gethash canonical *cursor-shape-octets*)
                             (setf (gethash canonical *cursor-shape-octets*)
                                   (cursor-shape-table-octets rows))))
                 (hotspot (or (cdr (assoc canonical +cursor-shape-hotspots+))
                              (list 7 7))))
            (values octets +cursor-shape-size+ +cursor-shape-size+
                    (first hotspot) (second hotspot)))))))
