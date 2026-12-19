;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; What the pointer looks like: the shapes rattoon draws itself, and when.
;;;;
;;;; The framework draws a client's cursor image when the client installed one and its own
;;;; arrow otherwise.  It has no opinion about the pointer over something a *compositor*
;;;; offers rather than a client -- a boundary line, a floating window's edge -- and that is
;;;; where a resize arrow is the honest picture: it says what a press here would do.
;;;;
;;;; The shapes are 16 x 16 ASCII tables, the same convention the framework's arrow uses
;;;; (X is an opaque black outline, W opaque white, anything else transparent), and each
;;;; one is turned into premultiplied ARGB8888 octets once and kept.  A resize arrow is
;;;; centred on the pointer, so its hotspot is the middle of the box; the arrow points with
;;;; its corner, which is the framework's image and hotspot.
;;;;
;;;; A session may ask for a bigger pointer and for a theme (CURSOR.lisp's SET-CURSOR
;;;; section).  A theme is an X cursor directory on disk: the same name the X cursors use
;;;; -- left_ptr, sb_h_double_arrow, hand2 -- read by cf.backend.xcursor, which also
;;;; scales a picture to the size asked for.  The shape tables stay as the answer for a
;;;; session with no theme, and for any name a theme does not carry, because a missing
;;;; cursor file is a preference not met, not an error.
;;;;
;;;; Whether a shape is shown is the pointer policy's answer, and it lives with the drag
;;;; that it announces (DRAG.lisp): the gesture needs Super, so a shape is shown while the
;;;; modifier is held, and while a grab is in flight whoever owns the pointer keeps saying
;;;; what it is doing.

