;;; omnigent-integration-fixture.el --- Isolated real-server integration test fixtures -*- lexical-binding: t; -*-

;; Copyright (C) 2026

;;; Commentary:

;; Helpers for ERT CUJ tests.  Each fixture owns its processes and files.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'seq)
(require 'url)
(require 'url-http)
(require 'json)
(require 'omnigent-transport)

(cl-defstruct
 (omnigent-integration-run
  (:constructor omnigent-integration--make-run))
 "Resources owned by one integration fixture."
 root
 server-url
 mock-url
 mock-host-id
 mock-host-process
 environment
 processes
 process-groups
 logs)

(defconst omnigent-integration--mock-relative-path
  "tests/server/integration/mock_llm_server.py"
  "Relative path to the official Omnigent local mock LLM fixture.")

(defconst omnigent-integration--model "mock-model"
  "Model name served by the official Omnigent integration fixture.")

(defconst omnigent-integration--harness-timeout 120
  "Maximum time in seconds to wait for a harness invocation.")

(defconst omnigent-integration--timeout 45
  "Default time in seconds to wait for an integration test condition.")

(defvar omnigent-integration--deadline nil
  "Deadline of the current integration test wait, or nil outside a wait.")

(defvar-local omnigent-integration-exit-status nil
  "Exit status from an integration test harness process.")

(defun omnigent-integration--isolated-environment
    (root repo &optional mock-url)
  "Build a clean process environment rooted at ROOT and using MOCK-URL.

REPO supplies the official fixture imports.  Only executable lookup, locale,
and explicitly configured test values are inherited from the parent."
  (let ((path (or (getenv "PATH") ""))
        (lang (getenv "LANG"))
        (lc-all (getenv "LC_ALL")))
    (let ((process-environment nil))
      (setenv "PATH" path)
      (when lang
        (setenv "LANG" lang))
      (when lc-all
        (setenv "LC_ALL" lc-all))
      (setenv "HOME" (expand-file-name "home" root))
      (setenv "OMNIGENT_CONFIG_HOME" (expand-file-name "config" root))
      (setenv "OMNIGENT_FEATURES"
              "workspace_api_server_access,working_copy_snapshot")
      (setenv "XDG_CONFIG_HOME" (expand-file-name "config" root))
      (setenv "XDG_DATA_HOME" (expand-file-name "data" root))
      (setenv "XDG_CACHE_HOME" (expand-file-name "cache" root))
      (setenv "XDG_STATE_HOME" (expand-file-name "state" root))
      (setenv "XDG_RUNTIME_DIR" (expand-file-name "runtime" root))
      (setenv "TMPDIR" (expand-file-name "tmp" root))
      (setenv "TMP" (expand-file-name "tmp" root))
      (setenv "TEMP" (expand-file-name "tmp" root))
      (setenv "PYTHONPATH" repo)
      (setenv "PYTHONDONTWRITEBYTECODE" "1")
      (when mock-url
        (setenv "OPENAI_API_KEY" "mock-key")
        (setenv "OPENAI_BASE_URL" (concat mock-url "/v1"))
        (setenv "ANTHROPIC_API_KEY" "mock-key")
        (setenv "ANTHROPIC_BASE_URL" mock-url))
      ;; Claude Code otherwise clones its plugin marketplace into the
      ;; fixture HOME in the background, which can outlive the host.
      (setenv "CLAUDE_CODE_DISABLE_OFFICIAL_MARKETPLACE_AUTOINSTALL"
              "1")
      (setenv "NO_COLOR" "1")
      (copy-sequence process-environment))))

(defun omnigent-integration--log-text (log)
  "Return the contents of LOG, which can be a buffer or file name."
  (if (bufferp log)
      (with-current-buffer log
        (buffer-substring-no-properties
         (max (point-min) (- (point-max) 4000)) (point-max)))
    (if (file-readable-p log)
        (with-temp-buffer
          (insert-file-contents log)
          (buffer-substring-no-properties
           (max (point-min) (- (point-max) 4000)) (point-max)))
      "no log")))

(defun omnigent-integration--free-port (python)
  "Return an available loopback port selected with PYTHON."
  (with-temp-buffer
    (unless
        (=
         0
         (call-process
          python
          nil
          t
          nil
          "-c"
          "import socket; s=socket.socket(); s.bind(('127.0.0.1', 0)); print(s.getsockname()[1]); s.close()"))
      (error "Could not select a loopback port"))
    (string-to-number (string-trim (buffer-string)))))

(defun omnigent-integration--with-port-lock (function)
  "Call FUNCTION while holding a cross-process fixture port lock."
  (let ((lock-directory
         (expand-file-name "omnigent-integration-port-lock"
                           temporary-file-directory))
        (deadline (+ (float-time) 30))
        locked)
    (unwind-protect
        (progn
          (while (not locked)
            (condition-case nil
                (progn
                  (make-directory lock-directory)
                  (setq locked t))
              (file-already-exists
               (when (>= (float-time) deadline)
                 (error "Timed out waiting for fixture port lock"))
               (sleep-for 0.05))))
          (funcall function))
      (when locked
        (delete-directory lock-directory t)))))

(defun omnigent-integration--retrieve (url timeout)
  "Retrieve URL within TIMEOUT seconds after pruning stale connections."
  (omnigent-transport--server-connections url)
  (url-retrieve-synchronously url t t timeout))

(defun omnigent-integration--wait-for-health
    (url process log &optional endpoint)
  "Wait until PROCESS serves ENDPOINT at URL, or signal with LOG contents."
  (let ((deadline (+ (float-time) omnigent-integration--timeout))
        (ready nil))
    (while (and (not ready)
                (< (float-time) deadline)
                (process-live-p process))
      (condition-case nil
          (let ((response
                 (omnigent-integration--retrieve
                  (concat url (or endpoint "/health")) 1)))
            (when response
              (with-current-buffer response
                (setq ready
                      (and (boundp 'url-http-response-status)
                           (= url-http-response-status 200)))
                (kill-buffer response))))
        (error
         nil))
      (unless ready
        (sleep-for 0.1)))
    (unless ready
      (error
       "Service did not become healthy: %s"
       (omnigent-integration--log-text log)))))

(defun omnigent-integration--server-process (server-url)
  "Return the integration server process that serves SERVER-URL, or nil.
Match the port in the process command.  If no command names the port,
return the only integration server process."
  (let* ((port
          (number-to-string
           (url-port (url-generic-parse-url server-url))))
         (servers
          (seq-filter
           (lambda (process)
             (string-prefix-p
              "omnigent-integration-server" (process-name process)))
           (process-list))))
    (or (seq-find
         (lambda (process)
           (member port (process-command process)))
         servers)
        (and (= (length servers) 1) (car servers)))))

(defun omnigent-integration--health-status (server-url)
  "Return the HTTP status of a short health check of SERVER-URL, or nil."
  (condition-case nil
      (let ((response
             (url-retrieve-synchronously (concat server-url "/health")
                                         t t 2)))
        (when response
          (unwind-protect
              (buffer-local-value 'url-http-response-status response)
            (kill-buffer response))))
    (error
     nil)))

(defun omnigent-integration--request-diagnostics
    (path started timeout pooled)
  "Describe the state after a request for PATH got no response.
STARTED is the request start time, TIMEOUT its limit in seconds, and
POOLED the list of pooled connection statuses when it started."
  (let ((process
         (omnigent-integration--server-process omnigent-server-url)))
    (format (concat
             "GET %s got no response after %.1f s (timeout %.1f s)\n"
             "Pooled connections at start: %S\n"
             "Health check: %s\n"
             "Server process: %s\n"
             "Server log tail:\n%s")
            path (- (float-time) started) timeout pooled
            (or (omnigent-integration--health-status
                 omnigent-server-url)
                "no response")
            (if process
                (process-status process)
              "not found")
            (if (and process (buffer-live-p (process-buffer process)))
                (omnigent-integration--log-text
                 (process-buffer process))
              ""))))

(defun omnigent-integration--get-json (path)
  "Read a JSON object from PATH on the test server.
When the server does not answer, report diagnostics with the failure."
  (let* ((timeout
          (if omnigent-integration--deadline
              (max 0 (- omnigent-integration--deadline (float-time)))
            omnigent-integration--timeout))
         (pooled
          (mapcar
           #'process-status
           (omnigent-transport--server-connections
            omnigent-server-url)))
         (started (float-time))
         (response
          (omnigent-integration--retrieve
           (concat omnigent-server-url path) timeout)))
    (unless response
      (message "%s"
               (omnigent-integration--request-diagnostics
                path started timeout pooled)))
    (ert-info ((format "GET %s" path)) (should response))
    (unwind-protect
        (with-current-buffer response
          (ert-info
           ((format "GET %s returns HTTP 200" path))
           (should (= url-http-response-status 200)))
          (goto-char url-http-end-of-headers)
          (json-parse-buffer :object-type 'alist :array-type 'list))
      (kill-buffer response))))

(defun omnigent-integration--wait (predicate &optional timeout)
  "Wait for PREDICATE to return a value within TIMEOUT seconds.
TIMEOUT defaults to `omnigent-integration--timeout'."
  (let ((omnigent-integration--deadline
         (+ (float-time) (or timeout omnigent-integration--timeout)))
        value)
    (while (and (< (float-time) omnigent-integration--deadline)
                (not (setq value (funcall predicate))))
      (accept-process-output nil 0.05))
    (ert-info
     ("The expected condition becomes true before the deadline")
     (should value))
    value))

(defun omnigent-integration--post-json (url data)
  "POST DATA as JSON to URL and require a successful response."
  (let* ((url-request-method "POST")
         (url-request-extra-headers
          '(("Content-Type" . "application/json")))
         (url-request-data
          (encode-coding-string (json-encode data) 'utf-8))
         (buffer
          (omnigent-integration--retrieve
           url omnigent-integration--timeout)))
    (unless buffer
      (error "No response from %s" url))
    (with-current-buffer buffer
      (unwind-protect
          (unless (and (boundp 'url-http-response-status)
                       (<= 200 url-http-response-status)
                       (< url-http-response-status 300))
            (error "POST %s failed: %s" url url-http-response-status))
        (kill-buffer buffer)))))

(defun omnigent-integration--start-owned-process (name command buffer)
  "Start COMMAND in its own Emacs process group and return the process.

NAME names the Emacs process.  BUFFER receives standard output and error.
The process group keeps ownership of children if COMMAND exits first."
  (make-process
   :name name
   :command command
   :buffer buffer
   :stderr buffer
   :noquery t
   :connection-type 'pipe))

(defun omnigent-integration--start-host (run)
  "Start the execution host for RUN and return its online host ID."
  (let ((process-environment
         (omnigent-integration-run-environment run))
        (default-directory (omnigent-integration-run-root run))
        (server (omnigent-integration-run-server-url run))
        (log (generate-new-buffer " *omnigent-integration-host*")))
    (push log (omnigent-integration-run-logs run))
    (omnigent-integration--register-process
     run
     (omnigent-integration--start-owned-process
      "omnigent-integration-host"
      (list
       (executable-find "omnigent")
       "host"
       "--server"
       server
       "--no-open"
       "--non-interactive")
      log))
    (let ((omnigent-server-url server))
      (ert-info
       ("The mock host comes online")
       (omnigent-integration--wait
        (lambda () (omnigent-integration--online-host)))))))

(defun omnigent-integration--online-host ()
  "Return the online fixture host ID, or nil after disconnect."
  (seq-some
   (lambda (host)
     (when (equal (alist-get 'status host) "online")
       (alist-get 'host_id host)))
   (alist-get 'hosts (omnigent-integration--get-json "/v1/hosts"))))

(defun omnigent-integration--group-members (group-id)
  "Return live operating system process IDs in GROUP-ID."
  (let (members)
    (dolist (pid (list-system-processes))
      (let* ((attributes
              (ignore-errors
                (process-attributes pid)))
             (process-group (cdr (assq 'pgrp attributes))))
        (when (and attributes
                   (numberp process-group)
                   (= process-group group-id))
          (push pid members))))
    members))

(defun omnigent-integration--descendants (parents)
  "Return the process IDs descended from PARENTS."
  (let ((children (make-hash-table :test #'eql))
        descendants)
    (dolist (pid (list-system-processes))
      (when-let* ((attributes (process-attributes pid))
                  (parent (alist-get 'ppid attributes)))
        (push pid (gethash parent children))))
    (while parents
      (let ((direct (gethash (pop parents) children)))
        (setq
         descendants (append direct descendants)
         parents (append direct parents))))
    descendants))

(defun omnigent-integration--stop-process-group (group-id)
  "Terminate all processes in GROUP-ID, even when its leader has exited."
  (ignore-errors
    (signal-process (- group-id) 'SIGTERM))
  (let ((deadline (+ (float-time) 2))
        (members (omnigent-integration--group-members group-id)))
    (while (and members (< (float-time) deadline))
      (sleep-for 0.05)
      (setq members (omnigent-integration--group-members group-id)))
    (when members
      (ignore-errors
        (signal-process (- group-id) 'SIGKILL))
      (let ((kill-deadline (+ (float-time) 1)))
        (while (and (omnigent-integration--group-members group-id)
                    (< (float-time) kill-deadline))
          (sleep-for 0.05))))))

(defun omnigent-integration--stop-process (process &optional group-id)
  "Stop PROCESS and its owned GROUP-ID, even if PROCESS has exited."
  (when group-id
    (omnigent-integration--stop-process-group group-id))
  (when (and (processp process) (process-live-p process))
    (delete-process process)))

(defun omnigent-integration--register-process (run process)
  "Register PROCESS and its process group with RUN, then return PROCESS."
  (let* ((pid (process-id process))
         (attributes (process-attributes pid))
         (group-id (or (cdr (assq 'pgrp attributes)) pid)))
    (unless (= group-id pid)
      (delete-process process)
      (error "Emacs did not isolate process %s in its own group" pid))
    (push process (omnigent-integration-run-processes run))
    (push group-id (omnigent-integration-run-process-groups run)))
  process)

(defvar omnigent-integration--server-environment nil
  "Extra environment entries for the Omnigent server process.")

(defvar omnigent-integration--server-command nil
  "Function that takes the Omnigent executable, run root, and port.
Return the server command as a list of strings.  Nil uses the server CLI.")

(defun omnigent-integration-start ()
  "Start isolated official mock and real Omnigent server resources.

The caller must pass the returned run to `omnigent-integration-stop', usually in
an `unwind-protect' cleanup clause."
  (let* ((repo (getenv "OMNIGENT_REPO"))
         (repo (and repo (expand-file-name repo)))
         (mock-script
          (and repo
               (expand-file-name
                omnigent-integration--mock-relative-path
                repo)))
         (omnigent (executable-find "omnigent"))
         (python
          (expand-file-name ".tools/omnigent-mock/bin/python"
                            (locate-dominating-file
                             default-directory "Makefile"))))
    (unless repo
      (error "Set OMNIGENT_REPO to an official Omnigent checkout"))
    (unless (file-exists-p mock-script)
      (error
       "Official Omnigent mock server not found: %s" mock-script))
    (unless omnigent
      (error
       "The omnigent executable is required for integration tests"))
    (unless (file-executable-p python)
      (error
       "Run make integration-deps to install mock Python dependencies"))
    (let*
        ((root
          ;; Native runner sockets must fit the Unix socket path limit.
          (make-temp-file (if (eq system-type 'darwin)
                              "/tmp/omnigent-integration-"
                            "omnigent-integration-")
                          t))
         (home (expand-file-name "home" root))
         (config (expand-file-name "config" root))
         (data (expand-file-name "data" root))
         mock-url
         mock-log
         (environment nil)
         (completed nil)
         server-process
         server-port
         run)
      (unwind-protect
          (condition-case error-data
              (progn
                (setq run
                      (omnigent-integration--make-run
                       :root root
                       :processes nil
                       :process-groups nil
                       :logs nil))
                (setq mock-log
                      (generate-new-buffer
                       " *omnigent-integration-mock-log*"))
                (push mock-log (omnigent-integration-run-logs run))
                (setf (omnigent-integration-run-mock-url run) nil)
                (dolist (directory
                         (list
                          home
                          config
                          data
                          (expand-file-name "cache" root)
                          (expand-file-name "state" root)
                          (expand-file-name "runtime" root)
                          (expand-file-name "tmp" root)))
                  (make-directory directory t))
                (setq environment
                      (omnigent-integration--isolated-environment
                       root repo))
                (omnigent-integration--with-port-lock
                 (lambda ()
                   (let* ((mock-port
                           (omnigent-integration--free-port python))
                          (process-environment environment)
                          (default-directory repo))
                     (setq mock-url
                           (format "http://127.0.0.1:%d" mock-port))
                     (omnigent-integration--register-process
                      run
                      (omnigent-integration--start-owned-process
                       "omnigent-integration-mock"
                       (list
                        python
                        mock-script
                        (number-to-string mock-port))
                       mock-log)))
                   (setf (omnigent-integration-run-mock-url run)
                         mock-url)
                   (omnigent-integration--wait-for-health
                    mock-url
                    (car (omnigent-integration-run-processes run))
                    mock-log
                    "/v1/models")))
                (omnigent-integration--post-json
                 (concat mock-url "/mock/served_models")
                 '((models . ["mock-model"])))
                (omnigent-integration--post-json
                 (concat mock-url "/mock/configure")
                 '((key . "mock-model")
                   (responses
                    . [((text . "OMNIGENT_INTEGRATION_RESPONSE"))])))
                (setq environment
                      (omnigent-integration--isolated-environment
                       root repo
                       mock-url))
                (setf (omnigent-integration-run-environment run)
                      environment)
                (let* ((server-log
                        (generate-new-buffer
                         " *omnigent-integration-server-log*")))
                  (push
                   server-log (omnigent-integration-run-logs run))
                  (omnigent-integration--with-port-lock
                   (lambda ()
                     (setq server-port
                           (omnigent-integration--free-port python))
                     (let ((process-environment
                            (append
                             omnigent-integration--server-environment
                             environment))
                           (default-directory root))
                       (setq
                        server-process
                        (omnigent-integration--register-process
                         run
                         (omnigent-integration--start-owned-process
                          "omnigent-integration-server"
                          (if omnigent-integration--server-command
                              (funcall
                               omnigent-integration--server-command
                               omnigent root server-port)
                            (list
                             omnigent
                             "server"
                             "--host"
                             "127.0.0.1"
                             "--port"
                             (number-to-string server-port)
                             "--database-uri"
                             (concat
                              "sqlite:///"
                              (expand-file-name "server.db" root))
                             "--artifact-location"
                             (expand-file-name "artifacts" root)
                             "--no-open"))
                          server-log))))
                     (let ((server-url
                            (format "http://127.0.0.1:%d"
                                    server-port)))
                       (setf (omnigent-integration-run-server-url run)
                             server-url)
                       (omnigent-integration--wait-for-health
                        server-url server-process server-log))))
                  (setq completed t)
                  run))
            (error
             (signal (car error-data) (cdr error-data))))
        (unless completed
          (if run
              (omnigent-integration-stop run)
            (when (buffer-live-p mock-log)
              (kill-buffer mock-log))
            (when (file-directory-p root)
              (delete-directory root t))))))))

(defun omnigent-integration--process-home (pid)
  "Return the HOME value in the environment of process PID, or nil.
Read it from procfs, so return nil on systems without it."
  (let ((file (format "/proc/%d/environ" pid)))
    (when (file-readable-p file)
      (ignore-errors
        (with-temp-buffer
          (set-buffer-multibyte nil)
          (insert-file-contents-literally file)
          (seq-some
           (lambda (entry)
             (and (string-prefix-p "HOME=" entry)
                  (substring entry 5)))
           (split-string (buffer-string) "\0" t)))))))

(defun omnigent-integration--fixture-process-p (pid args root)
  "Return non-nil when process PID with ARGS belongs to the fixture at ROOT."
  (let ((directory
         (expand-file-name "home/.omnigent/codex-native/" root))
        (home (omnigent-integration--process-home pid)))
    (or
     ;; Agent CLIs and their helpers inherit the fixture HOME.  This
     ;; catches Claude Code and other runners that keep writing there.
     (and home
          (string-equal
           (directory-file-name home)
           (directory-file-name (expand-file-name "home" root))))
     ;; Systems without procfs hide HOME, but helpers such as a
     ;; detached `git clone' name a fixture path in their arguments.
     (string-search (file-name-as-directory root) args)
     ;; App servers and MCP bridges retain the session directory in their
     ;; arguments even after the runner exits and they are reparented.
     (and (string-search directory args)
          (or (and (string-search "mcp_servers.omnigent.args=" args)
                   (string-search " app-server --listen " args))
              (string-search
               "codex_native.mcp_bridge serve-mcp --bridge-dir "
               args))))))

(defvar omnigent-integration--kill-delay 10
  "Seconds a detached fixture process gets to exit after `SIGTERM'.
Cleanup sends `SIGKILL' to a process still running after this delay.")

(defvar omnigent-integration--terminated nil
  "Hash table from detached fixture PIDs to the time cleanup sent `SIGTERM'.
The value is t once cleanup has sent `SIGKILL'.")

(defun omnigent-integration--stop-detached-processes (root previous)
  "Request shutdown of detached fixture processes and return their live PIDs.
ROOT identifies this fixture.  PREVIOUS lists PIDs signaled on the last scan.
Send `SIGKILL' to a process that outlives `SIGTERM' by
`omnigent-integration--kill-delay' seconds."
  (unless omnigent-integration--terminated
    (setq omnigent-integration--terminated (make-hash-table)))
  (let (live)
    (dolist (pid (list-system-processes))
      (let* ((attributes (process-attributes pid))
             (args (alist-get 'args attributes)))
        (when (and args
                   (/= pid (emacs-pid))
                   (not (equal (alist-get 'state attributes) "Z"))
                   (omnigent-integration--fixture-process-p
                    pid args root))
          (push pid live)
          (let ((sent (gethash pid omnigent-integration--terminated)))
            (cond
             ((not (memq pid previous))
              (message "Stopping fixture process %d: %s" pid args)
              (puthash
               pid (float-time) omnigent-integration--terminated)
              (signal-process pid 'SIGTERM))
             ((and (numberp sent)
                   (> (- (float-time) sent)
                      omnigent-integration--kill-delay))
              (message "Killing fixture process %d" pid)
              (puthash pid t omnigent-integration--terminated)
              (signal-process pid 'SIGKILL)))))))
    live))

(defun omnigent-integration-stop (run)
  "Stop all processes and remove temporary resources owned by RUN."
  (let*
      ((groups (omnigent-integration-run-process-groups run))
       ;; Runners can use separate process groups and finish cleanup
       ;; after the host exits. Record their PIDs before reparenting.
       (descendants
        (when groups
          (omnigent-integration--descendants groups))))
    (dolist (group-id groups)
      (omnigent-integration--stop-process-group group-id))
    (dolist (process (omnigent-integration-run-processes run))
      (omnigent-integration--stop-process process))
    (dolist (log (omnigent-integration-run-logs run))
      (when (buffer-live-p log)
        (kill-buffer log)))
    (let ((root (omnigent-integration-run-root run))
          detached)
      (ert-info
       ("Fixture descendants and detached processes exit before cleanup")
       (condition-case nil
           (omnigent-integration--wait
            (lambda ()
              (setq descendants
                    (seq-filter
                     (lambda (pid)
                       (let ((state
                              (alist-get
                               'state (process-attributes pid))))
                         (and state (not (equal state "Z")))))
                     descendants))
              (setq detached
                    (omnigent-integration--stop-detached-processes
                     root detached))
              (not (or descendants detached))))
         (ert-test-failed
          (ert-fail
           (list
            "Fixture processes still running"
            :root root
            :descendants descendants
            :detached detached)))))
      (when (file-directory-p root)
        (delete-directory root t)))))

(defun omnigent-integration--session-row (id)
  "Return the position of the session list row for ID."
  (when-let* ((buffer (get-buffer "*omnigent-sessions*")))
    (with-current-buffer buffer
      (save-excursion
        (goto-char (point-min))
        (when-let* ((match
                     (text-property-search-forward
                      'omnigent-session-id
                      id t)))
          (prop-match-beginning match))))))

(defun omnigent-integration--open-session-row (id)
  "Open session ID through the session list command."
  (let ((position
         (ert-info
          ((format "Session %s appears in the list" id))
          (omnigent-integration--wait
           (lambda () (omnigent-integration--session-row id))))))
    (select-window (get-buffer-window "*omnigent-sessions*"))
    (goto-char position)
    (funcall #'omnigent-session-open-at-point))
  (let ((buffer (omnigent-sessions-buffer id)))
    (ert-info
     ("The selected window displays the ready conversation")
     (should (eq (window-buffer (selected-window)) buffer))
     (omnigent-integration--wait
      (lambda ()
        (with-current-buffer buffer
          (omnigent-conversation-ready-p)))))
    (ert-info
     ("The session list highlights the row of the selected conversation")
     (omnigent-integration--wait
      (lambda ()
        (memq
         'omnigent-session-current
         (omnigent-integration--session-row-faces id)))))
    buffer))

(defun omnigent-integration--session-row-faces (id)
  "Return the faces of the session list row for ID as a list."
  (when-let* ((position (omnigent-integration--session-row id)))
    (with-current-buffer "*omnigent-sessions*"
      (ensure-list (get-text-property position 'face)))))

(defun omnigent-integration--session-row-face (id)
  "Return the status face of the session list row for ID."
  (car
   (remq
    'omnigent-session-current
    (omnigent-integration--session-row-faces id))))

(defun omnigent-integration--session-row-spinner (id)
  "Return the current spinner frame on the session row for ID."
  (when-let* ((position (omnigent-integration--session-row id)))
    (with-current-buffer "*omnigent-sessions*"
      (save-excursion
        (goto-char position)
        (when-let* ((overlay
                     (seq-find
                      (lambda (overlay)
                        (overlay-get overlay 'omnigent-session-busy))
                      (overlays-in position (line-end-position)))))
          (overlay-get overlay 'display))))))

(defun omnigent-integration--start-mock-host (run)
  "Reuse the live mock host for RUN or replace it after disconnect."
  (let ((process (omnigent-integration-run-mock-host-process run)))
    (if (and process (process-live-p process))
        (omnigent-integration-run-mock-host-id run)
      (when process
        (ert-info
         ("The server marks the previous host offline before restart")
         (omnigent-integration--wait
          (lambda () (not (omnigent-integration--online-host))))))
      (let ((process-environment
             (omnigent-integration-run-environment run)))
        (with-temp-file (expand-file-name "config.yaml"
                                          (getenv
                                           "OMNIGENT_CONFIG_HOME"))
          (insert
           (format
            (concat
             "providers:\n  test-mock:\n    kind: key\n"
             "    default: [openai]\n    openai:\n"
             "      base_url: %s/v1\n      api_key: mock-key\n"
             "      wire_api: responses\n      models: {default: mock-model}\n"
             "  test-claude:\n    kind: key\n    default: [anthropic]\n"
             "    anthropic:\n      base_url: %s\n      api_key: mock-key\n"
             "      models: {default: claude-sonnet-4-20250514}\n")
            (omnigent-integration-run-mock-url run)
            (omnigent-integration-run-mock-url run))))
        (let ((id (omnigent-integration--start-host run)))
          (setf
           (omnigent-integration-run-mock-host-id run) id
           (omnigent-integration-run-mock-host-process run) (car (omnigent-integration-run-processes run)))
          id)))))

(defun omnigent-integration--bundle-session
    (run directory title model files)
  "Upload FILES from DIRECTORY and start a session on RUN with TITLE and MODEL."
  (let* ((root (omnigent-integration-run-root run))
         (default-directory (file-name-as-directory directory))
         (host (omnigent-integration--start-mock-host run))
         (metadata
          (json-encode
           `((host_id . ,host)
             (workspace . ,root)
             (model_override . ,model)
             (title . ,title)))))
    (with-temp-buffer
      (ert-info
       ("The agent bundle can be archived")
       (should
        (zerop
         (apply #'call-process
                "tar"
                nil
                t
                nil
                "-czf"
                "agent.tar.gz"
                files))))
      (let ((status
             (call-process
              "curl"
              nil
              t
              nil
              "--silent"
              "--show-error"
              "--fail-with-body"
              "--max-time"
              (number-to-string omnigent-integration--timeout)
              "--form-string"
              (concat "metadata=" metadata)
              "--form"
              "bundle=@agent.tar.gz;type=application/gzip"
              (concat omnigent-server-url "/v1/sessions"))))
        (ert-info
         ((format "Agent bundle upload for %s: %s"
                  title
                  (buffer-string)))
         (should (zerop status))))
      (goto-char (point-min))
      (let ((id
             (alist-get
              'session_id (json-parse-buffer :object-type 'alist))))
        (ert-info
         ("The uploaded agent session has an ID")
         (should (stringp id)))
        id))))

