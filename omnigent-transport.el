;;; omnigent-transport.el --- Omnigent HTTP, SSE, and WebSocket transport -*- lexical-binding: t; -*-

;; Copyright (C) 2026
;; Package-Requires: ((emacs "29.1") (websocket "1.16"))

;;; Commentary:
;; Small REST, session-stream, and session-updates client for Omnigent.
;;
;; REST callbacks receive (STATUS BODY).  STATUS is the HTTP status code, or
;; url-retrieve's status plist when no HTTP response arrived.  BODY is parsed
;; JSON when possible, otherwise the raw response string.
;;
;; Stream event callbacks receive (EVENT-NAME DATA).  Snapshot callbacks use
;; the REST callback signature and run after each stream connection starts.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'url)
(require 'url-http)
(require 'url-util)
(require 'omnigent-options)

(defvar omnigent-transport--generation 0
  "Generation of the current server connection.")
(defvar omnigent-transport--streams nil
  "Session streams associated with the current server.")
(defvar omnigent-transport--updates nil
  "Session update connections associated with the current server.")

(defvar omnigent-transport--logins (make-hash-table :test #'equal)
  "Callbacks waiting for password login by server origin.")

(defvar omnigent-transport--requests nil
  "Response buffers for pending HTTP requests.")

(defun omnigent-transport-reset ()
  "Stop connections and invalidate requests for the current server."
  (cl-incf omnigent-transport--generation)
  (clrhash omnigent-transport--logins)
  (dolist (process (process-list))
    (when (memq (process-buffer process) omnigent-transport--requests)
      ;; Remove the connection from the pool without retrying the request.
      (set-process-sentinel process #'url-http-idle-sentinel)
      (delete-process process)))
  (dolist (buffer omnigent-transport--requests)
    (when (buffer-live-p buffer)
      (kill-buffer buffer)))
  (setq omnigent-transport--requests nil)
  (mapc
   #'omnigent-transport-stop-session-stream
   omnigent-transport--streams)
  (mapc
   #'omnigent-transport-stop-session-updates
   omnigent-transport--updates)
  (setq
   omnigent-transport--streams nil
   omnigent-transport--updates nil))

(defconst omnigent-transport--watchdog-interval 5
  "Seconds between connection liveness checks.")
(defconst omnigent-transport--stream-max-age 270
  "Maximum SSE request duration in seconds, below the gateway's five-minute cap.")
(defconst omnigent-transport--reconnect-min-delay 1.0)
(defconst omnigent-transport--reconnect-max-delay 15.0)

(cl-defstruct
 (omnigent-stream (:constructor omnigent-transport--make-stream))
 session-id
 event-callback
 snapshot-callback
 error-callback
 connect-callback
 process
 timer
 stopped
 failures
 attempt
 state-callback
 retry-predicate
 ready
 last-activity
 last-check
 watchdog
 skip-history
 snapshot-active
 snapshot-timer
 snapshot-again)

(cl-defstruct
 (omnigent-session-updates
  (:constructor omnigent-transport--make-session-updates))
 frame-callback
 error-callback
 open-callback
 websocket
 timer
 session-ids
 stopped
 failures
 attempt
 connected
 failed
 last-activity
 last-check
 watchdog
 lost)

(defun omnigent-transport--url (path)
  "Return the server URL with PATH appended."
  (concat (string-remove-suffix "/" omnigent-server-url) path))

(defvar omnigent-transport--login-tokens
  (make-hash-table :test #'equal)
  "Password login tokens by server origin.")

(defun omnigent-transport--origin ()
  "Return the scheme, host, and effective port of the server."
  (let ((url (url-generic-parse-url omnigent-server-url)))
    (list
     (downcase (url-type url))
     (downcase (url-host url))
     (url-port url))))

(defun omnigent-transport--auth-headers ()
  "Return the bearer header from the token function or login cache."
  (let ((token
         (if omnigent-auth-token-function
             (let ((value (funcall omnigent-auth-token-function)))
               (unless (and (stringp value)
                            (not (string-empty-p value)))
                 (user-error
                  "Omnigent token function returned no token"))
               value)
           (gethash
            (omnigent-transport--origin)
            omnigent-transport--login-tokens))))
    (when token
      `(("Authorization" . ,(concat "Bearer " token))))))

(defun omnigent-transport--finish-login (origin token)
  "Cache TOKEN for ORIGIN and notify all waiting requests."
  (let ((callbacks (gethash origin omnigent-transport--logins)))
    (remhash origin omnigent-transport--logins)
    (when token
      (puthash origin token omnigent-transport--login-tokens))
    (dolist (callback (nreverse callbacks))
      (run-at-time 0 nil callback token))))

(defun omnigent-transport--login (origin generation)
  "Get credentials and start a password login for ORIGIN and GENERATION."
  (let ((started nil))
    (unwind-protect
        (condition-case err
            (when (= generation omnigent-transport--generation)
              (unless (or (equal (car origin) "https")
                          (member
                           (cadr origin)
                           '("localhost" "127.0.0.1" "[::1]" "::1")))
                (user-error "Omnigent password login requires HTTPS"))
              (let ((username
                     (or omnigent-username
                         (read-string
                          (format "Omnigent username for %s: "
                                  (cadr origin)))))
                    (password
                     (or (and omnigent-password-function
                              (funcall omnigent-password-function))
                         (read-passwd "Omnigent password: "))))
                (when (= generation omnigent-transport--generation)
                  (let ((url-max-redirections 0))
                    (omnigent-transport--send-request
                     "POST"
                     "/auth/login"
                     (lambda (status body)
                       (let ((token
                              (and (omnigent-transport-success-p
                                    status)
                                   (listp body)
                                   (alist-get 'token body))))
                         (unless (and (stringp token)
                                      (not (string-empty-p token)))
                           (setq token nil)
                           (message "Omnigent login failed (%s)"
                                    (if (integerp status)
                                        status
                                      "connection error")))
                         (omnigent-transport--finish-login
                          origin token)))
                     `((username . ,username) (password . ,password))
                     nil
                     generation))
                  (setq started t))))
          (quit
           (message "Omnigent login canceled"))
          (error
           (message "%s" (error-message-string err))))
      (unless started
        (omnigent-transport--finish-login origin nil)))))

(defun omnigent-transport--recover-auth (headers retried callback)
  "Handle a 401 for HEADERS and call CALLBACK with a replacement token or nil.
RETRIED means that this request already attempted password login."
  (if omnigent-auth-token-function
      (progn
        (message "Omnigent authentication failed. Check your token.")
        (funcall callback nil))
    (let* ((origin (omnigent-transport--origin))
           (token (gethash origin omnigent-transport--login-tokens))
           (rejected (cdr (assoc-string "Authorization" headers t))))
      (when (and token (equal rejected (concat "Bearer " token)))
        (remhash origin omnigent-transport--login-tokens)
        (setq token nil))
      (cond
       (retried
        (funcall callback nil))
       (token
        (funcall callback token))
       (t
        (unless (gethash origin omnigent-transport--logins)
          (run-at-time 0 nil #'omnigent-transport--login
                       origin
                       omnigent-transport--generation))
        (puthash
         origin
         (cons
          callback (gethash origin omnigent-transport--logins))
         omnigent-transport--logins))))))

