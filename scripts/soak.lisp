;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The soak test: 10k connect/disconnect cycles against the demo server, with
;;;; descriptor count and resident set measured rather than assumed.
;;;;
;;;; Each cycle connects, asks for the registry and a sync (so the server builds
;;;; resources and queues events for it), then closes.  Half of the cycles run
;;;; the server once between the send and the close, so that request is unread
;;;; or half-read when the socket goes away: a client killed mid-request, which
;;;; is the state the server has to survive.  A leak of one descriptor or one
;;;; client object per connection is impossible to miss at 10k.
;;;;
;;;; scripts/soak.sh loads the systems and then this file; SOAK_CYCLES overrides
;;;; the count.

(in-package #:cl-user)

(defun read-file-integer (path)
  "Return the leading integer of PATH's first line.

PATH is the name of a file whose first line starts with a decimal integer, such as
/proc/self/statm.  Parsing stops at the first space, so only that first field of the
line is read."
  (with-open-file (stream path)
    (let ((line (read-line stream)))
      (parse-integer line :end (or (position #\Space line) (length line))))))

(defun resident-bytes ()
  "Return the resident set size of this process in octets.

The number comes from the first integer of /proc/self/statm, scaled by the page size,
which is taken to be 4096 octets."
  (* 4096 (read-file-integer "/proc/self/statm")))

(defun open-descriptors ()
  (length (directory (pathname "/proc/self/fd/*"))))

(defun soak-cycle (display cycles)
  "Run CYCLES throwaway connections against DISPLAY.

DISPLAY is the demo server.  Each iteration connects to its socket, writes a
wl_display.get_registry and a wl_display.sync, closes, and lets DISPLAY run one round
of events.  Every other iteration runs DISPLAY once before the close, so the server is
left with a request it has read in part or not at all.  Returns NIL."
  (dotimes (index cycles)
    (let* ((fd (wayland.ffi:connect-unix-socket
                (wayland.server:display-socket-path display)))
           (buffer (wayland.wire:make-message-buffer)))
      ;; wl_display.get_registry is opcode 1 and wl_display.sync opcode 0.  The new
      ;; ids start at 2 because id 1 is the display itself.
      (let ((start (wayland.wire:begin-message buffer 1 1)))
        (wayland.wire:put-new-id buffer 2)
        (wayland.wire:end-message buffer start))
      (let ((start (wayland.wire:begin-message buffer 1 0)))
        (wayland.wire:put-new-id buffer 3)
        (wayland.wire:end-message buffer start))
      (handler-case (wayland.io:flush-buffer fd buffer)
        (wayland.ffi:io-error () nil))
      ;; The odd cycles give the server one round before the socket closes, so it
      ;; may have read half of what was sent; the even ones close it unread.
      (unless (zerop (mod index 2))
        (wayland.server:run-once display :timeout 0))
      (wayland.ffi:close-fd fd)
      (wayland.server:run-once display :timeout 0)
      (wayland.server:run-once display :timeout 0))))

(defun soak (&key (cycles 10000))
  "Run CYCLES connect/disconnect cycles and report what they cost.

The first 200 cycles are warm-up and are not measured.  The descriptor count, the
resident set and the number of surviving clients and objects are compared before and
after the measured run, and the results are written to *standard-output*.  Returns
true when the descriptor count is unchanged, the resident set grew by no more than 2
MiB and no client outlived its connection; the leftover object count is reported but
does not decide the result.  NIL otherwise."
  ;; The 10k connect/disconnect log lines are not the evidence; the numbers are, so
  ;; logging drops to warnings and the summary stays readable.
  (setf wayland.server:*log-level* :warn)
  (let* ((directory (format nil "/tmp/cl-wayland-soak-~D/" (wayland.ffi:process-id)))
         (display nil)
         (ok t))
    (ensure-directories-exist directory)
    (wayland.ffi:chmod-path (string-right-trim "/" directory) #o700)
    (unwind-protect
         (progn
           (setf display (wayland.server:make-demo-display
                          :display-name "soak-0" :runtime-dir directory))
           ;; The first connections fault in code and grow the heap legitimately, so
           ;; they are warm-up rather than evidence of a leak.
           (soak-cycle display 200)
           (let ((fd-before (open-descriptors))
                 (rss-before (resident-bytes))
                 (start (get-internal-real-time)))
             (soak-cycle display cycles)
             ;; The last teardowns have to run before anything is measured.
             (loop repeat 4 do (wayland.server:run-once display :timeout 0))
             (let* ((fd-after (open-descriptors))
                    (rss-after (resident-bytes))
                    (elapsed (/ (- (get-internal-real-time) start)
                                internal-time-units-per-second 1.0))
                    (growth (- rss-after rss-before))
                    (leftover (length (wayland.server:display-clients display)))
                    (objects (loop for client in (wayland.server:display-clients display)
                                   sum (wayland.object:object-table-count
                                        (wayland.server:client-objects client)))))
               (format t "soak: ~D cycles in ~,2F s (~,0F/s)~%"
                       cycles elapsed (/ cycles (max elapsed 0.001)))
               (format t "soak: descriptors ~D -> ~D~%" fd-before fd-after)
               (format t "soak: rss ~D -> ~D KiB (growth ~D KiB)~%"
                       (round rss-before 1024) (round rss-after 1024)
                       (round growth 1024))
               (format t "soak: clients left ~D, objects left ~D~%" leftover objects)
               (unless (= fd-before fd-after)
                 (format t "soak: FAILED, the descriptor count changed~%")
                 (setf ok nil))
               ;; A real per-connection leak shows up as megabytes.  Two mebibytes
               ;; of headroom absorbs allocator and page-cache noise without hiding
               ;; anything that grows with the cycle count.
               (when (> growth (* 2 1024 1024))
                 (format t "soak: FAILED, the resident set grew by more than 2 MiB~%")
                 (setf ok nil))
               (unless (zerop leftover)
                 (format t "soak: FAILED, clients survived their connections~%")
                 (setf ok nil)))))
      (when display (wayland.server:close-display display))
      (ignore-errors (uiop:delete-directory-tree (pathname directory) :validate t)))
    ok))

(uiop:quit (if (soak :cycles (parse-integer (or (uiop:getenv "SOAK_CYCLES") "10000")))
               0
               1))
