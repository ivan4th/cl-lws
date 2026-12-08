# cl-lws - Common Lisp bindings for libwebsockets

## Overview

cl-lws provides Common Lisp bindings for the [libwebsockets](https://libwebsockets.org/) C library,
scoped to what the host application needs: raw TCP client/server
connections, an HTTP server, an MQTT client, timers, and fd watching,
all driven by a single-threaded lws service loop.

Built against the patched libwebsockets fork in `~/work/libwebsockets`
(MQTT RX parser fixes: fragmentation, CONNACK length, RETAIN flag on
received PUBLISHes), installed into `/usr/local`.

## Thread support is optional

32-bit armhf SBCL has no threads; cl-lws must keep working there.  The
`:lws-threads` feature (pushed in `package.lisp` on SB-THREAD/CCL)
gates all bordeaux-threads usage via `make-lws-lock`/`with-lws-lock`.
Never call bt2 functions directly outside that gate.

## Dependencies

- SBCL (2.5+)
- libwebsockets fork installed in /usr/local (`cmake -DLWS_ROLE_MQTT=ON`)
- Quicklisp with: alexandria, i4-diet-utils, iterate, cffi, babel,
  bordeaux-threads

## API sketch

```lisp
(ql:quickload :lws)
(lws:with-lws-context (ctx)
  ;; timers / deferral
  (lws:schedule ctx 1.5 #'thunk :repeat t)     ; -> timer, lws:cancel-timer
  (lws:defer ctx #'thunk)                      ; thread-safe wakeup
  ;; raw TCP: handler object implements lws:on-raw-* generics
  (lws:raw-connect ctx "host" 4242 handler)
  (lws:raw-listen ctx 0 handler :iface "127.0.0.1") ; port 0 = ephemeral
  ;; HTTP server: static mounts served by lws, dynamic requests
  ;; dispatched to the handler function as lws:http-request objects
  (lws:http-listen ctx 8080 #'handle-request
                   :mounts '(("/fe" "/path/to/dir" "index.html")))
  ;; MQTT client (callback-based; caller owns reconnect)
  (lws:mqtt-connect ctx :host "host" :client-id "me"
                        :on-established ... :on-message ...)
  (lws:run-context ctx))   ; blocking service loop; lws:stop-context
```

`(lws:set-log-level 7)` routes lws logs (ERR+WARN+NOTICE) to dbg;
levels are the usual LLL_* bitmask (255/4095 for more).

## Project Structure

- `lws.asd`, `lws.tests.asd` - ASDF systems (`(vtf:run-tests 'lws.tests)`)
- `package.lisp` - package + the `:lws-threads` feature
- `libwebsockets.lisp` - foreign library loading
- `grovel.lisp` - CFFI-Grovel structs/enums/constants (note: enum
  members can't be groveled with CONSTANT — use CENUM)
- `wrappers.lisp` - C shims for bit-field access
- `cffi.lisp` - all defcfuns
- `registry.lisp` - id<->object maps (ids cross the FFI as fake pointers)
- `context.lisp` - context/vhosts, run-context, defer, sul timers,
  `define-protocol-callback` (condition guards; unknown callback
  reasons tolerated)
- `raw.lisp` - raw TCP (one explicit vhost per listener; one lws_write
  per WRITEABLE, Lisp-side output queues)
- `fd.lisp` - fd readability watching (lws owns the fd - pass a dup)
- `http.lisp` - HTTP server ("cs-http" is the default protocol:
  lws dispatches plain HTTP to protocols[0]); response bodies go out
  in `*http-write-chunk-size*` chunks, one per WRITEABLE, with the lws
  timeout re-armed per chunk (`*http-send-timeout-secs*`: a stalled
  peer is dropped, a slow one has no total-time limit); Accept-Encoding
  negotiation for registered content codings
- `mqtt.lisp` - MQTT client sessions (op queue, one in-flight ack op)
- `lws-compress.asd`, `compress.lisp`, `compress/` - gzip/zstd for
  HTTP responses, a SEPARATE system like `lws-vnc`: libcscompress (zlib
  + libzstd, one-shot `cscompress()`), registered as the "zstd" and
  "gzip" content codings; `make -C compress check` runs its C tests
  (needs the zlib and libzstd -dev packages)

## The teardown of a context

`destroy-lws-context` (the end of `with-lws-context`) tells the
application nothing.  libwebsockets closes every connection of the
context then and reports each close, but for the application nothing
was lost: its loop has ended.  Before the context is destroyed each of
its registered objects is made silent (`silence-lws-object`): a raw
connection, a listener, a Modbus master and slave get the handler
`*silent-handler*`, an MQTT session and its operations lose their
callbacks, an fd watch and an HTTP server get a function that does
nothing.  The timers of the context are cancelled.  (The deferred
thunks that did not run are dropped too; nothing ran them during a
teardown before, this only lets go of them.)

- An application that must hear of the end of a connection closes it
  (`raw-close`, `mqtt-disconnect`) and lets the loop run until the
  close is reported: such a call only asks for the close, and the
  report comes in a later pass of the loop.  A close in the same
  handler as `stop-context` is not reported.
- After a teardown `raw-connection-handler` gives `*silent-handler*`,
  not what the application passed in, for a connection that was still
  open at the teardown.
- The silent handler has no methods of its own for most handler
  generic functions: it gets their default methods.  A method that an
  application defines for every handler (unspecialized, or `:before`,
  `:after` or `:around` on T) still runs for it.
- A Modbus engine that the application did not close is not freed by
  the teardown (it was not before either), and it must not be closed
  after it: its timers belong to the context that is gone.
- A new kind of object that calls a handler needs a method of
  `silence-lws-object`, and a handler generic function that has no
  method for every handler needs one for `silent-handler`.
  `test-lws-teardown-tells-the-application-nothing` and
  `test-modbus-teardown-tells-the-application-nothing` show the rule
  for raw connections and for the Modbus engines.

## The call hook

`lws:*call-hook*` is NIL or a function of one argument.  The functions
through which an application acts on the outside or reads from it call
the hook with their own name before their body runs.  The library
decides nothing; the host application uses the hook to find a call
that goes past its own record of what it does.

- Such a function is defined with `define-lws-function`, which is
  `defun` plus the call of the hook.  A new public function that talks
  to the outside must be defined with it.  Only `note-lws-call` and
  `without-call-hook` name the hook variable.
- The macro is a convenience for the common case.  Where it does not
  fit, the definition calls `(note-lws-call 'name)` itself, so that it
  runs once for a call: first in a function with a `(setf name)` name;
  in a generic function, in one method that every call runs and no
  other; for a macro, in the code that the macro expands to.  Nothing
  is defined that way now, and the two tests below know only the
  functions that the macro marks: the first such definition must be
  made known to both (as it stands, the first test reports an exported
  one as a fault, as an export with no hook or as one with a `setf`
  form, and the second does not look for the library's calls of it).
- The comment "the call hook" in `context.lisp` has the one list of
  what is exported and has no hook, with a reason for each group.
  `test-lws-call-hook-covers-the-package` fails for an exported
  function that is neither hooked nor on the list of the test: add a
  new function to one of the two, and keep the comment in step.  The
  test exempts by name the handler generic functions (`on-...`) and the
  LWS-VNC system (`vnc-...`, `rfb-...`), and it sees only the systems
  that are loaded: run it with `lws-compress` and `lws-vnc` loaded
  after a change there.
- The library never calls a function that has the hook.  A function
  that the library needs too is written twice: the body in a plain
  function with `%` before its name, and the public function, which
  tells the hook and calls the plain one (`schedule` and `%schedule`;
  also `cancel-timer`, `raw-connect`, `raw-write`, `raw-close` and two
  readers of an HTTP request).  On SBCL,
  `test-lws-call-hook-not-called-by-the-library` fails for a call of a
  hooked function from the library's files.  `lws-repl` is the
  exception: it calls `defer` and `schedule` with their hooks, on
  purpose (see the comment there).
- `without-call-hook` is for code that stands in for the outside, such
  as the fake peer of a test.  The library does not use it.
- A reader that is a struct accessor cannot call the hook.  The readers
  that an application uses are functions over a slot with `%` in its
  name (`http-request-method` over `%method`, `raw-listener-port`,
  `http-server-port`); the old `setf` forms of these are gone.
- Bind the hook in the thread that runs the loop; other threads then
  have none.  An error that the hook signals inside a callback of the
  loop is turned into a warning by the guard of that callback: a hook
  that must be heard has to keep a note as well.

## Gotchas

- lws stores vhost strings (listen_accept_protocol etc.) without
  copying: allocate with context lifetime, never stack-scope them.
- MQTT connections migrate to a mux child wsi on ESTABLISHED; use the
  callback wsi, not the connect-time one.
- Mountpoints must not end in "/" ("/fe" matches "/fe" and "/fe/...",
  "/fe/" matches only "/fe/").
- lws_service ignores its timeout arg (since v3.2); the loop blocks
  until lws has something to do. Cross-thread wakeup = lws:defer
  (queue + lws_cancel_service).
- lws arms PENDING_TIMEOUT_HTTP_CONTENT (context timeout_secs, 15 s)
  when a request's headers arrive and never re-arms it while draining a
  partial write: one big lws_write of a response body caps the whole
  transfer at that deadline.  Hence the chunked body writes in http.lisp.
- vtf's `(is (not FORM))` ignores the NOT unless FORM is a 2- or
  3-element list (a bare variable, `(f)`, `(f a b c)`): use `is-false`.
- vtf's `(signals error ...)` and `(signals simple-error ...)` can
  never fail: the failure "not signalled" is itself a `simple-error`,
  and the same handler catches it.  Signal a condition of your own and
  name it in `signals`.

## Modbus engine (csmb)

A small C library in `modbus/` (`libcsmodbus`) implementing a Modbus
master and slave over TCP or RTU (serial/fd), driven from Lisp through
CFFI (`modbus.lisp`).  The public contract is `modbus/csmb.h` — treat it
as the spec.

### Layout

- `csmb.h` — public API/enums (do not change the API; comments OK).
- `csmb-private.h` — internal structs shared across the C sources; kept
  free of `libwebsockets.h` so the pure-logic units build without lws.
- `csmb-codec.c` — PDU encode/decode, MBAP + RTU framing, CRC16 (pure).
- `csmb-sched.c` — master scheduler: span store, poll-program bunching,
  change detection, write FIFO, per-unit bookkeeping (pure).
- `csmb-image.c` — slave register image (pure).
- `csmb-event.c` — event batching/arena (pure).
- `csmb-transport.c` — tx queue, TCP listen/connect, serial open + fd
  adoption.
- `csmb-master.c` / `csmb-slave.c` — the lws-facing engines.
- `csmb-lws.c` — the single `"cs-modbus"` protocol callback.

### Build & test

- ASDF loads it via a custom `modbus-c-library` component that runs
  `make -C modbus` and loads the dylib; you rarely build it by hand.
- C unit tests: `make -C modbus clean all check` (event/codec/image/sched;
  `-Wall -Wextra -Werror -std=c99`, clean under ASan/UBSan).
- Fuzzers (coverage-guided, clang + libFuzzer only, not part of `check`):
  `make -C modbus fuzz` builds `tests/fuzz-{mbap,rtu,request}` (skips
  gracefully without libFuzzer).  Each also builds standalone under plain
  ASan (compile a harness without `-DCSMB_LIBFUZZER`) for toolchains
  lacking the libFuzzer runtime (e.g. Apple clang).
- Lisp loopback tests in `tests/modbus-test.lisp`
  (`test-modbus-slave-loopback`, `-master-loopback`, `-rtu-loopback` over
  an openpty pair): `(vtf:run-tests 'lws.tests)`.

### Event-batch drain contract

Engines batch events; the notify callback fires at most once per C-side
activation (lws callback / sul timer / a public API call that can emit
synchronously).  The consumer drains with `csmb_events_get()` (freezes
the batch) then `csmb_events_done()` (releases it); event payload pointers
(`values`) are valid only until `events_done`.  Calls made from inside the
notify land in the next batch.  In Lisp this is `%modbus-drain-events`,
fanning events out to the `on-modbus-*` handler generics.

**Everything is event-loop-thread-only** — no csmb API is thread-safe;
marshal cross-thread work through `lws:defer`.

### Transports

- `(:tcp HOST PORT)` master / `(:tcp-listen PORT :iface ...)` slave — MBAP
  framing, responses matched by transaction id.
- `(:serial DEVICE :baud .. :parity :none|:even|:odd :data-bits .. :stop-bits ..
  :t35 SECONDS)` — RTU framing (`csmb_rtu_wrap`, no tid; the master matches
  responses by unit + function code).  `csmb_serial_open` sets raw termios
  and tolerates `cfsetspeed` failures on ptys (logs + continues).
- `(:fd FD)` — adopt an already-open fd; the engine takes ownership and
  closes it.  A handed-over fd cannot be reopened, so on close the master
  goes permanently offline (`CSMB_CERR_CLOSED`); a serial *device* is
  reopened with the reconnect/backoff FSM.

### RTU notes

- **t3.5 idle gap**: a per-connection lws sul, re-armed on every RX chunk
  to `t35_us` (0 ⇒ derived from baud, floor 1750us); on fire it resets the
  RTU parser to resync after a partial/garbled frame.  `CSMB_PR_BAD` also
  resets the parser.  The master keeps a ≥ t3.5 gap between its own frames
  via the request-pacing mechanism.
- **RTU slave is multi-drop and silent**: it answers only units it serves
  (registered ranges), stays silent for others (no `GW_TARGET` — that is a
  TCP-gateway behavior), and never drops the shared bus.  Unit 0 is a
  broadcast: writes are applied (and surfaced as `SLAVE_WRITE`) with no
  reply; reads are ignored.
- **TCP dead-peer detection**: after 5 consecutive response timeouts with
  no valid frame in between, the master drops the connection
  (`CSMB_CERR_TIMEOUT`) and reconnects; the counter resets on any valid
  frame.

### Master publish / staleness semantics

- **Delayed staleness (per span)**: a span goes `:stale` only after its
  unit's stale-timeout elapses without a *successful* read of that span —
  driven by a periodic sweep (`csmb_sched_staleness_sweep`, ~min-stale/4).
  A transient exception or timeout shorter than the timeout causes no
  state change, and a sibling span that still reads fine stays online even
  when another span on the same unit keeps excepting (the unit stays
  online as long as it answers anything).
- **Force-republish after writes**: when a write op completes (success or
  failure) every span overlapping it is force-published on its next
  successful read, so the model reconverges to the device-actual value
  even if it equals the pre-write image (the device may clamp/ignore the
  write, or the op may have timed out).
- **CONN_STATE dedup**: `CONNECTING` and `OFFLINE` are emitted at most once
  per outage (not per reconnect attempt); `ONLINE` on each recovery.

## VNC server (csvnc)

A small C RFB server library in `vnc/` (`libcsvnc`) for the LVGL
console, built like csmb: pure units with unit tests and fuzzers, one
lws-facing unit.  The public contract is `vnc/csvnc.h`.

- `csvnc-rfb.c` — handshake (3.3/3.7/3.8, security None) + streaming
  client message parser (constant memory per connection; any violation
  = drop the client).
- `csvnc-pixfmt.c` — client pixel formats (8/16/32 bpp true colour,
  both byte orders) as translation tables from the XRGB8888 shadow;
  the shadow framebuffer and `csvnc_blit`'s copy (565 expansion).
- `csvnc-encode.c` — Raw + Hextile into a caller buffer sized by
  `csvnc_encode_max_size`; after a raw tile the next tile restates its
  colours (noVNC ignores a blank tile right after a raw one).
- `csvnc-zrle.c` — ZRLE: 64x64 tiles as the cheapest of solid / raw /
  packed palette / plain RLE / palette RLE, deflated through the
  client's one zlib stream (kept in `csvnc_encoder` for the
  connection's lifetime, level 3); CPIXEL follows the spec's 3-byte
  rule.  noVNC prefers it, so it is what production uses.
- `csvnc-region.c` — bounded dirty-rectangle list (waste-free merges,
  forced merge when full, full frame past 3/4 coverage).
- `csvnc-keys.c` — X keysym -> SDL keycode; keypad digits map to
  ASCII like the evdev path in cl-lvgl.
- `csvnc-lws.c` — the lws server: one listener vhost per server
  (protocol `"cs-vnc"`, registered from `vnc.lisp`), per client a
  parser, a dirty region and ONE fixed output buffer; an update
  answers one FramebufferUpdateRequest from a snapshot of the dirty
  region streamed in bands (partial lws_write handled), so a viewer
  that never reads costs its buffer plus a bounded region.  LastRect is
  parsed but never sent (vncsnapshot offers it and then hangs on it).
  `csvnc_blit` diffs the incoming pixels against the shadow and marks
  only real changes dirty (LVGL FULL-mode displays flush the whole
  screen every time).  A process-wide registry refuses a second server
  on a port already served (lws would share the listen socket).
- `vnc.lisp` — the binding: `vnc-server-open/close`, `-listen-port`,
  `-client-count`, `-client-info` (a plist per client: pending region,
  queued bytes, encoding, bpp), `-drop-clients`, `vnc-blit-function`
  (csvnc_blit for the cl-lvgl flush hook), `vnc-server-blit`,
  `vnc-keysym-to-sdl`.
- `vnc-client.lisp` — a minimal RFB client over `raw-connect` for the
  tests and diagnostics (3.3/3.7/3.8, Raw decoded into a frame, ZRLE
  skipped by length, Hextile ends decoding): `rfb-connect`,
  `rfb-request-update`, `rfb-set-encodings`, `rfb-set-pixel-format`,
  `rfb-send-key`, `rfb-send-octets`, `rfb-close`.  Lisp tests:
  `tests/vnc-test.lisp`.

`make -C vnc check` runs the C tests (including `tests/test-server`,
a real lws context driven with plain sockets); `make -C vnc fuzz` builds the
libFuzzer harnesses (skips without libFuzzer), `make -C vnc
fuzz-standalone` builds ASan/UBSan `tests/fuzz-*-sa N` drivers for
toolchains without it (Apple clang).
