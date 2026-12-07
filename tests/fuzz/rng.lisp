;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; The fuzzers' random source, shared by the protocol and client harnesses.
;;;;
;;;; Not CL:RANDOM: a failure has to be reproducible from the seed alone, on any
;;;; SBCL, and the printed seed is the whole bug report.  xorshift64* is a few
;;;; lines and good enough for octets.

(in-package #:cl-user)

(defpackage #:wayland.fuzz.rng
  (:use #:cl)
  (:documentation "A seeded, reproducible random source for the fuzz harnesses.")
  (:export #:make-seeded-rng
           #:rng-next
           #:rng-below
           #:rng-octets
           #:random-choice
           #:store-u32))

(in-package #:wayland.fuzz.rng)

;;; The whole generator is one 64-bit word.  MAKE-RNG is the raw constructor;
;;; MAKE-SEEDED-RNG is the one the harnesses use, since it guarantees a nonzero
;;; state.
(defstruct (rng (:constructor make-rng (state)))
  (state 12345 :type (unsigned-byte 64)))

(defun make-seeded-rng (seed)
  "Return an RNG whose whole future is determined by SEED.

SEED is truncated to 64 bits.  A zero SEED is replaced by a fixed nonzero
constant, because zero is a fixed point of xorshift64*: it would return nothing
but zero.  That constant and every other nonzero 64-bit state are equally valid."
  (make-rng (logand #xFFFFFFFFFFFFFFFF (if (zerop seed) 88172645463325252 seed))))

;;; Three shift-and-xor steps advance the state, then a multiplication by a fixed
;;; odd constant spreads the bits.  Every step masks to 64 bits: ASH on an
;;; integer grows it, and an unmasked state would widen run by run.  Returns the
;;; next 64-bit value, which is what RNG-BELOW draws on.
(defun rng-next (rng)
  (let ((x (rng-state rng)))
    (setf x (logand #xFFFFFFFFFFFFFFFF (logxor x (ash x -12))))
    (setf x (logand #xFFFFFFFFFFFFFFFF (logxor x (ash x 25))))
    (setf x (logand #xFFFFFFFFFFFFFFFF (logxor x (ash x 27))))
    (setf (rng-state rng) x)
    (logand #xFFFFFFFFFFFFFFFF (* x #x2545F4914F6CDD1D))))

(defun rng-below (rng limit)
  "Return a number in [0, LIMIT).

A LIMIT of 1 or less returns 0 without advancing RNG.  The result is the raw
remainder, so for limits that do not divide 2^64 low values are marginally more
likely; the ranges chosen by the harnesses are small enough that this does not
matter."
  (if (<= limit 1) 0 (mod (rng-next rng) limit)))

;;; Returns a fresh (UNSIGNED-BYTE 8) vector of COUNT octets.  Each octet comes
;;; from RNG-BELOW, so the stream advances exactly COUNT times.
(defun rng-octets (rng count)
  (let ((octets (make-array count :element-type '(unsigned-byte 8))))
    (dotimes (index count octets)
      (setf (aref octets index) (rng-below rng 256)))))

(defun store-u32 (octets offset value)
  "Store VALUE as a little-endian 32-bit integer at OFFSET in OCTETS.

This builds hand-made or deliberately broken headers, where the wire helpers are
too careful to help.  Only the low 32 bits of VALUE are written, and OCTETS must
hold at least OFFSET plus four elements.  Returns NIL."
  (dotimes (index 4)
    (setf (aref octets (+ offset index)) (logand #xFF (ash value (* -8 index))))))

;;; Returns a random element of SEQUENCE, or NIL when SEQUENCE is empty.  The
;;; sequence is coerced to a vector, so lists and strings cost the same single
;;; AREF; the harnesses pass both.
(defun random-choice (rng sequence)
  (let ((sequence (coerce sequence 'vector)))
    (and (plusp (length sequence))
         (aref sequence (rng-below rng (length sequence))))))