(defun omnigent-transport--request-headers (&optional session-id)
  "Return all headers for a transport request.
Call header functions with SESSION-ID, or nil for non-session requests.
Put user-configured extra headers first, then replace them with
authentication headers when both use the same header name."
  (omnigent-transport--merge-headers
   (thread-last
    omnigent-extra-headers
    (mapcar
     (lambda (header)
       (cl-destructuring-bind
        (key . value) header
        `(,key
          .
          ,(if (functionp value)
               (funcall value session-id)
             value)))))
    (cl-remove-if-not (lambda (header) (cdr header))))
   (omnigent-transport--auth-headers)))

(defun omnigent-transport--merge-headers (&rest header-lists)
  "Merge HEADER-LISTS into one alist without duplicate header names."
  (cl-remove-duplicates
   (apply #'append header-lists)
   :key (lambda (header) (downcase (car header)))
   :test #'equal))

(defun omnigent-transport--session-path (session-id &optional suffix)
  "Return the API path for SESSION-ID with optional SUFFIX appended."
  (concat
   "/v1/sessions/" (url-hexify-string session-id) (or suffix "")))

(defun omnigent-transport--response-body ()
  "Return the current HTTP response body as parsed JSON or a raw string.
Preserve Connect JSON stream frames as bytes.  Return nil for an empty body."
  (let ((start
         (if (and (boundp 'url-http-end-of-headers)
                  (markerp url-http-end-of-headers))
             (marker-position url-http-end-of-headers)
           (save-excursion
             (goto-char (point-min))
             (if (re-search-forward "\r\n\r\n\\|\n\n" nil t)
                 (point)
               (point-max))))))
    (let ((connect-stream
           (save-excursion
             (goto-char (point-min))
             (let ((case-fold-search t))
               (re-search-forward
                "^Content-Type:[ \t]*application/connect[+]json\\b"
                start t)))))
      (goto-char start)
      ;; url-http's header marker points at the last newline.
      (when (and connect-stream (eq (char-after) ?\n))
        (forward-char))
      (let ((raw
             (buffer-substring-no-properties (point) (point-max))))
        (cond
         (connect-stream
          raw)
         ((string-empty-p raw)
          nil)
         (t
          (condition-case nil
              (json-parse-string raw
                                 :object-type 'alist
                                 :array-type 'array
                                 :null-object nil
                                 :false-object
                                 :json-false)
            (json-parse-error
             raw))))))))

(defvar omnigent-transport--response-headers nil
  "Alist of lowercase header names and values for the current response.
Bound only while a response callback runs.")

(defun omnigent-transport--parse-response-headers ()
  "Return the current HTTP response headers as a lowercase-name alist."
  (save-excursion
    (goto-char (point-min))
    (let ((end
           (if (and (boundp 'url-http-end-of-headers)
                    (markerp url-http-end-of-headers))
               (marker-position url-http-end-of-headers)
             (save-excursion
               (if (re-search-forward "\r?\n\r?\n" nil t)
                   (point)
                 (point-max)))))
          headers)
      (forward-line 1)
      (while (re-search-forward
              "^\\([^:\r\n]+\\):[ \t]*\\([^\r\n]*\\)"
              end t)
        (push (cons
               (downcase (match-string-no-properties 1))
               (string-trim-right (match-string-no-properties 2)))
              headers))
      (nreverse headers))))

(defun omnigent-transport-response-header (name)
  "Return response header NAME while a response callback runs."
  (cdr (assoc (downcase name) omnigent-transport--response-headers)))

(defun omnigent-transport--url-callback (status callback generation)
  "Call CALLBACK with STATUS and the response for current GENERATION.
Use the HTTP status when available, and always kill the response buffer."
  (let ((response-buffer (current-buffer)))
    (setq omnigent-transport--requests
          (delq response-buffer omnigent-transport--requests))
    (unwind-protect
        (let ((http-status
               (and (boundp 'url-http-response-status)
                    url-http-response-status)))
          (when (or (null generation)
                    (= generation omnigent-transport--generation))
            (let ((omnigent-transport--response-headers
                   (omnigent-transport--parse-response-headers)))
              (funcall callback
                       (or http-status status)
                       (unless (eq http-status 204)
                         (omnigent-transport--response-body))))))
      (when (buffer-live-p response-buffer)
        (kill-buffer response-buffer)))))

(defun omnigent-transport--skip-url-auth (original proxy)
  "Let Omnigent handle server challenges and ORIGINAL handle PROXY challenges."
  (if (and (not proxy)
           (eq
            url-callback-function #'omnigent-transport--url-callback))
      t
    (funcall original proxy)))

(advice-add
 'url-http-handle-authentication
 :around #'omnigent-transport--skip-url-auth)

(defun omnigent-transport--server-connections (&optional server-url)
  "Prune dead HTTP connections and return live ones for SERVER-URL.
SERVER-URL defaults to the current Omnigent server."
  (let* ((url
          (url-generic-parse-url (or server-url omnigent-server-url)))
         (host (url-host url))
         (port (url-port url))
         processes)
    (maphash
     (lambda (key value)
       (when (and (equal (car key) host)
                  (equal
                   (if (consp (cdr key))
                       (cadr key)
                     (cdr key))
                   port))
         ;; Emacs bug#81780: finding a dead connection in the pool
         ;; can make `url-http-idle-sentinel' call `string-trim' on nil.
         (let ((live (cl-delete-if-not #'process-live-p value)))
           (unless (eq live value)
             (puthash key live url-http-open-connections))
           (setq processes (append live processes)))))
     url-http-open-connections)
    processes))

(defun omnigent-transport--discard-connections ()
  "Close the pooled connections to the current server.
Later requests open new connections."
  (dolist (process (omnigent-transport--server-connections))
    (set-process-sentinel process #'url-http-idle-sentinel)
    (delete-process process)))

(defun omnigent-transport--fail-requests ()
  "Close the connections of pending requests and report a connection error.
Do not send the requests again, because the server can have received them."
  (dolist (buffer (copy-sequence omnigent-transport--requests))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (let ((process (get-buffer-process buffer)))
          (when process
            (set-process-sentinel process #'ignore)
            (delete-process process)))
        (setq-local url-http-response-status nil)
        (setf (car url-callback-arguments)
              (append
               '(:error
                 (error connection-failed "connection lost"))
               (car url-callback-arguments)))
        (apply url-callback-function url-callback-arguments)))))

(defun omnigent-transport--send-request
    (method path callback data headers generation &optional retried)
  "Send METHOD and DATA to PATH with HEADERS and call CALLBACK for GENERATION.
When a GET on a reused connection gets 403, close the pooled connections
and send the GET once more on a new connection.  A connection opened on an
earlier network route can get 403 from an IP access list.  RETRIED means
that this request is that second GET."
  (let ((url-request-method method)
        (url-request-extra-headers
         ;; A multibyte header can promote the UTF-8 body bytes when
         ;; url-http concatenates the request.
         (mapcar
          (lambda (header)
            (cons
             (encode-coding-string (car header) 'utf-8)
             (encode-coding-string (cdr header) 'utf-8)))
          (omnigent-transport--merge-headers
           (when (and data (not (stringp data)))
             '(("Content-Type" . "application/json")))
           headers)))
        (url-request-data
         (when data
           (if (stringp data)
               data
             (encode-coding-string (json-encode data) 'utf-8)))))
    (let* ((pooled (omnigent-transport--server-connections))
           (reused nil)
           (buffer
            (url-retrieve
             (omnigent-transport--url path)
             #'omnigent-transport--url-callback
             (list
              (lambda (status body)
                (if (and reused
                         (not retried)
                         (eql status 403)
                         (equal method "GET"))
                    (progn
                      (omnigent-transport--discard-connections)
                      (omnigent-transport--send-request
                       method path callback data headers generation
                       t))
                  (funcall callback status body)))
              generation)
             t
             t)))
      (when (buffer-live-p buffer)
        (setq reused
              (memq
               (with-current-buffer buffer
                 (and (boundp 'url-http-process) url-http-process))
               pooled))
        (push buffer omnigent-transport--requests))
      buffer)))

(cl-defun
 omnigent-transport--request
 (session-id
  method path callback &optional data (headers nil headers-p))
 "Send METHOD to PATH for SESSION-ID and call CALLBACK with status and body.
Encode DATA as JSON, or send a byte string as supplied.
Resolve HEADERS only when the caller omitted them."
 (unless (string-prefix-p "/" path)
   (error "Omnigent API path must start with /: %s" path))
 (let ((headers
        (if headers-p
            headers
          (omnigent-transport--request-headers session-id)))
       (generation omnigent-transport--generation))
   (omnigent-transport--send-request
    method path
    (lambda (status body)
      (if (not (eql status 401))
          (funcall callback status body)
        (omnigent-transport--recover-auth
         headers nil
         (lambda (token)
           (when (= generation omnigent-transport--generation)
             (if token
                 (let ((retry-headers
                        (omnigent-transport--merge-headers
                         headers
                         `(("Authorization" .
                            ,(concat "Bearer " token))))))
                   (omnigent-transport--send-request
                    method path
                    (lambda (status body)
                      (when (eql status 401)
                        (omnigent-transport--recover-auth
                         retry-headers t #'ignore))
                      (funcall callback status body))
                    data retry-headers generation))
               (funcall callback status body)))))))
    data headers generation)))

(defun omnigent-transport-request
    (method path callback &optional data)
  "Send METHOD to PATH and call CALLBACK with status and response body.
DATA, when non-nil, is JSON-encoded."
  (omnigent-transport--request nil method path callback data))

(defun omnigent-transport-success-p (status)
  "Return non-nil when STATUS is an HTTP success code from 200 through 299."
  (and (integerp status) (<= 200 status 299)))

(defun omnigent-transport-error-detail (body)
  "Return the diagnostic text from a REST or Connect error BODY."
  (let* ((fields (and (listp body) body))
         (detail
          (or (alist-get 'detail fields)
              (alist-get 'error fields)
              body))
         (nested (and (listp detail) detail))
         (code (or (alist-get 'code nested) (alist-get 'code fields)))
         (reason
          (or (alist-get 'message nested)
              (and (stringp detail) detail)
              (alist-get 'message fields))))
    (cond
     ((and code reason (not (equal code reason)))
      (format "%s: %s" code reason))
     (detail
      (format "%s" (or reason code detail))))))

(defun omnigent-transport-error-message (action status body)
  "Describe ACTION's failure STATUS with diagnostics from BODY.
A nil STATUS identifies a client-side processing failure.  This function
only formats text; the caller decides how to present it."
  (let ((detail (omnigent-transport-error-detail body)))
    (format "%s: %s%s"
            action (or status "client error")
            (if (or (null detail) (equal detail ""))
                ""
              (format " (%s)" detail)))))

(defun omnigent-transport-get-session (session-id callback)
  "Get SESSION-ID and call CALLBACK with status and response body."
  (omnigent-transport--request
   session-id
   "GET"
   (omnigent-transport--session-path session-id)
   callback))

(defun omnigent-transport-set-session-model
    (session-id model callback)
  "Set SESSION-ID's MODEL and call CALLBACK with status and response body."
  (omnigent-transport--request
   session-id
   "PATCH"
   (omnigent-transport--session-path session-id)
   callback
   `(("model_override" . ,model))))

(defun omnigent-transport-set-session-effort
    (session-id effort callback)
  "Set SESSION-ID's reasoning EFFORT and call CALLBACK with status and body."
  (omnigent-transport--request
   session-id
   "PATCH"
   (omnigent-transport--session-path session-id)
   callback
   `(("reasoning_effort" . ,effort))))

(defun omnigent-transport-set-session-permission
    (session-id field mode callback)
  "Set FIELD to MODE for SESSION-ID and call CALLBACK with status and body."
  (omnigent-transport--request
   session-id
   "PATCH"
   (omnigent-transport--session-path session-id)
   callback
   `((,field . ,mode))))

(cl-defun
 omnigent-transport-list-sessions
 (callback &optional project limit (headers nil headers-p))
 "List sessions for CALLBACK, optionally scoped to PROJECT with LIMIT.
Include visible session family members.
An empty PROJECT string selects unassigned sessions.
Use HEADERS when supplied."
 (let
     ((path
       (concat
        (format
         "/v1/sessions?limit=%d&sort_by=updated_at&order=desc&expand_families=true&visibility=mine"
         (max 1
              (min 1000 (or limit omnigent-transport-session-limit))))
        (when project
          (concat "&project=" (url-hexify-string project))))))
   (if headers-p
       (omnigent-transport--request
        nil "GET" path callback nil headers)
     (omnigent-transport-request "GET" path callback))))

(defun omnigent-transport-search-archived (query after callback)
  "Search archived titles and messages for QUERY after AFTER and call CALLBACK.
An empty QUERY lists the 10 most recently updated archived sessions."
  (omnigent-transport-request
   "GET"
   (concat
    "/v1/sessions?visibility=archived&include_archived=true&sort_by=updated_at&order=desc"
    (if (string-empty-p query)
        "&limit=10"
      (concat "&limit=50&search_query=" (url-hexify-string query)))
    (when after
      (concat "&after=" (url-hexify-string after))))
   callback))

(defun omnigent-transport-set-session-archived
    (session-id archived callback &optional delete-worktree)
  "Set SESSION-ID's ARCHIVED state and call CALLBACK with status and body.
When archiving, non-nil DELETE-WORKTREE requests worktree removal."
  (omnigent-transport--request
   session-id
   "PATCH"
   (omnigent-transport--session-path session-id)
   callback
   (cons
    (cons
     "archived"
     (if archived
         t
       :json-false))
    (when (and archived delete-worktree)
      '(("delete_worktree" . t))))))

(defun omnigent-transport-delete-session
    (session-id callback &optional delete-branch)
  "Delete SESSION-ID and call CALLBACK with status and response body.
If DELETE-BRANCH is non-nil, request removal of the managed worktree
and its local Git branch."
  (omnigent-transport--request
   session-id "DELETE"
   (omnigent-transport--session-path session-id
                                     (when delete-branch
                                       "?delete_branch=true"))
   callback))

(defun omnigent-transport-upload-inline-attachment
    (id name uri callback)
  "Upload base64 data URI to session ID as NAME, and pass results to CALLBACK."
  (unless (string-match
           "\\`data:\\([[:alnum:]/.+-]+\\)[^,]*;base64,\\(.*\\)\\'"
           uri)
    (error "Invalid inline attachment"))
  (omnigent-transport-upload-file
   id
   name
   (match-string 1 uri)
   (base64-decode-string (match-string 2 uri))
   callback))

(defun omnigent-transport-upload-file (id name mime bytes callback)
  "Upload BYTES as NAME with MIME type to session ID and call CALLBACK."
  (let*
      ((boundary
        (concat
         "omnigent-"
         (secure-hash
          'sha256 (format "%s%s" (current-time) (random)))))
       (filename (replace-regexp-in-string "[/\\\\\"\r\n]" "_" name))
       (data
        (concat
         (encode-coding-string
          (format
           "--%s\r\nContent-Disposition: form-data; name=\"file\"; filename=\"%s\"\r\nContent-Type: %s\r\n\r\n"
           boundary filename mime)
          'utf-8)
         bytes
         (encode-coding-string
          (format "\r\n--%s--\r\n" boundary) 'utf-8))))
    (omnigent-transport--request
     id
     "POST"
     (omnigent-transport--session-path id "/resources/files")
     callback
     data
     (omnigent-transport--merge-headers
      (omnigent-transport--request-headers id)
      `(("Content-Type" .
         ,(concat "multipart/form-data; boundary=" boundary)))))))

(defun omnigent-transport-list-child-sessions
    (parent-id callback &optional after)
  "List children of PARENT-ID after AFTER and pass the result to CALLBACK."
  (omnigent-transport--request
   parent-id "GET"
   (omnigent-transport--session-path parent-id
                                     (if after
                                         (concat
                                          "/child_sessions?after="
                                          (url-hexify-string after))
                                       "/child_sessions"))
   callback))

(defun omnigent-transport--session-write-ready-p
    (connected snapshot-ready restricted sandbox-status)
  "Return non-nil when CONNECTED and SNAPSHOT-READY permit session writes.
RESTRICTED is non-nil when writes are denied.  SANDBOX-STATUS is non-nil
while the sandbox is unavailable."
  (and connected
       snapshot-ready
       (not restricted)
       (not sandbox-status)))

(defun omnigent-transport--user-message-event
    (text &optional initial attachments)
  "Build a user message event for TEXT and ATTACHMENTS.
When INITIAL is non-nil, mark it as the first message."
  `(("type" . "message")
    ("data" .
     (("role" . "user")
      ("content" .
       ,(vconcat
         (list
          (list (cons "type" "input_text") (cons "text" text)))
         attachments))
      ,@
      (when initial
        '(("initial_message" . t)))))))

(defun omnigent-transport--output-item (item)
  "Return ITEM with its event data fields at the top level."
  (append item (alist-get 'data item)))

(defun omnigent-transport--starting-response-id (data)
  "Read the response ID from response or native running event DATA."
  (or (alist-get 'id (alist-get 'response data))
      (and (equal (alist-get 'status data) "running")
           (alist-get 'response_id data))))

(defun omnigent-transport-post-session-event
    (session-id event callback)
  "Post EVENT to SESSION-ID and call CALLBACK with status and response body."
  (omnigent-transport--request
   session-id
   "POST"
   (omnigent-transport--session-path session-id "/events")
   callback
   event))

(defun omnigent-transport--split-sse-frames (pending chunk)
  "Return complete SSE frames and remainder from PENDING plus CHUNK."
  (let* ((input (concat pending chunk))
         (trailing-cr (string-suffix-p "\r" input))
         frames)
    (when trailing-cr
      (setq input (substring input 0 -1)))
    (setq input (replace-regexp-in-string "\r\n\\|\r" "\n" input))
    (when trailing-cr
      (setq input (concat input "\r")))
    (while (string-match "\n\n" input)
      (push (substring input 0 (match-beginning 0)) frames)
      (setq input (substring input (match-end 0))))
    (cons (nreverse frames) input)))

(defun omnigent-transport--parse-sse-frame (frame)
  "Parse FRAME and return (EVENT-NAME . DATA), or nil when it has no data."
  (let ((event "message")
        data)
    (dolist (line (split-string frame "\n" t))
      (unless (string-prefix-p ":" line)
        (let* ((colon (string-match ":" line))
               (field
                (if colon
                    (substring line 0 colon)
                  line))
               (value
                (if colon
                    (substring line
                               (if (and (< (1+ colon) (length line))
                                        (eq
                                         (aref line (1+ colon)) ?\s))
                                   (+ colon 2)
                                 (1+ colon)))
                  "")))
          (cond
           ((equal field "event")
            (setq event value))
           ((equal field "data")
            (push value data))))))
    (when data
      (cons event (mapconcat #'identity (nreverse data) "\n")))))

(defun omnigent-transport--notify-error (stream error)
  "Send ERROR to STREAM's error callback without interrupting recovery."
  (when (omnigent-stream-error-callback stream)
    (condition-case err
        (funcall (omnigent-stream-error-callback stream) error)
      (error
       (display-warning
        'omnigent
        (format "Stream error callback failed: %s"
                (error-message-string err)))))))

(defun omnigent-transport--stream-filter (process chunk)
  "Parse SSE frames from PROCESS output CHUNK and deliver their events."
  (let* ((stream (process-get process 'omnigent-stream))
         (was-ready (omnigent-stream-ready stream))
         (split
          (omnigent-transport--split-sse-frames
           (or (process-get process 'omnigent-pending) "") chunk)))
    (when (and (eq process (omnigent-stream-process stream))
               (not (omnigent-stream-stopped stream)))
      (setf (omnigent-stream-last-activity stream) (float-time)))
    (process-put process 'omnigent-pending (cdr split))
    (dolist (frame (car split))
      (unless (or (omnigent-stream-stopped stream)
                  (not (eq process (omnigent-stream-process stream)))
                  (process-get process 'omnigent-done))
        (setf (omnigent-stream-ready stream) t)
        (let ((parsed (omnigent-transport--parse-sse-frame frame)))
          (when parsed
            (let ((data (cdr parsed)))
              (if (equal data "[DONE]")
                  (progn
                    (process-put process 'omnigent-done t)
                    (delete-process process))
                (let ((payload
                       (condition-case err
                           (json-parse-string
                            data
                            :object-type 'alist
                            :array-type 'array
                            :null-object nil
                            :false-object
                            :json-false)
                         (error
                          (omnigent-transport--notify-error
                           stream
                           (format "Invalid SSE JSON: %s"
                                   (error-message-string err)))
                          :invalid))))
                  (unless (eq payload :invalid)
                    (funcall (omnigent-stream-event-callback stream)
                             (car parsed)
                             payload)))))))))
    (when (and (not was-ready)
               (omnigent-stream-ready stream)
               (eq process (omnigent-stream-process stream))
               (not (omnigent-stream-stopped stream))
               (not (process-get process 'omnigent-done)))
      (omnigent-transport--stream-state stream 'connected))))

(cl-defun
 omnigent-transport--stream-command
 (session-id
  &optional
  (headers (omnigent-transport--request-headers session-id)))
 "Return the curl command that streams events for SESSION-ID with HEADERS."
 (let* ((url
         (omnigent-transport--url
          (concat
           (omnigent-transport--session-path session-id) "/stream")))
        (command
         (list
          (executable-find "curl")
          "--silent"
          "--show-error"
          "--no-buffer"
          "--fail"
          "--write-out"
          "omnigent-http-status:%{http_code}"
          "--max-time"
          (number-to-string omnigent-transport--stream-max-age)
          url)))
   (dolist (header headers)
     (setq command
           (append
            command
            (list "-H" (format "%s: %s" (car header) (cdr header))))))
   command))

(defun omnigent-transport--snapshot-current-p
    (stream attempt operation)
  "Return non-nil for STREAM's active ATTEMPT and snapshot OPERATION."
  (and (not (omnigent-stream-stopped stream))
       (= attempt (omnigent-stream-attempt stream))
       (eq operation (omnigent-stream-snapshot-active stream))))

(defun omnigent-transport--cancel-snapshot (stream)
  "Invalidate STREAM's composite read and cancel its deadline."
  (when (timerp (omnigent-stream-snapshot-timer stream))
    (cancel-timer (omnigent-stream-snapshot-timer stream)))
  (setf
   (omnigent-stream-snapshot-active stream) nil
   (omnigent-stream-snapshot-timer stream) nil
   (omnigent-stream-snapshot-again stream) nil))

(defun omnigent-transport--stream-snapshot
    (stream attempt status body &optional operation)
  "Deliver snapshot STATUS and BODY for STREAM's ATTEMPT and OPERATION once."
  (when (and (not (omnigent-stream-stopped stream))
             (= attempt (omnigent-stream-attempt stream))
             (or (null operation)
                 (eq
                  operation
                  (omnigent-stream-snapshot-active stream))))
    (let ((again (omnigent-stream-snapshot-again stream)))
      ;; Keep the operation active through the consumer: replay may request refresh.
      (when (timerp (omnigent-stream-snapshot-timer stream))
        (cancel-timer (omnigent-stream-snapshot-timer stream)))
      (unwind-protect
          (funcall (omnigent-stream-snapshot-callback stream)
                   status
                   body)
        (setq again
              (or again (omnigent-stream-snapshot-again stream)))
        (omnigent-transport--cancel-snapshot stream))
      (when (and again
                 (omnigent-transport-success-p status)
                 (not (omnigent-stream-stopped stream)))
        (omnigent-transport-refresh-session-stream stream)))))

(defun omnigent-transport--snapshot-timeout (stream attempt operation)
  "Fail STREAM's current snapshot OPERATION on ATTEMPT after its deadline."
  (when (omnigent-transport--snapshot-current-p
         stream attempt operation)
    (omnigent-transport--stream-snapshot
     stream attempt nil "Session snapshot timed out"
     operation)))

(defun omnigent-transport--stream-load-items
    (stream attempt operation body remaining before items)
  "Load bounded history for STREAM's ATTEMPT and OPERATION into BODY.
REMAINING limits items; BEFORE is the cursor and ITEMS is chronological."
  (let* ((path
          (omnigent-transport--session-path
           (omnigent-stream-session-id stream)))
         (query
          (format "/items?limit=%d&order=desc" (min 1000 remaining))))
    (when before
      (setq query
            (concat query "&after=" (url-hexify-string before))))
    (omnigent-transport--request
     (omnigent-stream-session-id stream) "GET" (concat path query)
     (lambda (status page)
       (when (omnigent-transport--snapshot-current-p
              stream attempt operation)
         (cond
          ((not (omnigent-transport-success-p status))
           (omnigent-transport--stream-snapshot
            stream attempt status page
            operation))
          ((not
            (and (listp page)
                 (vectorp (alist-get 'data page))
                 (memq (alist-get 'has_more page) '(t :json-false))
                 (<= (length (alist-get 'data page))
                     (min 1000 remaining))
                 (or (not (eq (alist-get 'has_more page) t))
                     (and (> (length (alist-get 'data page)) 0)
                          (stringp (alist-get 'last_id page))
                          (not
                           (string-empty-p (alist-get 'last_id page)))
                          (not
                           (equal
                            before (alist-get 'last_id page)))))))
           (omnigent-transport--stream-snapshot
            stream attempt nil "Invalid session history page"
            operation))
          (t
           (let* ((data (append (alist-get 'data page) nil))
                  (remaining (- remaining (length data)))
                  (items (nconc (nreverse data) items))
                  (cursor (alist-get 'last_id page)))
             (if (and (> remaining 0)
                      (eq (alist-get 'has_more page) t))
                 (condition-case err
                     (omnigent-transport--stream-load-items
                      stream
                      attempt
                      operation
                      body
                      remaining
                      cursor
                      items)
                   (error
                    (if (omnigent-transport--snapshot-current-p
                         stream attempt operation)
                        (omnigent-transport--stream-snapshot
                         stream attempt nil (error-message-string err)
                         operation)
                      (signal (car err) (cdr err)))))
               (setf (alist-get 'items body) (vconcat items))
               (omnigent-transport--stream-snapshot
                stream attempt status body
                operation))))))))))

(defun omnigent-transport--snapshot-host
    (stream attempt operation body callback &optional seen)
  "Call CALLBACK with the effective host of BODY for the active snapshot.
Follow side chat and subagent parents while the snapshot is current.
STREAM, ATTEMPT and OPERATION identify the snapshot.
SEEN contains the session IDs already visited."
  (let ((host (alist-get 'host_id body))
        (parent
         (or (alist-get 'side_chat_parent_id body)
             (alist-get
              'omnigent.side_chat.source_id (alist-get 'labels body))
             (when (equal (alist-get 'kind body) "sub_agent")
               (alist-get 'parent_session_id body)))))
    (if (or host
            (not (stringp parent))
            (string-empty-p parent)
            (member parent seen))
        (funcall callback host)
      (omnigent-transport--request
       parent "GET"
       (concat
        (omnigent-transport--session-path parent)
        "?include_items=false")
       (lambda (status metadata)
         (when (omnigent-transport--snapshot-current-p
                stream attempt operation)
           (if (and (omnigent-transport-success-p status)
                    (listp metadata))
               (omnigent-transport--snapshot-host
                stream attempt operation metadata callback
                (cons parent seen))
             (funcall callback nil))))))))

(defun omnigent-transport--stream-finish-metadata
    (stream attempt operation status body)
  "Read transcript data after metadata STATUS and BODY for STREAM's snapshot."
  (if (omnigent-stream-skip-history stream)
      (progn
        (setf (alist-get 'items body) [])
        (omnigent-transport--stream-snapshot
         stream attempt status body
         operation))
    (condition-case err
        (omnigent-transport--stream-load-items
         stream
         attempt
         operation
         body
         (max 1 omnigent-transport-history-limit)
         nil
         nil)
      (error
       (if (omnigent-transport--snapshot-current-p
            stream attempt operation)
           (omnigent-transport--stream-snapshot
            stream attempt nil (error-message-string err)
            operation)
         (signal (car err) (cdr err)))))))

(defun omnigent-transport--stream-load-snapshot (stream attempt)
  "Start one composite snapshot for STREAM and ATTEMPT, coalescing refreshes."
  (if (omnigent-stream-snapshot-active stream)
      (setf (omnigent-stream-snapshot-again stream) t)
    (let ((operation (make-symbol "snapshot"))
          (path
           (omnigent-transport--session-path
            (omnigent-stream-session-id stream))))
      (setf
       (omnigent-stream-snapshot-active stream) operation
       (omnigent-stream-snapshot-timer stream)
       (run-at-time omnigent-transport-snapshot-timeout
                    nil
                    #'omnigent-transport--snapshot-timeout
                    stream
                    attempt
                    operation))
      (when (omnigent-stream-connect-callback stream)
        (funcall (omnigent-stream-connect-callback stream)))
      (condition-case err
          (omnigent-transport--request
           (omnigent-stream-session-id stream)
           "GET"
           (concat path "?include_items=false")
           (lambda (status body)
             (when (omnigent-transport--snapshot-current-p
                    stream attempt operation)
               (cond
                ((not (omnigent-transport-success-p status))
                 (omnigent-transport--stream-snapshot
                  stream attempt status body
                  operation))
                ((not (listp body))
                 (omnigent-transport--stream-snapshot
                  stream attempt nil "Invalid session metadata"
                  operation))
                (t
                 (omnigent-transport--snapshot-host
                  stream
                  attempt
                  operation
                  body
                  (lambda (host)
                    (when (and host (not (alist-get 'host_id body)))
                      (setq body (copy-alist body))
                      (setf (alist-get 'host_id body) host))
                    (omnigent-transport--stream-finish-metadata
                     stream attempt operation status body))
                  (list (omnigent-stream-session-id stream))))))))
        (error
         (if (omnigent-transport--snapshot-current-p
              stream attempt operation)
             (omnigent-transport--stream-snapshot
              stream attempt nil (error-message-string err)
              operation)
           (signal (car err) (cdr err))))))))

(defun omnigent-transport--reconnect-delay (failures)
  "Return the capped reconnect delay in seconds for FAILURES."
  (if (zerop failures)
      omnigent-transport--reconnect-min-delay
    (min omnigent-transport--reconnect-max-delay
         (* omnigent-transport--reconnect-min-delay
            (expt 2 (1- failures))))))

(defun omnigent-transport--stream-state (stream state)
  "Notify STREAM's owner of connection STATE."
  (when (omnigent-stream-state-callback stream)
    (funcall (omnigent-stream-state-callback stream) state)))

(defun omnigent-transport--stream-watchdog (stream attempt)
  "Reconnect STREAM's ATTEMPT after silence or a long scheduling gap."
  (when (and (not (omnigent-stream-stopped stream))
             (= attempt (omnigent-stream-attempt stream)))
    (let* ((now (float-time))
           (gap (- now (omnigent-stream-last-check stream)))
           (idle (- now (omnigent-stream-last-activity stream))))
      (setf (omnigent-stream-last-check stream) now)
      (when (or (> gap (* 3 omnigent-transport--watchdog-interval))
                (> idle
                   (if (omnigent-stream-ready stream)
                       omnigent-transport-inactivity-timeout
                     omnigent-transport-connect-timeout)))
        (omnigent-transport--notify-error
         stream "Session stream disconnected or inactive")
        (when (process-live-p (omnigent-stream-process stream))
          (delete-process (omnigent-stream-process stream)))))))

(defun omnigent-transport--stream-sentinel (process _event)
  "Handle PROCESS exit, report errors, and schedule reconnection.
Ignore _EVENT."
  (when (memq (process-status process) '(exit signal))
    (let* ((stream (process-get process 'omnigent-stream))
           (stderr (process-get process 'omnigent-stderr))
           (unauthorized
            (and (= (process-exit-status process) 22)
                 (equal
                  (process-get
                   process 'omnigent-pending)
                  "omnigent-http-status:401")))
           (normal-close
            (or (process-get process 'omnigent-done)
                (zerop (process-exit-status process))
                (and stream (omnigent-stream-ready stream)))))
      (when (buffer-live-p stderr)
        (unless (or normal-close
                    unauthorized
                    (and stream (omnigent-stream-stopped stream)))
          (omnigent-transport--notify-error
           stream
           (with-current-buffer stderr
             (string-trim (buffer-string)))))
        (kill-buffer stderr))
      (when (and stream (eq process (omnigent-stream-process stream)))
        (when (timerp (omnigent-stream-watchdog stream))
          (cancel-timer (omnigent-stream-watchdog stream)))
        (omnigent-transport--cancel-snapshot stream)
        (setf
         (omnigent-stream-process stream) nil
         (omnigent-stream-ready stream) nil
         (omnigent-stream-watchdog stream) nil)
        (omnigent-transport--stream-state stream 'disconnected)
        (cond
         ((and unauthorized (not (omnigent-stream-stopped stream)))
          (let ((attempt (omnigent-stream-attempt stream)))
            (omnigent-transport--recover-auth
             (process-get process 'omnigent-headers)
             (process-get process 'omnigent-auth-retry)
             (lambda (token)
               (when (and (not (omnigent-stream-stopped stream))
                          (= attempt
                             (omnigent-stream-attempt stream)))
                 (if token
                     (omnigent-transport--stream-connect stream t)
                   (omnigent-transport--notify-error
                    stream
                    "Omnigent SSE authentication failed (401)")))))))
         ((omnigent-transport--stream-retry-p stream)
          (let ((failures
                 (if normal-close
                     0
                   (1+ (omnigent-stream-failures stream)))))
            (setf
             (omnigent-stream-failures stream) failures
             (omnigent-stream-timer stream)
             (run-at-time (omnigent-transport--reconnect-delay
                           failures)
                          nil #'omnigent-transport--stream-connect
                          stream)))))))))

(defun omnigent-transport--stream-retry-p (stream)
  "Return non-nil when STREAM should reconnect automatically."
  (and (not (omnigent-stream-stopped stream))
       (or (not (omnigent-stream-retry-predicate stream))
           (funcall (omnigent-stream-retry-predicate stream)))))

(defun omnigent-transport--stream-connect
    (stream &optional auth-retry)
  "Start STREAM's curl process and load a snapshot, or schedule a retry.
AUTH-RETRY means this connection follows password login."
  (unless (or (omnigent-stream-stopped stream)
              (process-live-p (omnigent-stream-process stream)))
    (when (timerp (omnigent-stream-timer stream))
      (cancel-timer (omnigent-stream-timer stream)))
    (setf (omnigent-stream-timer stream) nil)
    (when (timerp (omnigent-stream-watchdog stream))
      (cancel-timer (omnigent-stream-watchdog stream)))
    (omnigent-transport--cancel-snapshot stream)
    (omnigent-transport--stream-state stream 'connecting)
    (let* ((stderr (generate-new-buffer " *omnigent-curl-stderr*"))
           (attempt (1+ (omnigent-stream-attempt stream)))
           headers
           process)
      (setf (omnigent-stream-attempt stream) attempt)
      (condition-case err
          (setq
           headers
           (omnigent-transport--request-headers
            (omnigent-stream-session-id stream))
           process
           (make-process
            :name
            (format "omnigent-%s" (omnigent-stream-session-id stream))
            :buffer nil
            :stderr stderr
            :command
            (omnigent-transport--stream-command
             (omnigent-stream-session-id stream) headers)
            :connection-type 'pipe
            :coding 'utf-8-unix
            :noquery t
            :filter #'omnigent-transport--stream-filter
            :sentinel #'omnigent-transport--stream-sentinel))
        (error
         (when (buffer-live-p stderr)
           (kill-buffer stderr))
         (omnigent-transport--notify-error
          stream (error-message-string err))
         (omnigent-transport--stream-state stream 'disconnected)
         (when (omnigent-transport--stream-retry-p stream)
           (cl-incf (omnigent-stream-failures stream))
           (setf (omnigent-stream-timer stream)
                 (run-at-time (omnigent-transport--reconnect-delay
                               (omnigent-stream-failures stream))
                              nil #'omnigent-transport--stream-connect
                              stream)))))
      (when process
        (process-put process 'omnigent-stream stream)
        (process-put process 'omnigent-stderr stderr)
        (process-put process 'omnigent-headers headers)
        (process-put process 'omnigent-auth-retry auth-retry)
        (setf
         (omnigent-stream-process stream) process
         (omnigent-stream-ready stream) nil
         (omnigent-stream-last-check stream) (float-time)
         (omnigent-stream-last-activity stream) (float-time)
         (omnigent-stream-watchdog stream)
         (run-at-time omnigent-transport--watchdog-interval
                      omnigent-transport--watchdog-interval
                      #'omnigent-transport--stream-watchdog
                      stream
                      attempt))
        (omnigent-transport--stream-load-snapshot stream attempt)))))

(defun omnigent-transport-start-session-stream
    (session-id
     on-event
     on-snapshot
     &optional
     on-error
     on-connect
     on-state
     skip-history
     retry-predicate)
  "Start the SSE stream for SESSION-ID.

ON-EVENT receives (EVENT-NAME DATA).  ON-SNAPSHOT receives (STATUS BODY)
after each stream connection starts.  ON-ERROR, when non-nil, receives an
error string.  ON-CONNECT runs before each snapshot request.
ON-STATE receives `connecting', `connected', or `disconnected'.  Connected
means live traffic arrived, not that the snapshot/event handoff is gap-free.
When SKIP-HISTORY is non-nil, load metadata without fetching history.
When RETRY-PREDICATE is supplied, retry only when it returns non-nil.
Return a stream handle for `omnigent-transport-stop-session-stream'."
  (unless (executable-find "curl")
    (user-error "Omnigent session streams require curl"))
  (let ((stream
         (omnigent-transport--make-stream
          :session-id session-id
          :event-callback on-event
          :snapshot-callback on-snapshot
          :error-callback on-error
          :connect-callback on-connect
          :state-callback on-state
          :retry-predicate retry-predicate
          :skip-history skip-history
          :stopped nil
          :failures 0
          :attempt 0)))
    (push stream omnigent-transport--streams)
    (omnigent-transport--stream-connect stream)
    stream))

(defun omnigent-transport-refresh-session-stream (stream)
  "Reload STREAM's snapshot without restarting its live SSE subscription.
Coalesce requests while a snapshot is active.  Reconnection invalidates
this read through the stream attempt number."
  (unless (omnigent-stream-stopped stream)
    (omnigent-transport--stream-load-snapshot
     stream (omnigent-stream-attempt stream))))

(defun omnigent-transport-stop-session-stream (stream)
  "Stop STREAM and prevent automatic reconnection."
  (setf (omnigent-stream-stopped stream) t)
  (omnigent-transport--cancel-snapshot stream)
  (when (timerp (omnigent-stream-watchdog stream))
    (cancel-timer (omnigent-stream-watchdog stream)))
  (setf (omnigent-stream-watchdog stream) nil)
  (setq omnigent-transport--streams
        (delq stream omnigent-transport--streams))
  (when (timerp (omnigent-stream-timer stream))
    (cancel-timer (omnigent-stream-timer stream)))
  (when (process-live-p (omnigent-stream-process stream))
    (delete-process (omnigent-stream-process stream))))

(defun omnigent-transport--updates-url ()
  "Return the WebSocket URL for session updates on the current server."
  (unless (string-match-p "\\`https?://" omnigent-server-url)
    (user-error
     "Omnigent WebSocket URL must start with http:// or https://"))
  (concat
   (if (string-prefix-p "https://" omnigent-server-url)
       "wss"
     "ws")
   (substring (string-remove-suffix "/" omnigent-server-url)
              (if (string-prefix-p "https://" omnigent-server-url)
                  5
                4))
   "/v1/sessions/updates"))

(defun omnigent-transport--updates-current-p (updates attempt)
  "Return non-nil if ATTEMPT is current and UPDATES has not stopped."
  (and (not (omnigent-session-updates-stopped updates))
       (= attempt (omnigent-session-updates-attempt updates))))

(defun omnigent-transport--updates-notify-error (updates error)
  "Send ERROR to UPDATES' error callback, ignoring callback errors."
  (when (omnigent-session-updates-error-callback updates)
    (condition-case nil
        (funcall (omnigent-session-updates-error-callback updates)
                 error)
      (error
       nil))))

(defun omnigent-transport--updates-send-watch
    (updates websocket attempt)
  "Send UPDATES' watch set on WEBSOCKET for the current ATTEMPT."
  (when (and (omnigent-transport--updates-current-p updates attempt)
             (websocket-openp websocket))
    (condition-case err
        (websocket-send-text
         websocket
         (json-encode
          `(("type" . "watch")
            ("session_ids" .
             ,(vconcat
               (omnigent-session-updates-session-ids updates))))))
      (error
       (setf (omnigent-session-updates-failed updates) t)
       (omnigent-transport--updates-notify-error
        updates (error-message-string err))
       (ignore-errors
         (websocket-close websocket))))))

(defun omnigent-transport--updates-schedule-reconnect (updates delay)
  "Schedule UPDATES to reconnect after DELAY seconds if not already scheduled."
  (unless (or (omnigent-session-updates-stopped updates)
              (timerp (omnigent-session-updates-timer updates)))
    (setf (omnigent-session-updates-timer updates)
          (run-at-time delay nil #'omnigent-transport--updates-connect
                       updates))))

(defun omnigent-transport--updates-watchdog (updates attempt)
  "Reconnect UPDATES' ATTEMPT after inactivity or a long scheduling gap."
  (when (omnigent-transport--updates-current-p updates attempt)
    (let* ((now (float-time))
           (gap (- now (omnigent-session-updates-last-check updates)))
           (idle
            (- now (omnigent-session-updates-last-activity updates))))
      (setf (omnigent-session-updates-last-check updates) now)
      (when (or (> gap (* 3 omnigent-transport--watchdog-interval))
                (> idle
                   (if (omnigent-session-updates-connected updates)
                       omnigent-transport-inactivity-timeout
                     omnigent-transport-connect-timeout)))
        (setf (omnigent-session-updates-lost updates) t)
        (omnigent-transport--updates-notify-error
         updates "Session updates disconnected or inactive")
        (let ((websocket
               (omnigent-session-updates-websocket updates)))
          (omnigent-transport--updates-closed
           updates attempt websocket)
          (when websocket
            (ignore-errors
              (websocket-close websocket))))))))

(defun omnigent-transport--updates-opened (updates websocket attempt)
  "Record an open WEBSOCKET for UPDATES and ATTEMPT, then send the watch set."
  (when (omnigent-transport--updates-current-p updates attempt)
    (setf
     (omnigent-session-updates-websocket updates) websocket
     (omnigent-session-updates-connected updates) t
     (omnigent-session-updates-failed updates) nil
     (omnigent-session-updates-failures updates) 0
     (omnigent-session-updates-last-activity updates) (float-time))
    ;; After a detected network loss or sleep, pooled and pending REST
    ;; connections can be dead.  Close them before the open callback
    ;; sends requests.
    (when (omnigent-session-updates-lost updates)
      (setf (omnigent-session-updates-lost updates) nil)
      (omnigent-transport--discard-connections)
      (omnigent-transport--fail-requests))
    (omnigent-transport--updates-send-watch updates websocket attempt)
    (when (omnigent-session-updates-open-callback updates)
      (funcall (omnigent-session-updates-open-callback updates)))))

(defun omnigent-transport--updates-message
    (updates websocket attempt frame)
  "Parse FRAME from WEBSOCKET and deliver it for UPDATES' current ATTEMPT."
  (when (omnigent-transport--updates-current-p updates attempt)
    (setf (omnigent-session-updates-last-activity updates)
          (float-time))
    (let ((data
           (condition-case err
               (json-parse-string (websocket-frame-text frame)
                                  :object-type 'alist
                                  :array-type 'array
                                  :null-object nil
                                  :false-object
                                  :json-false)
             (error
              (omnigent-transport--updates-notify-error
               updates
               (format "Invalid WebSocket JSON: %s"
                       (error-message-string err)))
              :invalid))))
      (unless (eq data :invalid)
        (funcall (omnigent-session-updates-frame-callback updates)
                 data)))))

(defun omnigent-transport--updates-error
    (updates attempt _websocket type err)
  "Report WebSocket error TYPE and ERR for UPDATES' current ATTEMPT.
Ignore _WEBSOCKET."
  (when (omnigent-transport--updates-current-p updates attempt)
    (setf (omnigent-session-updates-failed updates) t)
    (omnigent-transport--updates-notify-error
     updates
     (format "WebSocket %s: %s" type (error-message-string err)))))

(defun omnigent-transport--updates-closed (updates attempt _websocket)
  "Schedule reconnection after UPDATES' current ATTEMPT closes.
Ignore _WEBSOCKET."
  (when (omnigent-transport--updates-current-p updates attempt)
    (when (timerp (omnigent-session-updates-watchdog updates))
      (cancel-timer (omnigent-session-updates-watchdog updates)))
    (setf
     (omnigent-session-updates-watchdog updates) nil
     (omnigent-session-updates-websocket updates) nil)
    (cl-incf (omnigent-session-updates-attempt updates))
    (let ((failed
           (or (omnigent-session-updates-failed updates)
               (not (omnigent-session-updates-connected updates)))))
      (when failed
        (setf (omnigent-session-updates-lost updates) t))
      (setf
       (omnigent-session-updates-failures updates)
       (if failed
           (1+ (omnigent-session-updates-failures updates))
         0)
       (omnigent-session-updates-connected updates) nil
       (omnigent-session-updates-failed updates) nil)
      (omnigent-transport--updates-schedule-reconnect
       updates
       (omnigent-transport--reconnect-delay
        (omnigent-session-updates-failures updates))))))

(defun omnigent-transport--updates-unauthorized
    (updates attempt headers auth-retry)
  "Recover UPDATES after a 401 rejected HEADERS for ATTEMPT.
AUTH-RETRY means this connection follows password login."
  ;; websocket.el 1.16 calls on-close before on-error on a failed handshake.
  (let ((closed-attempt (1+ attempt)))
    (when (and (omnigent-transport--updates-current-p
                updates closed-attempt)
               (timerp (omnigent-session-updates-timer updates)))
      (cancel-timer (omnigent-session-updates-timer updates))
      (setf (omnigent-session-updates-timer updates) nil)
      (omnigent-transport--recover-auth
       headers auth-retry
       (lambda (token)
         (when (omnigent-transport--updates-current-p
                updates closed-attempt)
           (if token
               (omnigent-transport--updates-connect updates t)
             (omnigent-transport--updates-notify-error
              updates
              "Omnigent WebSocket authentication failed (401)"))))))))

(defun omnigent-transport--updates-connect
    (updates &optional auth-retry)
  "Open the WebSocket for UPDATES, or schedule a retry on failure.
AUTH-RETRY means this connection follows password login."
  (unless (or (omnigent-session-updates-stopped updates)
              (omnigent-session-updates-websocket updates))
    (when (timerp (omnigent-session-updates-timer updates))
      (cancel-timer (omnigent-session-updates-timer updates)))
    (setf (omnigent-session-updates-timer updates) nil)
    (let* ((attempt (1+ (omnigent-session-updates-attempt updates)))
           headers
           websocket)
      (setf
       (omnigent-session-updates-attempt updates) attempt
       (omnigent-session-updates-connected updates) nil
       (omnigent-session-updates-failed updates) nil
       (omnigent-session-updates-last-check updates) (float-time)
       (omnigent-session-updates-last-activity updates) (float-time)
       (omnigent-session-updates-watchdog updates)
       (run-at-time omnigent-transport--watchdog-interval
                    omnigent-transport--watchdog-interval
                    #'omnigent-transport--updates-watchdog
                    updates
                    attempt))
      (condition-case err
          (setq
           headers (omnigent-transport--request-headers)
           websocket
           (websocket-open
            (omnigent-transport--updates-url)
            :nowait t
            :custom-header-alist headers
            :on-open
            (lambda (ws)
              (omnigent-transport--updates-opened updates ws attempt))
            :on-message
            (lambda (ws frame)
              (omnigent-transport--updates-message
               updates ws attempt frame))
            :on-close
            (lambda (ws)
              (omnigent-transport--updates-closed updates attempt ws))
            :on-error
            (lambda (ws type error)
              (if (equal
                   error
                   '(websocket-received-error-http-response 401))
                  (omnigent-transport--updates-unauthorized
                   updates attempt headers auth-retry)
                (omnigent-transport--updates-error
                 updates attempt ws type error)))))
        (websocket-received-error-http-response
         (omnigent-transport--updates-closed updates attempt nil)
         (if (eql (cadr err) 401)
             (omnigent-transport--updates-unauthorized
              updates attempt headers auth-retry)
           (omnigent-transport--updates-notify-error
            updates (error-message-string err))))
        (error
         (setf (omnigent-session-updates-failed updates) t)
         (omnigent-transport--updates-notify-error
          updates (error-message-string err))
         (omnigent-transport--updates-closed updates attempt nil)))
      (when (and websocket
                 (omnigent-transport--updates-current-p
                  updates attempt))
        (setf (omnigent-session-updates-websocket updates)
              websocket)))))

(defun omnigent-transport-start-session-updates
    (on-frame &optional on-error on-open)
  "Connect to the session-updates WebSocket.

ON-FRAME receives each parsed JSON frame.  ON-ERROR, when non-nil, receives
an error string.  ON-OPEN, when non-nil, runs after each connection opens.
Return a handle for `omnigent-transport-stop-session-updates'."
  (unless (require 'websocket nil t)
    (user-error
     "Session updates require the websocket package from GNU ELPA"))
  (omnigent-transport--updates-url)
  (let ((updates
         (omnigent-transport--make-session-updates
          :frame-callback on-frame
          :error-callback on-error
          :open-callback on-open
          :session-ids nil
          :stopped nil
          :failures 0
          :attempt 0)))
    (push updates omnigent-transport--updates)
    (omnigent-transport--updates-connect updates)
    updates))

(defun omnigent-transport-set-session-updates-watch
    (updates session-ids)
  "Set UPDATES' watched SESSION-IDS and send the full set to the server.
SESSION-IDS must be a list of at most 500 strings."
  (unless (and (listp session-ids)
               (<= (length session-ids) 500)
               (cl-every #'stringp session-ids))
    (user-error
     "Session watch must be a list of at most 500 session IDs"))
  (setf (omnigent-session-updates-session-ids updates)
        (copy-sequence session-ids))
  (when (omnigent-session-updates-websocket updates)
    (omnigent-transport--updates-send-watch
     updates
     (omnigent-session-updates-websocket updates)
     (omnigent-session-updates-attempt updates))))

(defun omnigent-transport-stop-session-updates (updates)
  "Stop UPDATES and prevent automatic reconnection."
  (setf (omnigent-session-updates-stopped updates) t)
  (when (timerp (omnigent-session-updates-watchdog updates))
    (cancel-timer (omnigent-session-updates-watchdog updates)))
  (setf (omnigent-session-updates-watchdog updates) nil)
  (setq omnigent-transport--updates
        (delq updates omnigent-transport--updates))
  (when (timerp (omnigent-session-updates-timer updates))
    (cancel-timer (omnigent-session-updates-timer updates)))
  (let ((websocket (omnigent-session-updates-websocket updates)))
    (setf (omnigent-session-updates-websocket updates) nil)
    (when websocket
      (ignore-errors
        (websocket-close websocket)))))

(provide 'omnigent-transport)
;;; omnigent-transport.el ends here
