(in-package :lws.tests)

(defparameter *test-timeout-seconds* 15)

(defun call-with-test-context (fn)
  "Run FN with a fresh lws context, then drive the event loop until
STOP-CONTEXT; error out if the test timeout is hit first."
  (with-lws-context (context)
    (let ((timed-out-p nil))
      (schedule context *test-timeout-seconds*
                #'(lambda ()
                    (setf timed-out-p t)
                    (stop-context context)))
      (funcall fn context)
      (run-context context)
      (when timed-out-p
        (error "lws test timed out")))))

;;; timers

(deftest test-lws-timers () ()
  (let ((events '()))
    (call-with-test-context
     #'(lambda (context)
         ;; one-shot ordering: 10ms before 50ms
         (schedule context 0.05 #'(lambda () (push :b events)))
         (schedule context 0.01 #'(lambda () (push :a events)))
         ;; repeating timer canceled from its own thunk on the 3rd firing
         (let ((count 0)
               (repeat-timer nil))
           (setf repeat-timer
                 (schedule context 0.02
                           #'(lambda ()
                               (when (= (incf count) 3)
                                 (push :r3 events)
                                 (cancel-timer repeat-timer)
                                 ;; canceling again must be a no-op
                                 (cancel-timer repeat-timer)))
                           :repeat t)))
         ;; a timer canceled before it fires (nil wait = next loop wave)
         (let ((canceled (schedule context 0.03 #'(lambda () (push :never events)))))
           (schedule context nil #'(lambda () (cancel-timer canceled))))
         (schedule context 0.15
                   #'(lambda ()
                       (push :end events)
                       (stop-context context)))))
    (is (equal '(:a :b :r3 :end) (reverse events)))))

;;; defer

(deftest test-lws-defer-same-thread () ()
  ;; the threadless path: defer called from a timer thunk on the loop
  ;; thread still goes through the queue + cancel_service wakeup
  (let ((ran-p nil))
    (call-with-test-context
     #'(lambda (context)
         (schedule context nil
                   #'(lambda ()
                       (defer context
                              #'(lambda ()
                                  (setf ran-p t)
                                  (stop-context context)))))))
    (is (eq t ran-p))))

#+lws-threads
(deftest test-lws-defer-cross-thread () ()
  (let ((loop-thread (bt2:current-thread))
        (ran-on nil))
    (call-with-test-context
     #'(lambda (context)
         (bt2:make-thread
          #'(lambda ()
              (defer context
                     #'(lambda ()
                         (setf ran-on (bt2:current-thread))
                         (stop-context context))))
          :name "lws defer test")))
    (is (eq loop-thread ran-on))))

;;; raw tcp loopback echo

(defclass echo-server ()
  ((closed-count :initform 0 :accessor closed-count)
   (on-close :initarg :on-close :initform nil :reader echo-server-on-close)))

(defmethod on-raw-accept ((handler echo-server) listener conn)
  (declare (ignore listener conn))
  handler)

(defmethod on-raw-rx ((handler echo-server) conn octets)
  (raw-write conn octets))

(defmethod on-raw-closed ((handler echo-server) conn)
  (declare (ignore conn))
  (incf (closed-count handler))
  (when (echo-server-on-close handler)
    (funcall (echo-server-on-close handler))))

(defclass echo-client ()
  ((payload :initarg :payload :reader echo-client-payload)
   (received :initform (make-array 0 :element-type '(unsigned-byte 8)
                                     :adjustable t :fill-pointer t)
             :reader echo-client-received)
   (connected-p :initform nil :accessor echo-client-connected-p)
   (closed-p :initform nil :accessor echo-client-closed-p)
   (on-close :initarg :on-close :initform nil :reader echo-client-on-close)))

(defmethod on-raw-connected ((handler echo-client) conn)
  (setf (echo-client-connected-p handler) t)
  (raw-write conn (echo-client-payload handler)))

(defmethod on-raw-connect-error ((handler echo-client) conn message)
  (declare (ignore conn))
  (error "echo client connect error: ~a" message))

(defmethod on-raw-rx ((handler echo-client) conn octets)
  (let ((received (echo-client-received handler)))
    (iter (for octet in-vector octets)
          (vector-push-extend octet received))
    (when (>= (length received) (length (echo-client-payload handler)))
      (raw-close conn))))

(defmethod on-raw-closed ((handler echo-client) conn)
  (declare (ignore conn))
  (setf (echo-client-closed-p handler) t)
  (when (echo-client-on-close handler)
    (funcall (echo-client-on-close handler))))

(defun run-echo-test (payload)
  (let ((server nil)
        (client nil))
    (call-with-test-context
     #'(lambda (context)
         (flet ((maybe-stop ()
                  (when (and client
                             (echo-client-closed-p client)
                             (plusp (closed-count server)))
                    (stop-context context))))
           (setf server (make-instance 'echo-server :on-close #'maybe-stop))
           (let ((listener (raw-listen context 0 server :iface "127.0.0.1")))
             (is (plusp (raw-listener-port listener)))
             (setf client (make-instance 'echo-client
                                         :payload payload
                                         :on-close #'maybe-stop))
             (raw-connect context "127.0.0.1" (raw-listener-port listener)
                          client)))))
    (is (echo-client-connected-p client))
    (is (echo-client-closed-p client))
    (is (equalp payload (coerce (echo-client-received client)
                                '(simple-array (unsigned-byte 8) (*)))))
    (is (= 1 (closed-count server)))))

(deftest test-lws-raw-echo () ()
  (run-echo-test
   (babel:string-to-octets "hello over raw lws socket" :encoding :utf-8)))

(deftest test-lws-raw-echo-large () ()
  ;; large payload: exercises fragmented RX (pt_serv_buf_size chunks)
  ;; and multi-round writable flushing on both sides
  (let ((payload (make-array 300000 :element-type '(unsigned-byte 8))))
    (dotimes (i (length payload))
      (setf (aref payload i) (mod (* i 31) 256)))
    (run-echo-test payload)))

;;; raw tcp: a peer name that does not resolve

(defun stop-context-after-waves (context waves)
  "Stop CONTEXT after WAVES more turns of the event loop -- enough for a
stray extra callback to show up before the assertions run."
  (schedule context nil
            #'(lambda ()
                (if (plusp waves)
                    (stop-context-after-waves context (1- waves))
                    (stop-context context)))))

(defclass dead-name-client ()
  ((context :initarg :context :reader dead-name-client-context)
   (errors :initform '() :accessor dead-name-client-errors)
   (connected-p :initform nil :accessor dead-name-client-connected-p)))

(defmethod on-raw-connected ((handler dead-name-client) conn)
  (declare (ignore conn))
  (setf (dead-name-client-connected-p handler) t))

(defmethod on-raw-connect-error ((handler dead-name-client) conn message)
  (declare (ignore conn))
  (push message (dead-name-client-errors handler))
  ;; not done yet: let the loop turn a few more times, so that a second
  ;; report -- the bug this guards against -- is counted too
  (stop-context-after-waves (dead-name-client-context handler) 3))

(defmethod on-raw-rx ((handler dead-name-client) conn octets)
  (declare (ignore conn octets)))

(deftest test-lws-raw-unresolvable-host () ()
  ;; A libwebsockets built without LWS_WITH_SYS_ASYNC_DNS (the way the
  ;; accelerator images build it) resolves peer names synchronously, so
  ;; a name that does not resolve fails from inside RAW-CONNECT,
  ;; delivering CLIENT_CONNECTION_ERROR re-entrantly.  Either way the
  ;; handler must see exactly one connect error, and never before
  ;; RAW-CONNECT has handed back the connection.
  (let ((handler nil)
        (conn nil))
    (call-with-test-context
     #'(lambda (context)
         (setf handler (make-instance 'dead-name-client :context context)
               conn (raw-connect context "no-such-host.invalid" 502 handler))
         (is (null (dead-name-client-errors handler)))))
    (is (not (dead-name-client-connected-p handler)))
    (is (= 1 (length (dead-name-client-errors handler))))
    (is (eq :connect-failed (raw-connection-state conn)))))

;;; the teardown of a context

(defclass teardown-witness ()
  ((context :initarg :context :reader witness-context)
   (events :initform '() :accessor witness-events
           :documentation "What the handler was told, newest first")
   (peer :initarg :peer :initform nil :accessor witness-peer
         :documentation "For a listener: the witness of the connections
         that it accepts"))
  (:documentation "A raw handler that notes everything it is told.  The
loop is stopped when the client side has received something: both
sides of the connection are open then."))

(defmethod on-raw-accept ((witness teardown-witness) listener conn)
  (declare (ignore listener conn))
  (push :accept (witness-events witness))
  (witness-peer witness))

(defmethod on-raw-connected ((witness teardown-witness) conn)
  (push :connected (witness-events witness))
  (raw-write conn (babel:string-to-octets "ping")))

(defmethod on-raw-connect-error ((witness teardown-witness) conn message)
  (declare (ignore conn))
  (push (list :connect-error message) (witness-events witness)))

(defmethod on-raw-rx ((witness teardown-witness) conn octets)
  (push :rx (witness-events witness))
  (cond ((witness-peer witness)
         ;; the client: it has its answer, both sides are open
         (stop-context (witness-context witness)))
        (t
         (raw-write conn octets))))

(defmethod on-raw-closed ((witness teardown-witness) conn)
  (declare (ignore conn))
  (push :closed (witness-events witness)))

(deftest test-lws-teardown-tells-the-application-nothing () ()
  ;; A context is destroyed with a listener, both sides of a connection,
  ;; a timer and a deferred thunk in it.  For the application that is
  ;; not a loss of its connections: no handler is called.  The timer
  ;; does not fire and the thunk does not run; that was so before the
  ;; handlers were silenced too, and is here so that it stays so.
  (let ((witnesses '())
        (timed-out-p nil)
        (ran '())
        (at-the-end-of-the-loop nil))
    (flet ((heard ()
             (mapcar #'(lambda (witness)
                         (reverse (witness-events witness)))
                     witnesses)))
      (with-lws-context (context)
        (let* ((accepted (make-instance 'teardown-witness :context context))
               (listener-witness (make-instance 'teardown-witness
                                                :context context :peer accepted))
               ;; the client stops the loop: its peer slot only says so
               (client (make-instance 'teardown-witness :context context :peer t))
               (listener (raw-listen context 0 listener-witness :iface "127.0.0.1")))
          (setf witnesses (list listener-witness accepted client))
          (schedule context *test-timeout-seconds*
                    #'(lambda ()
                        (setf timed-out-p t)
                        (stop-context context)))
          (raw-connect context "127.0.0.1" (raw-listener-port listener) client)
          (run-context context)
          ;; the loop has returned with everything open; the
          ;; application leaves a timer and a deferred thunk behind
          (schedule context 0 #'(lambda () (push :timer ran)))
          (defer context #'(lambda () (push :deferred ran)))
          (setf at-the-end-of-the-loop (heard))))
      ;; the context is destroyed
      (is-false timed-out-p)
      (is (equal '((:accept) (:rx) (:connected :rx)) at-the-end-of-the-loop))
      (is (equal at-the-end-of-the-loop (heard)))
      (is (null ran)))))

;;; the call hook

(defun call-with-noted-calls (fn)
  "Call FN with a call hook that notes the names it is called with.
Returns the names, in the order of the calls."
  (let ((names '()))
    (let ((*call-hook* #'(lambda (name) (push name names))))
      (funcall fn))
    (reverse names)))

(deftest test-lws-call-hook () ()
  ;; each function of the public interface tells the hook its name
  ;; before it does anything
  (is (equal '(schedule cancel-timer raw-listen raw-listener-port raw-listener-close)
             (call-with-noted-calls
              #'(lambda ()
                  (with-lws-context (context)
                    (cancel-timer (schedule context 10 #'(lambda ())))
                    (let ((listener (raw-listen context 0 (make-instance 'echo-server)
                                                :iface "127.0.0.1")))
                      (is (plusp (raw-listener-port listener)))
                      (raw-listener-close listener)))))))
  ;; no hook is the normal state
  (is (null *call-hook*)))

(defclass failed-connect-client ()
  ((context :accessor failed-connect-client-context :initform nil)
   (errors :accessor failed-connect-client-errors :initform 0)
   (at-once-p :accessor failed-connect-client-at-once-p :initform nil))
  (:documentation "A raw handler that counts its connect errors and
stops the loop at the first one.  It calls nothing that has a hook."))

(defmethod on-raw-connect-error ((client failed-connect-client) connection message)
  (declare (ignore connection message))
  (incf (failed-connect-client-errors client))
  (stop-context (failed-connect-client-context client)))

(deftest test-lws-call-hook-not-for-the-library () ()
  ;; What the library does for itself does not reach the hook.  The
  ;; teardown of a context cancels the timers that are left...
  (is (equal '(schedule)
             (call-with-noted-calls
              #'(lambda ()
                  (with-lws-context (context)
                    (schedule context 10 #'(lambda ())))))))
  ;; ...and RAW-CONNECT makes a timer to report a name that does not
  ;; resolve, where libwebsockets resolves names at once (see
  ;; TEST-LWS-RAW-UNRESOLVABLE-HOST).  The one SCHEDULE here is the
  ;; timeout of CALL-WITH-TEST-CONTEXT.
  (let ((handler (make-instance 'failed-connect-client)))
    (is (equal '(schedule raw-connect)
               (call-with-noted-calls
                #'(lambda ()
                    (call-with-test-context
                     #'(lambda (context)
                         (setf (failed-connect-client-context handler) context)
                         (let ((conn (raw-connect context "no-such-host.invalid" 502
                                                  handler)))
                           ;; The library's own timer is in use only where
                           ;; the name fails at once, inside RAW-CONNECT.
                           ;; Where it does, say so; where libwebsockets
                           ;; resolves names later, this test shows less.
                           (when (eq :connect-failed (raw-connection-state conn))
                             (setf (failed-connect-client-at-once-p handler) t)))))))))
    (is (= 1 (failed-connect-client-errors handler)))
    (unless (failed-connect-client-at-once-p handler)
      (warn "libwebsockets resolved the name later: the timer of RAW-CONNECT was not used"))))

(deftest test-lws-call-hook-not-for-the-mqtt-connect-timer () ()
  ;; the same for MQTT-CONNECT, which makes a timer to report a name
  ;; that does not resolve
  (let ((errors 0))
    (is (equal '(schedule mqtt-connect)
               (call-with-noted-calls
                #'(lambda ()
                    (call-with-test-context
                     #'(lambda (context)
                         (let ((session
                                 (mqtt-connect context
                                               :host "no-such-host.invalid"
                                               :client-id "call-hook-test"
                                               :on-connect-error
                                               #'(lambda (session message)
                                                   (declare (ignore session message))
                                                   (incf errors)
                                                   (stop-context context)))))
                           ;; as in the raw test: the timer is in use
                           ;; only where the name fails at once
                           (when (lws::mqtt-session-wsi session)
                             (warn "libwebsockets resolved the name later: ~
                                    the timer of MQTT-CONNECT was not used")))))))))
    (is (= 1 errors))))

(deftest test-lws-without-call-hook () ()
  ;; calls inside the form are not noted, and the hook is back after it
  (is (equal '(schedule cancel-timer)
             (call-with-noted-calls
              #'(lambda ()
                  (with-lws-context (context)
                    (let ((unnoted (without-call-hook
                                     (schedule context 10 #'(lambda ())))))
                      (cancel-timer (schedule context 10 #'(lambda ())))
                      (without-call-hook
                        (cancel-timer unnoted)))))))))

(deftest test-lws-note-lws-call () ()
  ;; the form that DEFINE-LWS-FUNCTION puts into a function, for a
  ;; definition that the macro does not fit
  (is (equal '(some-call other-call)
             (call-with-noted-calls
              #'(lambda ()
                  (is (null (multiple-value-list (lws::note-lws-call 'some-call))))
                  (lws::note-lws-call 'other-call)))))
  ;; with no hook it does nothing
  (is (null (multiple-value-list (lws::note-lws-call 'some-call)))))

#+sbcl
(defun calls-by-name (symbol)
  "The calls of the function SYMBOL by name in compiled code, from the
cross-reference data of the compiler: a list of (CALLER SYMBOL
FILE-NAME KIND).  KIND is :LIBRARY for a file of the library (they are
all in its directory itself), :LWS-REPL for the file of that system,
:THIS-FILE, or NIL for any other file."
  (let ((library-directory (pathname-directory
                            (truename (asdf:system-source-directory :lws))))
        (this-file (truename (asdf:system-relative-pathname :lws.tests
                                                            "tests/lws-test.lisp"))))
    (iter (for (caller . source) in (sb-introspect:who-calls symbol))
          (for path = (when-let ((path (sb-introspect:definition-source-pathname
                                        source)))
                        (probe-file path)))
          (when path
            (collect (list caller symbol (file-namestring path)
                           (cond ((equal path this-file) :this-file)
                                 ((not (equal library-directory
                                              (pathname-directory path)))
                                  nil)
                                 ((equal "lws-repl" (pathname-name path)) :lws-repl)
                                 (t :library))))))))

#+sbcl
(deftest test-lws-call-hook-not-called-by-the-library () ()
  ;; The library calls no function that has the hook: it has plain
  ;; functions for its own use (%SCHEDULE for SCHEDULE).  LWS-REPL is
  ;; the exception, on purpose.
  ;;
  ;; This sees, in a function of a system that is loaded: a call by
  ;; name, #'NAME, and FUNCALL or APPLY of a constant 'NAME.  It does
  ;; not see: a call of a name that is found at run time; a call in a
  ;; toplevel form, which runs once at load time; a file that was
  ;; compiled with no cross-reference data; a definition that calls
  ;; NOTE-LWS-CALL itself, which has no mark.
  (let ((calls (iter (for symbol in-package :lws)
                     (when (and (eq (symbol-package symbol) (find-package :lws))
                                (get symbol 'lws::call-hook))
                       (appending (calls-by-name symbol))))))
    (is (null (remove :library calls :key #'fourth :test-not #'eq)))
    ;; The data is there, and the files are told apart: a call that
    ;; this file makes, and two that the library makes of a plain
    ;; function.
    (is (member '(call-with-test-context schedule "lws-test.lisp" :this-file) calls
                :test #'equal))
    (let ((plain-calls (calls-by-name 'lws::%schedule)))
      (is (member '(lws::%raw-connect lws::%schedule "raw.lisp" :library) plain-calls
                  :test #'equal))
      (is (member '(mqtt-connect lws::%schedule "mqtt.lisp" :library) plain-calls
                  :test #'equal)))))

(define-condition refused-call (error)
  ((name :initarg :name :reader refused-call-name)))

(deftest test-lws-call-hook-can-stop-a-call () ()
  ;; a hook that signals: the function does nothing
  (with-lws-context (context)
    (let ((timers-before (hash-table-count lws::*lws-timers*)))
      (signals refused-call
        (let ((*call-hook* #'(lambda (name)
                               (error 'refused-call :name name))))
          (schedule context 10 #'(lambda ()))))
      (is (= timers-before (hash-table-count lws::*lws-timers*))))))

(deftest test-lws-define-lws-function () ()
  ;; the form is DEFUN: lambda list, documentation and values stay
  (eval '(lws::define-lws-function hook-test-function (a &key (b (* 2 a)))
          "The documentation."
          (declare (type fixnum a))
          (values a b)))
  (eval '(lws::define-lws-function hook-test-empty ()))
  ;; a name that is not a symbol is refused when the form is expanded
  (signals type-error
    (macroexpand-1 '(lws::define-lws-function (setf hook-test-function) (value a)
                     (list value a))))
  (let ((function (symbol-function 'hook-test-function))
        (empty (symbol-function 'hook-test-empty)))
    ;; the function is noted on its name
    (is (eq function (get 'hook-test-function 'lws::call-hook)))
    (is (equal "The documentation." (documentation 'hook-test-function 'function)))
    (is (equal '(2 4) (multiple-value-list (funcall function 2))))
    (is (equal '(hook-test-function hook-test-empty)
               (call-with-noted-calls
                #'(lambda ()
                    (is (equal '(2 5) (multiple-value-list (funcall function 2 :b 5))))
                    ;; an empty body gives NIL, not what the hook returned
                    (is (null (funcall empty)))))))))

(defparameter *exported-without-call-hook*
  '(;; what makes, runs and stops a context, and its settings
    make-lws-context destroy-lws-context call-with-lws-context with-lws-context
    run-context stop-context set-log-level
    ;; the form that turns the hook off
    without-call-hook
    ;; values that an application was told of already, or passed in
    raw-connection-state raw-connection-handler mqtt-session-established-p
    ;; the content codings and the compression functions: no I/O
    register-http-content-coding http-compressible-content-type-p
    parse-accept-encoding http-choose-content-coding
    compress-octets decompress-octets
    ;; a helper for tests
    modbus-test-openpty)
  "The exported functions and macros of LWS that have no call hook,
besides the handler generic functions (ON-...) and the LWS-VNC system
(VNC-..., RFB-...).  The reasons are in the comment \"the call hook\"
in context.lisp.")

(defun call-hook-exempt-by-name-p (symbol)
  "True for a handler generic function, and for the names of the
LWS-VNC system."
  (let ((name (symbol-name symbol)))
    (or (and (starts-with-subseq "ON-" name)
             (typep (fdefinition symbol) 'generic-function))
        (starts-with-subseq "VNC-" name)
        (starts-with-subseq "RFB-" name))))

(deftest test-lws-call-hook-covers-the-package () ()
  ;; Every exported function has the hook, or is on the list above, or
  ;; is exempt by its name.  This looks at what is loaded: a system
  ;; that defines functions in the package (LWS-COMPRESS, LWS-VNC) is
  ;; covered when the test runs with it.
  (let ((unhooked '())
        (with-setf '())
        (bad-in-list '()))
    (do-external-symbols (symbol :lws)
      (let ((listed-p (member symbol *exported-without-call-hook*)))
        (when (fboundp symbol)
          (unless (or listed-p
                      (call-hook-exempt-by-name-p symbol)
                      ;; the function that the form made, not a later
                      ;; plain definition of the name
                      (and (functionp (get symbol 'lws::call-hook))
                           (eq (get symbol 'lws::call-hook) (fdefinition symbol))))
            (push symbol unhooked)))
        ;; a way to set something has no hook: only a listed reader
        ;; may have one
        (when (and (fboundp (list 'setf symbol))
                   (not listed-p)
                   (not (and (fboundp symbol) (call-hook-exempt-by-name-p symbol))))
          (push symbol with-setf))))
    ;; the list has nothing that is hooked or gone
    (dolist (symbol *exported-without-call-hook*)
      (unless (and (not (get symbol 'lws::call-hook))
                   (eq :external (nth-value 1 (find-symbol (symbol-name symbol) :lws))))
        (push symbol bad-in-list)))
    (is (null unhooked))
    (is (null with-setf))
    (is (null bad-in-list))))