(defun omnigent-integration--mock-session
    (run title &optional agent-name workspace)
  "Create a mock session with TITLE for RUN and return its ID.
AGENT-NAME defaults to codex-native-ui.  WORKSPACE defaults to the run root."
  (let* ((process-environment
          (omnigent-integration-run-environment run))
         (default-directory (omnigent-integration-run-root run))
         (omnigent-session-default-workspace
          (or workspace default-directory))
         (omnigent-session-agent-overrides
          `((,(or agent-name "codex-native-ui")
             .
             ((model_override . "mock-model") (title . ,title)))))
         (omnigent-session-default-agent
          (alist-get
           'id
           (seq-find
            (lambda (agent)
              (equal
               (alist-get 'name agent)
               (or agent-name "codex-native-ui")))
            (alist-get
             'data (omnigent-integration--get-json "/v1/agents")))))
         created
         (omnigent-sessions-open-hook
          (list
           (lambda (session)
             (setq created (alist-get 'id session))))))
    (ert-info
     ("The server offers the requested mock agent")
     (should omnigent-session-default-agent))
    (let ((omnigent-session-default-host
           (omnigent-integration--start-mock-host run)))
      (omnigent-sessions-create)
      (ert-info
       ("The mock session opens and receives an ID")
       (omnigent-integration--wait (lambda () created))))))

(defun omnigent-integration--message-position (text)
  "Return the start of TEXT in the current conversation buffer."
  (save-excursion
    (goto-char (point-min))
    (when (search-forward text nil t)
      (match-beginning 0))))

(defun omnigent-integration-run-harness (run harness agent prompt)
  "Run HARNESS for AGENT with PROMPT against RUN's real Omnigent server.

AGENT is an agent YAML file or directory accepted by `omnigent run'.
Return the output buffer.  Its exit status is in
`omnigent-integration-exit-status'.  RUN owns the buffer and process for teardown."
  (let ((omnigent (executable-find "omnigent")))
    (unless omnigent
      (error
       "The omnigent executable is required for integration tests"))
    (let ((buffer
           (generate-new-buffer " *omnigent-integration-harness*")))
      (push buffer (omnigent-integration-run-logs run))
      (let ((process-environment
             (copy-sequence
              (omnigent-integration-run-environment run)))
            (default-directory (omnigent-integration-run-root run))
            (completed nil)
            process)
        (unwind-protect
            (progn
              (setq process
                    (omnigent-integration--register-process
                     run
                     (omnigent-integration--start-owned-process
                      "omnigent-integration-harness"
                      (list
                       omnigent
                       "run"
                       agent
                       "--server"
                       (omnigent-integration-run-server-url run)
                       "--harness"
                       harness
                       "--model"
                       omnigent-integration--model
                       "-p"
                       prompt)
                      buffer)))
              (let ((deadline
                     (+ (float-time)
                        omnigent-integration--harness-timeout)))
                (while (and (process-live-p process)
                            (< (float-time) deadline))
                  (accept-process-output process 0.1)))
              (when (process-live-p process)
                (error
                 "Harness timed out after %s seconds"
                 omnigent-integration--harness-timeout))
              (with-current-buffer buffer
                (setq-local omnigent-integration-exit-status
                            (process-exit-status process)))
              (setq completed t)
              buffer)
          (unless completed
            (when process
              (omnigent-integration--stop-process process
                                                  (process-id
                                                   process)))
            (when (buffer-live-p buffer)
              (kill-buffer buffer))))))))

(defvar omnigent-integration--shared-run nil
  "Current fixture run, `pending' before startup, or nil for a standalone test.")

(defun omnigent-integration--fixture-shard (groups index count)
  "Select shard INDEX of COUNT from fixture GROUPS, keeping files intact."
  (unless (and (<= 0 index) (< index count))
    (error "Invalid fixture shard %d of %d" index count))
  (let ((loads (make-vector count 0))
        selected)
    ;; Break ties by file name so every runner makes the same assignments.
    (dolist (group
             (seq-sort
              (lambda (a b)
                (if (= (length a) (length b))
                    (string< (car a) (car b))
                  (> (length a) (length b))))
              groups))
      (let ((target (seq-position loads (seq-min loads))))
        (cl-incf (aref loads target) (length (cdr group)))
        (when (= index target)
          (push group selected))))
    (nreverse selected)))

(defun omnigent-integration-run-fixtures (selector)
  "Run tests matching SELECTOR by file and return the unexpected result count."
  (let ((unexpected 0)
        (groups
         (seq-group-by
          #'ert-test-file-name (ert-select-tests selector t))))
    (when (or (getenv "SHARD_INDEX") (getenv "SHARD_COUNT"))
      (setq groups
            (omnigent-integration--fixture-shard
             groups
             (string-to-number (getenv "SHARD_INDEX"))
             (string-to-number (getenv "SHARD_COUNT")))))
    (dolist (group groups)
      ;; A single test can check teardown just after its with-run form.
      (let* ((tests (mapcar #'ert-test-name (cdr group)))
             (omnigent-integration--shared-run
              (and (cdr tests) 'pending)))
        (unwind-protect
            (let ((stats (ert-run-tests-batch (cons 'member tests))))
              (cl-incf unexpected
                       (ert-stats-completed-unexpected stats)))
          (when (omnigent-integration-run-p
                 omnigent-integration--shared-run)
            (omnigent-integration-stop
             omnigent-integration--shared-run)))))
    unexpected))

(defun omnigent-integration--acquire-run ()
  "Start the run under the first test's server settings or reuse it."
  (cond
   ((eq omnigent-integration--shared-run 'pending)
    (setq omnigent-integration--shared-run
          (omnigent-integration-start)))
   (omnigent-integration--shared-run)
   (t
    (omnigent-integration-start))))

(defmacro omnigent-integration-with-run (variable &rest body)
  "Evaluate BODY with VARIABLE bound to the run for this fixture.
Use the run's environment for CLI calls made by BODY."
  (declare (indent 1) (debug (symbolp body)))
  `(let ((,variable (omnigent-integration--acquire-run)))
     (unwind-protect
         ;; Resolve a checkout path starting with ~ before changing HOME.
         (let ((default-directory
                (expand-file-name default-directory))
               (process-environment
                (copy-sequence
                 (omnigent-integration-run-environment ,variable)))
               (user-emacs-directory
                (file-name-as-directory
                 (omnigent-integration-run-root ,variable))))
           ,@body)
       (unless omnigent-integration--shared-run
         (omnigent-integration-stop ,variable)))))

(cl-defmacro
 omnigent-integration-with-session ((run id title) &rest body)
 "Run BODY in a fresh conversation named TITLE.
Bind RUN to the fixture run and ID to the new session ID.  Open the
conversation from the session list and disconnect even if BODY fails."
 (declare (indent 1) (debug ((symbolp symbolp form) body)))
 `(omnigent-integration-with-run ,run
    (let ((omnigent-server-url
           (omnigent-integration-run-server-url ,run))
          (omnigent-auth-token-function nil)
          (omnigent-open-session-list-on-connect t))
      (save-window-excursion
        (unwind-protect
            (progn
              (omnigent-connect omnigent-server-url)
              (let ((,id
                     (omnigent-integration--mock-session
                      ,run ,title)))
                (with-current-buffer
                    (omnigent-integration--open-session-row ,id)
                  ,@body)))
          (omnigent-disconnect))))))

(defun omnigent-integration--pr-url (number)
  "Return the fixture URL for pull request NUMBER."
  (format "https://github.com/example/repo/pull/%s" number))

(defun omnigent-integration--diff-buffer (id target)
  "Return the live diff buffer of session ID for TARGET, or nil.
A full PR diff names its base and head commits after TARGET."
  (let ((name (format "*omnigent-diff: %s:%s" id target)))
    (seq-find
     (lambda (buffer)
       (string-match-p
        (concat
         "\\`" (regexp-quote name) "\\(?:@[^*]*\\)?\\*\\'")
        (buffer-name buffer)))
     (buffer-list))))

(defun omnigent-integration--stub-gh (run)
  "Serve fixture pull requests from a local gh executable for RUN's host."
  (let* ((root (omnigent-integration-run-root run))
         (cli (expand-file-name "gh" root))
         (process-environment
          (omnigent-integration-run-environment run)))
    (copy-file (expand-file-name "test/integration/pr-actions.py"
                                 (locate-dominating-file
                                  default-directory "Makefile"))
               (expand-file-name "pr-actions.py" root)
               t)
    (with-temp-file cli
      (insert
       "#!/bin/sh\n"
       "case \"$1 $2 $3 $4 $5\" in\n"
       "  'pr view 42 -R github.com/example/repo')\n"
       "    echo '{\"number\":42,\"url\":\"https://github.com/example/repo/pull/42\",\"title\":\"Fixture PR\",\"state\":\"OPEN\",\"isDraft\":true,\"statusCheckRollup\":[{\"name\":\"Fixture check\",\"status\":\"COMPLETED\",\"conclusion\":\"SUCCESS\"}],\"headRefOid\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\",\"baseRefOid\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}';;\n"
       "  'pr diff 42 -R github.com/example/repo')\n"
       "    printf '%s\\n' 'diff --git a/demo.txt b/demo.txt' '--- a/demo.txt' \\\n"
       "      '+++ b/demo.txt' '@@ -1 +1 @@' '-before' '+after';;\n"
       "  'api --hostname github.com repos/example/repo/pulls/42 ')\n"
       "    echo '{\"head\":{\"sha\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\"},\"base\":{\"sha\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"},\"commits\":1}';;\n"
       "  'api --hostname github.com --paginate --slurp')\n"
       "    echo '[[{\"sha\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\",\"commit\":{\"message\":\"Fixture commit\"}}]]';;\n"
       "  'api --hostname github.com -H Accept: application/vnd.github.diff')\n"
       "    test \"$6\" = 'repos/example/repo/commits/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb' || exit 1\n"
       "    printf '%s\\n' 'diff --git a/demo.txt b/demo.txt' '--- a/demo.txt' \\\n"
       "      '+++ b/demo.txt' '@@ -1 +1 @@' '-before' '+commit';;\n"
       "  *) exec python3 \"$(dirname \"$0\")/pr-actions.py\" \"$@\";;\n"
       "esac\n"))
    (set-file-modes cli #o700)
    (setenv "PATH" (concat root path-separator (getenv "PATH")))
    (setf (omnigent-integration-run-environment run)
          process-environment)))

(defun omnigent-integration--report-pull-requests (id &rest numbers)
  "Report inferred pull request NUMBERS on session ID."
  (let ((now (float-time)))
    (omnigent-integration--post-json
     (concat
      omnigent-server-url
      (omnigent-transport--session-path id "/events"))
     `((type . "external_pull_requests")
       (data
        (prs
         .
         ,(vconcat
           (mapcar
            (lambda (number)
              `((url . ,(omnigent-integration--pr-url number))
                (host . "github.com")
                (repository . "example/repo")
                (number . ,number)
                (relationship . "inferred")
                (first_seen_at . ,now)
                (last_seen_at . ,now)))
            numbers))))))))

(defun omnigent-integration--report-background-processes (id tasks)
  "Report TASKS as the running background processes of session ID.
TASKS is a list of alists with `id', `status', `description', and
`command'.  An empty list reports that no process runs.  Post the
harness event because the mock model cannot start a harness background
terminal, and the harness reports these processes outside a model turn."
  (omnigent-integration--post-json
   (concat
    omnigent-server-url
    (omnigent-transport--session-path id "/events"))
   `((type . "external_background_work")
     (data
      (running
       .
       ,(if tasks
            t
          :json-false))
      (background_task_count . ,(length tasks))
      (background_tasks . ,(vconcat tasks))))))

(defun omnigent-integration--pull-request-numbers (id)
  "Return the linked pull request numbers for session ID."
  (mapcar
   (lambda (pr) (alist-get 'number pr))
   (alist-get
    'data
    (omnigent-integration--get-json
     (omnigent-transport--session-path id "/pull-requests")))))

(defun omnigent-integration--pull-request-row (id number)
  "Return the sidebar position of pull request NUMBER on session ID."
  (let ((resource (cons id (omnigent-integration--pr-url number))))
    (save-excursion
      (goto-char (point-min))
      (when-let* ((match
                   (text-property-search-forward
                    'omnigent-session-resource
                    resource t)))
        (prop-match-beginning match)))))

(defun omnigent-integration--expand-pr-branch (id number)
  "Check that NUMBER is hidden and expand its session branch ID."
  (goto-char
   (ert-info
    ((format "Session %s has a branch for its pull requests" id))
    (omnigent-integration--wait
     (lambda ()
       (when (omnigent-session--session-branch-p id)
         (omnigent-integration--session-row id)))
     65)))
  (ert-info
   ((format "PR %s stays hidden until the branch expands" number))
   (should-not (omnigent-integration--pull-request-row id number)))
  (omnigent-session-toggle-tree))

(cl-defmacro
 omnigent-integration-with-pr
 ((id number) &rest body)
 "Run BODY with a fresh session ID linked to fixture PR NUMBER."
 (declare (indent 1) (debug ((symbolp form) body)))
 `(omnigent-integration-with-run run
    (let* ((omnigent-server-url
            (omnigent-integration-run-server-url run))
           (omnigent-auth-token-function nil)
           (omnigent-open-session-list-on-connect t)
           (root (omnigent-integration-run-root run))
           (workspace
            (make-temp-file (expand-file-name "pr-workspace-" root)
                            t))
           (state (expand-file-name (format "pr-%s" ,number) root)))
      (save-window-excursion
        (unwind-protect
            (progn
              (omnigent-integration--stub-gh run)
              (omnigent-connect omnigent-server-url)
              (let ((,id
                     (omnigent-integration--mock-session
                      run (format "PR %s" ,number)
                      nil workspace)))
                (omnigent-integration--open-session-row ,id)
                (omnigent-integration-row-action
                 ,id "Link PR"
                 (list
                  (cons
                   "\\`PR URL or branch: "
                   (omnigent-integration--pr-url ,number))))
                (ert-info
                 ((format "The session links to PR %s" ,number))
                 (omnigent-integration--wait
                  (lambda ()
                    (equal
                     (omnigent-integration--pull-request-numbers ,id)
                     (list ,number)))))
                ,@body))
          (omnigent-disconnect)
          (when (file-exists-p state)
            (delete-file state)))))))

(provide 'omnigent-integration-fixture)

;;; omnigent-integration-fixture.el ends here
