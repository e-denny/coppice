;;;; SPDX-FileCopyrightText: 2026 Edgar Denny
;;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;;
;;;; Package definitions for cl-wayland-core.
;;;;
;;;; There is one package per layer of the stack.  The layers sit on each other
;;;; in this order: WAYLAND.WIRE is the octet format, WAYLAND.FFI the syscall
;;;; edge, WAYLAND.IO the socket transport, WAYLAND.OBJECT the id namespaces and
;;;; object tables, WAYLAND.REACTOR the event loop, WAYLAND.PROTOCOL the XML
;;;; schema as CLOS objects, and WAYLAND.CODEGEN the emitter that turns that
;;;; schema back into Lisp source.
;;;;
;;;; Each export list is a package's public surface, grouped by the part of the
;;;; layer its names belong to.  This file defines no code and loads before
;;;; every other file in the system, because all of them read these packages.

(in-package #:cl-user)

(defpackage #:wayland.wire
  (:use #:cl)
  (:documentation
   "Wayland wire format: message framing, argument encoding and decoding, and
file-descriptor bookkeeping.

No socket, object table or interface code lives here; the package turns Lisp
values into octets and back.  See docs/protocol-layer.md §1 for the format it
implements.")
  (:export
   ;; framing constants
   #:+header-size+
   #:*max-message-size*
   #:+max-fds-per-flush+
   ;; encode side: the message buffer
   #:message-buffer
   #:make-message-buffer
   #:clear-message-buffer
   #:buffer-octets
   #:buffer-contents
   #:buffer-size
   #:buffer-fds
   #:buffer-fd-count
   #:trim-buffer
   #:begin-message
   #:end-message
   #:put-int
   #:put-uint
   #:put-fixed
   #:put-string
   #:put-object
   #:put-new-id
   #:put-array
   #:put-fd
   ;; decode side: the reader
   #:reader
   #:make-reader
   #:reader-position
   #:reader-remaining
   #:reader-done-p
   #:reader-fds-consumed
   #:read-int
   #:read-uint
   #:read-fixed
   #:read-string
   #:read-object
   #:read-array
   #:read-fd
   #:decode-header
   ;; helpers
   #:pad4
   #:fixed-to-rational
   #:load-u32
   #:load-u64
   #:store-u32-at
   #:store-u64-at
   ;; UTF-8, shared by anything that encodes a string for a wire
   #:string-to-utf8
   #:utf8-to-string
   ;; conditions
   #:wire-error
   #:encode-error
   #:value-out-of-range
   #:message-too-large
   #:unsupported-host-endianness
   #:decode-error
   #:truncated-message
   #:invalid-message-header
   #:invalid-string
   #:invalid-array
   #:missing-fd))

(defpackage #:wayland.ffi
  (:use #:cl)
  (:documentation
   "The syscall edge: descriptors, socket pairs, sendmsg/recvmsg with
SCM_RIGHTS, errno and FD_CLOEXEC.  Everything here is libc, not libwayland.

The 64-bit word size and the C struct layouts are checked at load time instead
of being guessed, and a mismatch signals an error.  The alternative is the
quiet failure mode this layer is prone to: a wrong MSG_CMSG_CLOEXEC or a
mis-sized msghdr leaks descriptors without any call reporting it.")
  (:export
   ;; conditions
   #:io-error
   #:io-error-operation
   #:io-error-errno
   #:connection-closed
   ;; errno
   #:errno
   #:strerror
   #:+econnreset+
   #:+enametoolong+
   #:+eintr+
   #:+ebadf+
   #:+einval+
   #:+eagain+
   #:+epipe+
   #:+emsgsize+
   #:+enoent+
   #:+eacces+
   #:+eperm+
   #:+eexist+
   #:+enotsup+
   #:+enosys+
   #:+eaddrinuse+
   #:+ebusy+
   #:+enospc+
   ;; descriptors
   #:make-socket-pair
   #:connect-unix-socket
   #:listen-unix-socket
   #:accept-unix-socket
   #:unix-socket-peer-credentials
   #:open-path
   #:open-lock-file
   #:chmod-path
   #:effective-uid
   #:process-id
   #:signal-disposition
   #:signal-handler-installed-p
   #:close-fd
   #:fd-open-p
   #:fd-cloexec-p
   #:set-fd-nonblocking
   #:set-fd-blocking
   #:memfd-create
   #:dup-fd
   #:create-exclusive-file
   #:map-file
   #:unmap-file
   #:mapped-octets
   #:copy-octets-to-pointer
   #:set-file-size
   #:file-size
   #:device-number
   #:make-dev-t
   #:dev-t-major
   #:dev-t-minor
   #:+seek-set+
   #:+seek-end+
   #:write-mapped-octets
   #:pointer+
   #:+prot-read+
   #:+prot-write+
   ;; i/o
   #:send-with-ancillary
   #:receive-with-ancillary
   #:cmsg-align
   #:cmsg-space
   ;; clocks and byte streams
   #:monotonic-seconds
   #:boottime-seconds
   #:read-into
   #:read-into-pointer
   #:write-from-pointer
   #:write-octets
   #:poll-fd
   #:+poll-in+
   #:+poll-out+
   ;; event sources
   #:make-event-fd
   #:read-event-fd
   #:signal-event-fd
   #:make-timer-fd
   #:set-timer-absolute
   #:read-timer-fd
   #:make-signal-fd
   #:unblock-signals
   #:read-signal
   #:raise-signal
   #:ignore-sigpipe
   ;; signal numbers
   #:+sighup+
   #:+sigint+
   #:+sigusr1+
   #:+sigpipe+
   #:+sigterm+
   #:+sigchld+))

(defpackage #:wayland.io
  (:use #:cl #:wayland.wire)
  (:documentation
   "Transport for a Wayland connection: flushing a message buffer with its
descriptors, receiving into an input buffer, and turning a byte stream back
into whole messages.

WAYLAND.WIRE stays pure format, and WAYLAND.FFI holds the raw syscalls.  This
package is the layer that drives them, so it is the one place where octets,
descriptors and socket errors meet.")
  (:export
   #:flush-buffer
   #:socket-path
   #:socket-path-error
   #:socket-path-error-detail
   #:input-buffer
   #:make-input-buffer
   #:input-buffer-pending-octets
   #:input-buffer-pending-fds
   #:input-buffer-capacity
   #:reset-input-buffer
   #:pump
   #:truncated-descriptors
   #:truncated-descriptors-count))

(defpackage #:wayland.object
  (:use #:cl)
  (:documentation
   "Object tables and the two id namespaces, shared by both directions of the
protocol (docs/protocol-layer.md §3).

A table maps ids to objects and allocates the lowest free id.  The client
allocates ids 2..0xFEFFFFFF, the server allocates 0xFF000000.., and id 1 is
wl_display at both ends.  Nothing here knows whether the objects are proxies or
resources, and nothing here sends messages: destruction and
wl_display.delete_id belong to the dispatch layer, which differs between the two
ends.")
  (:export
   #:+first-client-id+
   #:+client-id-max+
   #:+first-server-id+
   #:+max-id+
   #:client-id-p
   #:server-id-p
   #:object-table
   #:make-object-table
   #:object-table-ref
   #:object-table-set
   #:object-table-remove
   #:object-table-count
   #:object-table-ids
   #:allocate-client-id
   #:release-client-id
   #:allocate-server-id
   #:release-server-id
   #:id-space-exhausted
   #:id-space-exhausted-limit))

(defpackage #:wayland.reactor
  (:use #:cl)
  (:import-from #:wayland.ffi
                #:+sighup+
                #:+sigint+
                #:+sigusr1+
                #:+sigpipe+
                #:+sigterm+
                #:+sigchld+
                #:read-signal
                #:ignore-sigpipe)
  (:documentation
   "The event loop: epoll, level-triggered, with a timerfd for the nearest
deadline, an eventfd for wakeups from other threads, a signalfd for termination
and children, and idle callbacks that run once per cycle.

One cycle is: run queued commands, wait, dispatch ready sources, fire due
timers, run idles.  That order is the contract, because a command posted before
a cycle has to run before anything the cycle waits for.  See
docs/protocol-layer.md §7.  Nothing here knows what a Wayland client is.")
  (:export
   ;; reactor
   #:reactor
   #:make-reactor
   #:close-reactor
   #:run-once
   #:run
   #:request-stop
   #:stopped-p
   #:dispatching-p
   #:monotonic-now
   ;; sources
   #:fd-source
   #:add-source
   #:remove-source
   #:set-source-interest
   #:source-fd
   #:source-name
   #:source-interest
   ;; timers
   #:timer
   #:add-timer
   #:cancel-timer
   #:timer-deadline
   ;; idles and commands
   #:add-idle
   #:remove-idle
   #:post
   ;; signals
   #:add-signal-source
   #:add-signal-handler
   #:ignore-sigpipe
   #:read-signal
   ;; timer accessors
   #:timer-interval
   #:timer-function
   ;; signal numbers
   #:+sighup+
   #:+sigint+
   #:+sigterm+
   #:+sigusr1+
   #:+sigchld+
   #:+sigpipe+
   ;; epoll masks, for callbacks that care what happened
   #:+epoll-in+
   #:+epoll-out+
   #:+epoll-err+
   #:+epoll-hup+
   #:+epoll-rdhup+
   ;; conditions
   #:reactor-error
   #:reactor-reentry
   #:epoll-error
   #:duplicate-source))

(defpackage #:wayland.protocol
  (:use #:cl)
  (:documentation
   "Protocol metadata: the XML corpus parsed into CLOS objects.

An INTERFACE knows its version, its requests and events in wire order (so the
opcode is the position), its enums, and the generated signature of every
message.  This package parses and validates; it does not generate code and does
not open sockets.")
  (:export
   ;; XML
   #:xml-element
   #:xml-element-name
   #:xml-element-attributes
   #:xml-element-children
   #:parse-xml
   ;; schema objects
   #:wl-protocol
   #:protocol-name
   #:protocol-copyright
   #:protocol-interfaces
   #:protocol-source
   #:wl-interface
   #:interface-name
   #:interface-version
   #:interface-requests
   #:interface-events
   #:interface-enums
   #:interface-summary
   #:interface-description
   #:interface-protocol
   #:wl-message
   #:message-name
   #:message-opcode
   #:message-kind
   #:message-args
   #:message-symbol
   #:message-since
   #:message-summary
   #:message-description
   #:message-interface
   #:message-signature
   #:message-interface-references
   #:wl-arg
   #:arg-name
   #:arg-type
   #:arg-type-character
   #:arg-interface
   #:arg-allow-null
   #:arg-enum
   #:arg-summary
   #:wl-enum
   #:enum-name
   #:enum-bitfield-p
   #:enum-entries
   #:enum-summary
   #:enum-description
   #:enum-interface
   #:wl-entry
   #:entry-name
   #:entry-value
   #:entry-since
   #:entry-summary
   #:entry-description
   ;; parsing
   #:parse-protocol-string
   #:parse-protocol-file
   #:resolve-interface
   ;; registry
   #:register-protocol
   #:unregister-protocol
   #:find-interface
   #:registered-interfaces
   #:clear-protocol-registry
   ;; define-* forms and their helpers
   #:define-interface
   #:define-enum
   #:define-request
   #:define-event
   #:wire-name-of
   #:lisp-name-of
   #:version-constant-name
   #:opcode-constant-name
   #:enum-constant-name
   ;; conditions
   #:schema-error
   #:xml-error
   #:invalid-schema
   #:conflicting-interface
   #:conflicting-interface-name))

(defpackage #:wayland.codegen
  (:use #:cl #:wayland.protocol)
  (:documentation
   "Schema to Lisp source: the DEFINE-* forms that the :WAYLAND-PROTOCOL ASDF
component writes for each protocol.

Generation is a re-spelling of the schema, never a second opinion on it.  What
this produces must load into exactly the metadata the XML produced, and the text
must depend on the schema alone, so that a rebuild is reproducible and a diff
means a schema change.")
  (:export
   #:generate-protocol-text
   #:generate-protocol-file
   #:protocol-package-name
   #:protocol-export-names))