(in-package #:cl-user)

(in-package #:rattoon)

(defparameter +cursor-size+ 16
  "The side of a cursor image rattoon draws when a session names no size, in layout pixels.

The framework's arrow is the same size and is drawn at the output scale, so a shape here
grows with the output like every other part of a window.  SET-CURSOR replaces
it per session; this is what a session that says nothing gets.")

(defparameter +cursor-theme-names+
  '((:arrow . ("left_ptr" "default"))
    (:ew . ("sb_h_double_arrow" "ew-resize"))
    (:ns . ("sb_v_double_arrow" "ns-resize"))
    ;; Each corner names the theme's own corner file before the shared CSS diagonal:
    ;; themes such as Adwaita draw a distinct top-left, top-right, bottom-left and
    ;; bottom-right arrow, and using top_left_corner for the bottom-right corner puts
    ;; the arrow at the wrong end of the diagonal (D272).
    (:nw . ("top_left_corner" "nw-resize" "nwse-resize"))
    (:ne . ("top_right_corner" "ne-resize" "nesw-resize"))
    (:sw . ("bottom_left_corner" "sw-resize" "nesw-resize"))
    (:se . ("bottom_right_corner" "se-resize" "nwse-resize"))
    (:nwse . ("top_left_corner" "nwse-resize"))
    (:nesw . ("top_right_corner" "nesw-resize"))
    (:move . ("fleur" "move")))
  "The X cursor files a gesture shape is looked for under, best first.

The first name is the X one -- sb_h_double_arrow is the horizontal double arrow every
theme has -- and the second is the CSS name newer themes also ship.  A corner has four
names because X cursor themes distinguish the four corners (top_left_corner,
top_right_corner, bottom_left_corner, bottom_right_corner) and some draw a one-ended
arrow pointing out of that corner; the shared diagonal name is the last fallback for a
theme that only carries the CSS names.  A theme that has none of them falls back to the
shape table, which is why this list is a preference and not a requirement.")

(defparameter +cursor-shape-theme-names+
  '((:default . ("left_ptr" "default"))
    (:text . ("xterm" "text"))
    (:vertical-text . ("xterm" "text"))
    (:crosshair . ("crosshair" "cross"))
    (:cell . ("crosshair" "cross"))
    (:pointer . ("hand2" "pointer"))
    (:grabbing . ("hand1" "grabbing"))
    (:grab . ("hand1" "grab"))
    (:move . ("fleur" "move"))
    (:all-scroll . ("fleur" "move"))
    (:ew-resize . ("sb_h_double_arrow" "ew-resize"))
    (:col-resize . ("sb_h_double_arrow" "ew-resize"))
    (:ns-resize . ("sb_v_double_arrow" "ns-resize"))
    (:row-resize . ("sb_v_double_arrow" "ns-resize"))
    (:nwse-resize . ("top_left_corner" "nwse-resize"))
    (:nesw-resize . ("top_right_corner" "nesw-resize"))
    (:not-allowed . ("X_cursor" "not-allowed"))
    (:no-drop . ("X_cursor" "not-allowed"))
    (:wait . ("watch" "wait"))
    (:progress . ("left_ptr_watch" "progress"))
    (:help . ("question_arrow" "help"))
    (:context-menu . ("left_ptr" "context-menu")))
  "The X cursor files a named shape from cursor-shape-v1 is looked for under.

The keys are the protocol's names and the values the X cursor names a theme stores; a
name not listed here, or a theme that has none of the names, falls back to the
framework's picture, which is what a session with no theme draws anyway.")

(defparameter +cursor-shape-tables+
  '((:ew . ("................"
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
    (:ns . ("......X..X......"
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
    (:nwse . ("................"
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
    (:nesw . ("................"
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
    )
  "The shapes rattoon draws, as ASCII tables, 16 rows of 16 characters.

The :EW and :NS tables are the two axis arrows a boundary line asks for; the two
diagonal tables are shared by a floating window's four corners (:NW and :SE use the
nwse diagonal, :NE and :SW the nesw one); :MOVE is a floating window's body, where a drag
moves the window rather than resizing it.  A theme's own top/bottom corner files, when
it has them, are looked up before these shared pictures.  The arrow itself is the
framework's, because it is also what a scene with no policy draws.")

(defvar *cursor-images* (make-hash-table :test #'equal)
  "The octets each (SHAPE SIZE THEME) was turned into, so a picture is built once.

The key is a list, because the same shape at two sizes and under two themes is three
pictures and a table keyed by the shape alone would hand back the wrong one.")

(defun cursor-table-octets (rows)
  "The premultiplied ARGB8888 octets ROWS describes, row-major.

Both colours are opaque, so premultiplied and straight are the same numbers; an
unrecognised character is transparent."
  (unless (= (length rows) +cursor-size+)
    (error "a cursor shape has ~D rows, not ~D" (length rows) +cursor-size+))
  (let ((octets (make-array (* 4 +cursor-size+ +cursor-size+)
                            :element-type '(unsigned-byte 8)
                            :initial-element 0)))
    (loop for row in rows
          for y from 0
          do (unless (= (length row) +cursor-size+)
               (error "a cursor row is ~D characters long, not ~D"
                      (length row) +cursor-size+))
             (loop for character across row
                   for x from 0
                   for argb = (case character
                                (#\X #xFF000000)
                                (#\W #xFFFFFFFF)
                                (t 0))
                   when (plusp argb)
                     do (let ((offset (* 4 (+ x (* +cursor-size+ y)))))
                          (setf (aref octets offset)       (ldb (byte 8 0) argb)
                                (aref octets (+ offset 1))  (ldb (byte 8 8) argb)
                                (aref octets (+ offset 2))  (ldb (byte 8 16) argb)
                                (aref octets (+ offset 3))  (ldb (byte 8 24) argb)))))
    octets))

(defun cursor-size (&optional (compositor *compositor*))
  "The side of COMPOSITOR's cursor, in layout pixels: its own setting, or 16."
  (or (and compositor (compositor-cursor-size compositor)) +cursor-size+))

(defun cursor-theme (&optional (compositor *compositor*))
  "The X cursor theme COMPOSITOR draws with, or NIL for the built-in shapes."
  (and compositor (compositor-cursor-theme compositor)))

(defun cursor-theme-scale (&optional (compositor *compositor*))
  "The largest output scale COMPOSITOR has, for choosing a theme's picture.

A theme files its pictures by nominal size, and on a 2x screen the picture that fills a
24-pixel cursor is the one filed as 48; asking for the layout size would pick a picture
the renderer then has to enlarge, which is the blur the size setting exists to avoid."
  (let ((outputs (and compositor (compositor-outputs compositor))))
    (if outputs
        (reduce #'max outputs :key #'output-scale :initial-value 1)
        1)))

(defun theme-image-picture (path size scale)
  "PATH's picture for a cursor SIZE layout pixels wide on a SCALE-times screen.

Returns seven values: the premultiplied octets, the layout box to present them in, the
hotspot, and the picture's own pixel size.  The theme's picture is chosen by the *device*
size -- SIZE times SCALE, rounded -- because a theme files its art by nominal size, so the
picture that fills the box is the one filed at the size the screen will draw.  At a
fractional scale that picture has more pixels than the box: a 16-pixel cursor at 3/2
picks the theme's 24-pixel art and fills a 16x16 layout box, so the scene is told 24 as
the source size and samples it down to the 24 device pixels the box occupies."
  (let* ((image (cf.backend.xcursor:xcursor-file-image path :size (round (* size scale))))
         (native-width (cf.backend.xcursor:cursor-image-width image))
         (native-height (cf.backend.xcursor:cursor-image-height image))
         (width (max 1 (round (* size (/ native-width native-height)))))
         (height size))
    (values (cf.backend.xcursor:cursor-image-octets image)
            width height
            (round (* (cf.backend.xcursor:cursor-image-hotspot-x image)
                      (/ width native-width)))
            (round (* (cf.backend.xcursor:cursor-image-hotspot-y image)
                      (/ height native-height)))
            native-width
            native-height)))

(defvar *cursor-theme-directories* nil
  "Where a theme is looked for, or NIL for the system's own places.

A list of directories, each holding theme directories as an icon directory does.  NIL
asks cf.backend.xcursor, which reads XCURSOR_PATH and the XDG icon directories; a test
binds this to a directory of its own so the answer does not depend on the machine.")

(defun cursor-theme-directories ()
  "The directories a cursor theme is looked for in."
  (or *cursor-theme-directories* (cf.backend.xcursor:cursor-theme-directories)))

(defun theme-cursor-image (compositor shape names)
  "SHAPE from COMPOSITOR's theme, looked up as NAMES, or NIL.

NIL means the session has no theme, the theme has no file for any of NAMES, or the file is
not one this build can read: a cursor is a preference, so a miss is the shape table's turn
rather than an error the session has to survive."
  (let ((theme (cursor-theme compositor)))
    (when theme
      (dolist (name names)
        (let ((path (cf.backend.xcursor:cursor-theme-file
                     theme name :directories (cursor-theme-directories))))
          (when path
            (handler-case
                (multiple-value-bind (octets width height hotspot-x hotspot-y
                                      source-width source-height)
                    (theme-image-picture path (cursor-size compositor)
                                         (cursor-theme-scale compositor))
                  (return-from theme-cursor-image
                    (values octets width height hotspot-x hotspot-y
                            source-width source-height)))
              (cf.backend.xcursor:xcursor-error (condition)
                (srv:log-message :debug "cursor: ~A is not usable: ~A"
                                 path condition))))))))
  nil)

(defun built-in-cursor-shape (shape)
  "The shape-table key whose art SHAPE draws with when no theme supplies a picture.

The built-in art is the two symmetric diagonals, so the four oriented corner names
share them: NW and SE use the :NWSE rows and NE and SW the :NESW rows.  The theme lookup
used the oriented name already, so a theme with distinct corner files never reaches
here."
  (case shape
    ((:nw :se :nwse) :nwse)
    ((:ne :sw :nesw) :nesw)
    (t shape)))

(defun built-in-cursor-image (compositor shape)
  "SHAPE from the shape tables, resized to COMPOSITOR's cursor size."
  (let* ((size (cursor-size compositor))
         (cached (gethash (list shape size) *cursor-images*)))
    (unless cached
      (setf cached
            (if (eq shape :arrow)
                (scale-arrow-image size)
                (let ((rows (cdr (assoc (built-in-cursor-shape shape)
                                        +cursor-shape-tables+))))
                  (unless rows
                    (error "no cursor shape named ~S; the shapes are ~{~S~^, ~} and :ARROW"
                           shape (mapcar #'car +cursor-shape-tables+)))
                  (multiple-value-list
                   (cf.backend.xcursor:scale-cursor-image
                    (cursor-table-octets rows) +cursor-size+ +cursor-size+ size
                    :hotspot-x (floor +cursor-size+ 2) :hotspot-y (floor +cursor-size+ 2))))))
      (setf (gethash (list shape size) *cursor-images*) cached))
    (values-list cached)))

(defun scale-arrow-image (size)
  "The framework's arrow, resized to SIZE layout pixels, pointing with its corner."
  (multiple-value-list
   (cf.backend.xcursor:scale-cursor-image
    (cf.scene:make-cursor-image) +cursor-size+ +cursor-size+ size)))

(defun cursor-image (shape &optional (compositor *compositor*))
  "The octets, size and hotspot of SHAPE for COMPOSITOR.

Returns five values: the premultiplied ARGB8888 octets, the width, the height and the
hotspot's X and Y.  :ARROW is the framework's own picture, pointing with its corner; every
other shape is centred on the pointer, because a double arrow that pointed with its corner
would be eight pixels away from the edge it is about.  A session with a theme takes the
picture from it when the theme has the name, and the shape tables answer otherwise; both
are sized to the session's cursor size.  Built once per shape, size and theme, and kept."
  ;; Not OR: it keeps only the primary value, and the box, the hotspot and the
  ;; picture's own size are the other values this answers with.
  (multiple-value-bind (octets width height hotspot-x hotspot-y source-width source-height)
      (theme-cursor-image compositor shape (cdr (assoc shape +cursor-theme-names+)))
    (if octets
        (values octets width height hotspot-x hotspot-y source-width source-height)
        (multiple-value-bind (built-in-octets built-in-width built-in-height
                              built-in-x built-in-y)
            (built-in-cursor-image compositor shape)
          (values built-in-octets built-in-width built-in-height built-in-x built-in-y
                  built-in-width built-in-height)))))

(defun set-cursor-shape (shape &optional (compositor *compositor*) &key force)
  "Make SHAPE the picture COMPOSITOR draws as the pointer, and return SHAPE.

FORCE draws the picture again even when SHAPE is already the current one, which is what a
configuration change needs: the shape did not change, its size or its theme did.

The image is the compositor's own, so the scene's override flag is on for every shape but
:ARROW: over a client that installed its own cursor -- an I-beam over text -- the picture
the compositor is choosing is the answer to a question the client cannot answer, namely
what a press under this modifier would do.  The flag is off for the arrow, so a client's
cursor is drawn again as soon as the compositor has nothing to say.  A change asks for a
frame, because the pointer is part of the next one and no client damaged anything.

A shape that is already the current one is left alone: a motion across a boundary is many
events and one picture."
  (when compositor
    (unless (and (eq shape (compositor-cursor-shape compositor))
                 (not force))
      (multiple-value-bind (octets width height hotspot-x hotspot-y
                            source-width source-height)
          (cursor-image shape compositor)
        (let ((scene (cf:compositor-scene compositor)))
          (scene:set-scene-cursor-image scene octets width height
                                        :hotspot-x hotspot-x :hotspot-y hotspot-y
                                        :source-width source-width
                                        :source-height source-height)
          (setf (scene:scene-cursor-override-p scene) (not (eq shape :arrow)))))
      (setf (compositor-cursor-shape compositor) shape)
      (cf:request-frame compositor))
    shape))

(defmethod cf:cursor-shape-image-for ((compositor rattoon-compositor) shape)
  "A named shape a client asked for, from COMPOSITOR's theme and at its size.

The theme's file wins when it has one of the names the shape goes by; otherwise the
framework's table answers, scaled to the session's cursor size.  A session with neither a
theme nor a size draws exactly the framework's 16-pixel picture, which is the picture a
compositor with no cursor settings has always drawn."
  (multiple-value-bind (octets width height hotspot-x hotspot-y source-width source-height)
      (theme-cursor-image compositor shape
                          (cdr (assoc shape +cursor-shape-theme-names+)))
    (if octets
        (values octets width height hotspot-x hotspot-y source-width source-height)
        (let ((size (cursor-size compositor)))
          (multiple-value-bind (built-in-octets built-in-width built-in-height
                                built-in-x built-in-y)
              (cf:cursor-shape-image shape)
            (if (= size +cursor-size+)
                (values built-in-octets built-in-width built-in-height
                        built-in-x built-in-y built-in-width built-in-height)
                (multiple-value-bind (scaled-octets scaled-width scaled-height
                                      scaled-x scaled-y)
                    (cf.backend.xcursor:scale-cursor-image
                     built-in-octets built-in-width built-in-height size
                     :hotspot-x built-in-x :hotspot-y built-in-y)
                  (values scaled-octets scaled-width scaled-height scaled-x scaled-y
                          scaled-width scaled-height))))))))

(defun refresh-cursor (&optional (compositor *compositor*))
  "Draw COMPOSITOR's pointer again after a size or a theme changed; returns COMPOSITOR.

Two pictures have to be rebuilt: the compositor's own gesture shape, which is forced even
though the shape is unchanged, and the client-named shape the scene keeps, which is
forgotten so that the next frame asks for it again at the new size.  Nothing else about a
cursor is cached anywhere."
  (when compositor
    (let ((scene (cf:compositor-scene compositor)))
      (scene:set-scene-cursor-shape-image scene nil nil 0 0)
      (when (compositor-cursor-shape compositor)
        (set-cursor-shape (compositor-cursor-shape compositor) compositor :force t))
      (cf:request-frame compositor)))
  compositor)

(defun cursor-shape-for-axis (axis)
  "The resize arrow for a line whose AXIS is :X or :Y: :EW or :NS."
  (ecase axis
    (:x :ew)
    (:y :ns)))

(defun cursor-shape-for-edges (edges)
  "The shape a press on EDGES of a floating window would use.

EDGES is FLOATING-EDGES' answer.  A corner is the arrow for that corner -- :NW, :NE,
:SW or :SE -- because an X cursor theme may draw a distinct top-left and bottom-right
file for the same diagonal; one edge is its axis; no edge at all is the body of the
window, where the drag moves it."
  (let ((left (and (member :left edges) t))
        (right (and (member :right edges) t))
        (top (and (member :top edges) t))
        (bottom (and (member :bottom edges) t)))
    (cond
      ((and left top) :nw)
      ((and right top) :ne)
      ((and left bottom) :sw)
      ((and right bottom) :se)
      ((or left right) :ew)
      ((or top bottom) :ns)
      (t :move))))

;;; ---------------------------------------------------------------------------
;;; Configuring the pointer's picture
;;; ---------------------------------------------------------------------------

(defun set-cursor (&rest options)
  "Set the pointer's picture: :size in layout pixels and :theme, an X cursor theme name.

Both are the session's, so the picture is built again at the new size and from the new
theme.  A theme that has no file for a shape falls back to the built-in table."
  (let* ((compositor (config-compositor))
         (plist (copy-list options)))
    (setf (compositor-cursor-size compositor) (or (getf plist :size) +cursor-size+)
          (compositor-cursor-theme compositor) (getf plist :theme))
    (refresh-cursor compositor)
    plist))
