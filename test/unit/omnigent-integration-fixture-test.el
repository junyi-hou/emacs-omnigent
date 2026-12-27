;;; omnigent-integration-fixture-test.el --- Unit tests for integration test fixtures -*- lexical-binding: t; -*-

;;; Commentary:

;; Check that integration test fixtures isolate each run and clean up its resources.

;;; Code:

(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)

(ert-deftest omnigent-integration-fixture-shards ()
  "Assign every file once, independent of discovery order."
  (let ((groups '(("d" g) ("b" d e) ("a" a b c) ("c" f))))
    (should
     (equal
      (omnigent-integration--fixture-shard groups 0 3)
      '(("a" a b c))))
    (should
     (equal
      (omnigent-integration--fixture-shard
       (reverse groups) 1 3)
      '(("b" d e))))
    (should
     (equal
      (omnigent-integration--fixture-shard groups 2 3)
      '(("c" f) ("d" g))))
    (should-error (omnigent-integration--fixture-shard groups 3 3))))

(ert-deftest omnigent-integration-request-diagnostics ()
  "Describe the server process, health, pool, and log after a lost request."
  (let* ((log (generate-new-buffer " *server-log-test*"))
         (process
          (make-process
           :name "omnigent-integration-server-test"
           :command
           '("sh" "-c" "sleep 30" "sh" "--port" "43210")
           :buffer log
           :noquery t))
         (omnigent-server-url "http://127.0.0.1:43210"))
    (unwind-protect
        (progn
          (with-current-buffer log
            (insert "GET /v1/agents 200 45012ms\n"))
          (cl-letf (((symbol-function
                      'omnigent-integration--health-status)
                     (lambda (url)
                       (should (equal url omnigent-server-url))
                       200)))
            (let ((text
                   (omnigent-integration--request-diagnostics
                    "/v1/agents" (- (float-time) 45) 45 '(open))))
              (should
               (string-match-p
                "\\`GET /v1/agents got no response after 4[5-9]\\.[0-9] s (timeout 45\\.0 s)"
                text))
              (should
               (string-search
                "Pooled connections at start: (open)" text))
              (should (string-search "Health check: 200" text))
              (should (string-search "Server process: run" text))
              (should
               (string-search "GET /v1/agents 200 45012ms" text)))))
      (delete-process process)
      (kill-buffer log))))

(ert-deftest omnigent-integration-mock-host-per-run ()
  "Reuse the mock host only within its own fixture run."
  (let* ((directory (make-temp-file "mock-host-" t))
         (first
          (omnigent-integration--make-run
           :environment
           (list (concat "OMNIGENT_CONFIG_HOME=" directory))
           :mock-url "http://mock"))
         (second (copy-omnigent-integration-run first))
         (starts 0))
    (unwind-protect
        (cl-letf (((symbol-function 'omnigent-integration--start-host)
                   (lambda (run)
                     (push (make-pipe-process
                            :name "test-host"
                            :noquery t)
                           (omnigent-integration-run-processes run))
                     (number-to-string (cl-incf starts))))
                  ((symbol-function
                    'omnigent-integration--online-host)
                   #'ignore))
          (should
           (equal (omnigent-integration--start-mock-host first) "1"))
          (should
           (equal (omnigent-integration--start-mock-host first) "1"))
          (delete-process
           (omnigent-integration-run-mock-host-process first))
          (should
           (equal (omnigent-integration--start-mock-host first) "2"))
          (should
           (equal
            (omnigent-integration--start-mock-host second) "3")))
      (dolist (run (list first second))
        (mapc
         #'delete-process (omnigent-integration-run-processes run)))
      (delete-directory directory t))))

(ert-deftest omnigent-integration-runs-selected-tests-by-file ()
  "Share one run within a file and release it before the next file."
  (let ((first (make-symbol "first"))
        (second (make-symbol "second"))
        (other (make-symbol "other"))
        active
        sessions
        stopped)
    (dolist (name (list first second other))
      (let ((test-name name))
        (ert-set-test
         name
         (make-ert-test
          :name name
          :file-name
          (if (eq name other)
              "other.el"
            "shared.el")
          :body
          (lambda ()
            (omnigent-integration-with-run
             run
             (should (eq run active))
             (should-not (getenv "TEST_SESSION"))
             (push (cons test-name run) sessions)
             (setenv "TEST_SESSION" "changed")))))))
    (cl-letf (((symbol-function 'omnigent-integration-start)
               (lambda ()
                 (should-not active)
                 (setq active
                       (omnigent-integration--make-run
                        :root "/fixture"))))
              ((symbol-function 'omnigent-integration-stop)
               (lambda (run)
                 (should (eq active run))
                 (push run stopped)
                 (setq active nil))))
      (should
       (zerop
        (omnigent-integration-run-fixtures
         (list 'member first other second))))
      (should-not active)
      (should (= (length stopped) 2))
      (should (= (length sessions) 3))
      (should
       (eq (alist-get first sessions) (alist-get second sessions)))
      (should-not
       (eq (alist-get first sessions) (alist-get other sessions))))))

(ert-deftest omnigent-integration-fresh-sessions-share-only-the-run ()
  "Open a fresh conversation per test in either order on one server."
  (let* ((run
          (omnigent-integration--make-run
           :root "/fixture"
           :server-url "http://localhost"))
         (omnigent-integration--shared-run run)
         (next-id 0)
         active
         buffers)
    (unwind-protect
        (cl-letf (((symbol-function 'omnigent-connect)
                   (lambda (url)
                     (should-not active)
                     (should
                      (equal
                       url (omnigent-integration-run-server-url run)))
                     (should omnigent-open-session-list-on-connect)
                     (should-not omnigent-auth-token-function)
                     (setq active t)))
                  ((symbol-function
                    'omnigent-integration--mock-session)
                   (lambda (current title)
                     (should active)
                     (should (eq current run))
                     (push (generate-new-buffer title) buffers)
                     (cl-incf next-id)))
                  ((symbol-function
                    'omnigent-integration--open-session-row)
                   (lambda (session)
                     (should (equal session next-id))
                     (car buffers)))
                  ((symbol-function 'omnigent-disconnect)
                   (lambda () (setq active nil))))
          (dolist (title '("First" "Second" "Second" "First"))
            (omnigent-integration-with-session
             (current id title)
             (should (eq current run))
             (should (= id (length buffers)))
             (should (eq (current-buffer) (car buffers)))
             (should (zerop (buffer-size)))
             (insert title))
            (should-not active))
          (should (= next-id 4)))
      (mapc #'kill-buffer buffers))))

(ert-deftest omnigent-integration-fresh-session-cleans-up-after-error
    ()
  "Disconnect before stopping a standalone fixture when a test fails."
  (let ((omnigent-integration--shared-run nil)
        (run
         (omnigent-integration--make-run
          :root "/fixture"
          :server-url "http://localhost"))
        events)
    (cl-letf (((symbol-function 'omnigent-integration-start)
               (lambda () run))
              ((symbol-function 'omnigent-connect) #'ignore)
              ((symbol-function 'omnigent-integration--mock-session)
               (lambda (_run _title) "session"))
              ((symbol-function
                'omnigent-integration--open-session-row)
               (lambda (_id) (current-buffer)))
              ((symbol-function 'omnigent-disconnect)
               (lambda () (push 'disconnect events)))
              ((symbol-function 'omnigent-integration-stop)
               (lambda (current) (push current events))))
      (should-error
       (omnigent-integration-with-session
        (current id "Standalone")
        (push id events)
        (error "Abort the session")))
      (should (equal events (list run 'disconnect "session"))))))

(ert-deftest omnigent-integration-stops-shared-run-on-error ()
  "Release the shared run even if ERT exits the group early."
  (let ((run (omnigent-integration--make-run :root "/fixture"))
        stopped)
    (cl-letf (((symbol-function 'omnigent-integration-start)
               (lambda () run))
              ((symbol-function 'omnigent-integration-stop)
               (lambda (value) (push value stopped)))
              ((symbol-function 'ert-run-tests-batch)
               (lambda (_selector)
                 (omnigent-integration-with-run
                  current (error "Abort fixture")))))
      (should-error
       (omnigent-integration-run-fixtures
        '(member
          omnigent-integration-runs-selected-tests-by-file
          omnigent-integration-stops-shared-run-on-error)))
      (should (equal stopped (list run))))))

(ert-deftest omnigent-integration-disconnect-preserves-caller-hosts ()
  "Keep the caller's remote daemons out of integration test cleanup."
  (let* ((root "/fixture")
         (environment
          (omnigent-integration--isolated-environment
           root "/official/repo"))
         (process-environment
          (cons "OMNIGENT_DATA_DIR=/caller/data" process-environment))
         commands)
    (cl-letf
        (((symbol-function 'omnigent-integration-start)
          (lambda ()
            (omnigent-integration--make-run
             :root root
             :environment environment)))
         ((symbol-function 'omnigent-integration-stop) #'ignore)
         ((symbol-function 'omnigent-sessions-reset) #'ignore)
         ((symbol-function 'omnigent-transport-reset) #'ignore)
         ((symbol-function 'omnigent--reset) #'ignore)
         ((symbol-function 'executable-find) #'identity)
         ((symbol-function 'call-process)
          (lambda (_program _infile _destination _display &rest args)
            (push args commands)
            (when (equal args '("host" "status" "--all" "--json"))
              (insert
               (if (equal (getenv "OMNIGENT_DATA_DIR") "/caller/data")
                   "{\"daemons\":[{\"mode\":\"server\",\"target\":\"https://remote.example\"}]}"
                 "{\"daemons\":[]}")))
            0)))
      (omnigent-integration-with-run
       run
       (unwind-protect
           nil
         (omnigent-disconnect))))
    (should (equal commands '(("host" "status" "--all" "--json"))))
    (should (equal (getenv "OMNIGENT_DATA_DIR") "/caller/data"))))

(ert-deftest omnigent-integration-json-read-uses-wait-deadline ()
  "Give a JSON request the time left in its enclosing wait."
  (let (request-timeout)
    (cl-letf (((symbol-function 'float-time) (lambda () 100.0))
              ((symbol-function 'url-retrieve-synchronously)
               (lambda (_url _silent _inhibit-cookies timeout)
                 (setq request-timeout timeout)
                 (let ((buffer
                        (generate-new-buffer " *test response*")))
                   (with-current-buffer buffer
                     (setq-local url-http-response-status 200)
                     (setq-local url-http-end-of-headers (point-min))
                     (insert "{\"ready\":true}"))
                   buffer))))
      (should
       (equal
        (omnigent-integration--wait
         (lambda () (omnigent-integration--get-json "/ready")) 12)
        '((ready . t))))
      (should (= request-timeout 12)))))

(ert-deftest omnigent-integration-environment-is-isolated ()
  "Build a process environment without caller secrets or proxy settings."
  (let* ((root (make-temp-file "omnigent-integration-env-test-" t))
         (process-environment
          (append
           '("OPENAI_API_KEY=user-secret"
             "ANTHROPIC_BASE_URL=https://outside.invalid"
             "HTTPS_PROXY=http://proxy.invalid")
           process-environment))
         (environment
          (omnigent-integration--isolated-environment
           root "/official/repo" "http://127.0.0.1:12345")))
    (unwind-protect
        (let ((process-environment environment))
          (should
           (equal (getenv "HOME") (expand-file-name "home" root)))
          (should (equal (getenv "OPENAI_API_KEY") "mock-key"))
          (should
           (equal
            (getenv "OPENAI_BASE_URL") "http://127.0.0.1:12345/v1"))
          (should
           (equal
            (getenv "ANTHROPIC_BASE_URL") "http://127.0.0.1:12345"))
          (should-not (getenv "HTTPS_PROXY"))
          (should
           (equal
            (getenv
             "CLAUDE_CODE_DISABLE_OFFICIAL_MARKETPLACE_AUTOINSTALL")
            "1"))
          (should-not
           (equal (getenv "OPENAI_API_KEY") "user-secret")))
      (delete-directory root t))))

(ert-deftest omnigent-integration-stop-cleans-run-resources ()
  "Stop fixture processes and delete its directory and log buffers."
  (let* ((root (make-temp-file "omnigent-integration-stop-test-" t))
         (log
          (generate-new-buffer
           " *omnigent-integration-stop-test-log*"))
         (process
          (start-process "omnigent-integration-stop-test" nil "sleep"
                         "30"))
         (run
          (omnigent-integration--make-run
           :root root
           :processes (list process)
           :logs (list log))))
    (omnigent-integration-stop run)
    (should-not (process-live-p process))
    (should-not (file-exists-p root))
    (should-not (buffer-live-p log))))

(ert-deftest omnigent-integration-stop-waits-for-detached-codex ()
  "Keep the fixture directory until its app server and late bridge exit."
  (let*
      ((root (make-temp-file "omnigent-integration-stop-test-" t))
       (run (omnigent-integration--make-run :root root))
       (bridge
        (expand-file-name "home/.omnigent/codex-native/session" root))
       (server
        "codex -c mcp_servers.omnigent.args=%s app-server --listen ws://localhost")
       (commands
        `((101 . ,(format server bridge))
          (102 .
               ,(format server
                        "/other/home/.omnigent/codex-native/session"))
          (103
           .
           ,(concat
             "python -m omnigent.harnesses.codex_native.mcp_bridge serve-mcp --bridge-dir "
             bridge))
          (104 . ,(format server bridge))
          (105 . "ls /other/home/.omnigent/codex-native/session")))
       (scans 0)
       signals)
    (unwind-protect
        (cl-letf (((symbol-function 'list-system-processes)
                   (lambda ()
                     (should (file-directory-p root))
                     (cl-incf scans)
                     (pcase scans
                       (1 '(101 102 105))
                       (2 '(101 102 103))
                       (_ '(102 104)))))
                  ((symbol-function 'signal-process)
                   (lambda (pid signal)
                     (push (list pid signal) signals)))
                  ((symbol-function
                    'omnigent-integration--process-home)
                   #'ignore)
                  ((symbol-function 'process-attributes)
                   (lambda (pid)
                     `((state
                        .
                        ,(if (= pid 104)
                             "Z"
                           "S"))
                       (args . ,(alist-get pid commands))))))
          (omnigent-integration-stop run)
          (should (= scans 3))
          (should
           (equal (nreverse signals) '((101 SIGTERM) (103 SIGTERM))))
          (should-not (file-exists-p root)))
      (when (file-directory-p root)
        (delete-directory root t)))))

(ert-deftest
    omnigent-integration-stop-waits-for-fixture-home-processes
    ()
  "Stop detached processes that run with the fixture HOME before cleanup."
  (let* ((root (make-temp-file "omnigent-integration-stop-test-" t))
         (run (omnigent-integration--make-run :root root))
         (home (expand-file-name "home" root))
         (homes `((201 . ,home) (202 . "/home/other") (203 . ,home)))
         (scans 0)
         signals)
    (unwind-protect
        (cl-letf (((symbol-function 'list-system-processes)
                   (lambda ()
                     (should (file-directory-p root))
                     (cl-incf scans)
                     (if (< scans 3)
                         (list 201 202 203 (emacs-pid))
                       (list 202 (emacs-pid)))))
                  ((symbol-function 'signal-process)
                   (lambda (pid signal)
                     (push (list pid signal) signals)))
                  ((symbol-function
                    'omnigent-integration--process-home)
                   (lambda (pid)
                     (if (= pid (emacs-pid))
                         home
                       (alist-get pid homes))))
                  ((symbol-function 'process-attributes)
                   (lambda (_pid)
                     '((state . "S") (args . "claude")))))
          (omnigent-integration-stop run)
          (should (= scans 3))
          (should
           (equal (nreverse signals) '((201 SIGTERM) (203 SIGTERM))))
          (should-not (file-exists-p root)))
      (when (file-directory-p root)
        (delete-directory root t)))))

(ert-deftest
    omnigent-integration-stop-kills-processes-that-ignore-term
    ()
  "Send SIGKILL to a detached process that outlives SIGTERM."
  (let ((omnigent-integration--terminated (make-hash-table))
        (omnigent-integration--kill-delay 0)
        signals)
    (cl-letf (((symbol-function 'list-system-processes)
               (lambda () '(301)))
              ((symbol-function 'process-attributes)
               (lambda (_pid)
                 '((state . "S") (args . "python /fixture/root/x"))))
              ((symbol-function 'omnigent-integration--process-home)
               #'ignore)
              ((symbol-function 'signal-process)
               (lambda (pid signal)
                 (push (list pid signal) signals))))
      (let ((live
             (omnigent-integration--stop-detached-processes
              "/fixture/root" nil)))
        (sleep-for 0.01)
        (setq live
              (omnigent-integration--stop-detached-processes
               "/fixture/root" live))
        (omnigent-integration--stop-detached-processes
         "/fixture/root" live))
      (should
       (equal (nreverse signals) '((301 SIGTERM) (301 SIGKILL)))))))

(ert-deftest omnigent-integration-fixture-process-matches-root-args ()
  "Match a process that names the fixture root when HOME is unreadable."
  (let ((root "/tmp/omnigent-integration-abc/"))
    (cl-letf (((symbol-function 'omnigent-integration--process-home)
               #'ignore))
      (should
       (omnigent-integration--fixture-process-p
        1
        (concat
         "git clone https://example.invalid/m.git "
         root
         "home/.claude/plugins/marketplaces/m")
        root))
      (should-not
       (omnigent-integration--fixture-process-p
        2 "git clone https://example.invalid/m.git /tmp/other" root))
      (should-not
       (omnigent-integration--fixture-process-p
        3 "node /tmp/omnigent-integration-abcdef/cli.js" root)))))

(ert-deftest omnigent-integration-process-home-reads-procfs ()
  "Read HOME from the environment of the current Emacs process."
  (skip-unless
   (file-readable-p (format "/proc/%d/environ" (emacs-pid))))
  (should
   (equal
    (omnigent-integration--process-home (emacs-pid))
    (car
     (seq-keep
      (lambda (entry)
        (and (string-prefix-p "HOME=" entry) (substring entry 5)))
      initial-environment)))))

(ert-deftest omnigent-integration-stop-keeps-root-on-codex-timeout ()
  "Report the remaining Codex PID and leave its files intact on timeout."
  (let*
      ((root (make-temp-file "omnigent-integration-stop-test-" t))
       (run (omnigent-integration--make-run :root root))
       (omnigent-integration--timeout 0.1)
       (args
        (concat
         "codex -c mcp_servers.omnigent.args="
         root
         "/home/.omnigent/codex-native/session app-server --listen ws://localhost")))
    (unwind-protect
        (cl-letf (((symbol-function 'list-system-processes)
                   (lambda () '(321)))
                  ((symbol-function 'signal-process) #'ignore)
                  ((symbol-function
                    'omnigent-integration--process-home)
                   #'ignore)
                  ((symbol-function 'process-attributes)
                   (lambda (_pid) `((state . "S") (args . ,args)))))
          (let ((failure
                 (should-error
                  (omnigent-integration-stop run)
                  :type 'ert-test-failed)))
            (should (string-match-p "321" (prin1-to-string failure))))
          (should (file-directory-p root)))
      (when (file-directory-p root)
        (delete-directory root t)))))

(ert-deftest omnigent-integration-harness-uses-agent-and-owned-process
    ()
  "Pass the agent path to the CLI and retain the harness output for teardown."
  (let* ((root
          (make-temp-file "omnigent-integration-harness-test-" t))
         (executable (expand-file-name "fake-omnigent" root))
         (arguments-file (expand-file-name "arguments" root))
         (environment
          (omnigent-integration--isolated-environment
           root "/official/repo" "http://127.0.0.1:12345"))
         (run
          (omnigent-integration--make-run
           :root root
           :server-url "http://127.0.0.1:23456"
           :mock-url "http://127.0.0.1:12345"
           :environment environment
           :processes nil
           :logs nil))
         buffer)
    (with-temp-file executable
      (insert
       "#!/bin/sh\nprintf '%s\\n' \"$@\" > "
       (shell-quote-argument arguments-file)
       "\n"))
    (set-file-modes executable #o755)
    (unwind-protect
        (progn
          (cl-letf (((symbol-function 'executable-find)
                     (lambda (_name) executable)))
            (setq buffer
                  (omnigent-integration-run-harness
                   run "codex" "/tmp/agent.yaml" "hello")))
          (should
           (equal
            (with-temp-buffer
              (insert-file-contents arguments-file)
              (split-string (buffer-string) "\n" t))
            '("run"
              "/tmp/agent.yaml"
              "--server"
              "http://127.0.0.1:23456"
              "--harness"
              "codex"
              "--model"
              "mock-model"
              "-p"
              "hello")))
          (should
           (equal
            (buffer-local-value
             'omnigent-integration-exit-status buffer)
            0))
          (should
           (= (length (omnigent-integration-run-processes run)) 1)))
      (omnigent-integration-stop run))))

(ert-deftest omnigent-integration-stop-cleans-child-after-parent-exits
    ()
  "Stop an owned child after its process group leader exits first."
  (let* ((root
          (make-temp-file "omnigent-integration-process-group-test-"
                          t))
         (pid-file (expand-file-name "child.pid" root))
         (process
          (omnigent-integration--start-owned-process
           "omnigent-integration-parent-test"
           (list
            "sh" "-c"
            (format "sleep 30 & echo $! > %s; exit 0"
                    (shell-quote-argument pid-file)))
           nil))
         (group-id (process-id process))
         child-pid)
    (unwind-protect
        (progn
          (while (process-live-p process)
            (accept-process-output process 0.05))
          (should (file-exists-p pid-file))
          (setq child-pid
                (string-to-number
                 (with-temp-buffer
                   (insert-file-contents pid-file)
                   (string-trim (buffer-string)))))
          (should (process-attributes child-pid))
          (omnigent-integration--stop-process process group-id)
          ;; The child can still be visible briefly after the signal.
          (let ((deadline (+ (float-time) 2)))
            (while (and (process-attributes child-pid)
                        (< (float-time) deadline))
              (accept-process-output nil 0.05)))
          (should-not (process-attributes child-pid)))
      (omnigent-integration--stop-process process group-id)
      (delete-directory root t))))

(ert-deftest omnigent-integration-start-cleans-partial-initialization
    ()
  "Remove fixture resources when starting the mock process fails."
  (let* ((repo (make-temp-file "omnigent-integration-repo-test-" t))
         (mock-dir (expand-file-name "tests/server/integration" repo))
         (root nil)
         (original-make-temp-file (symbol-function 'make-temp-file))
         (process-environment
          (cons (concat "OMNIGENT_REPO=" repo) process-environment)))
    (make-directory mock-dir t)
    (with-temp-file (expand-file-name "mock_llm_server.py" mock-dir)
      (insert "# fixture stub\n"))
    (unwind-protect
        (progn
          (cl-letf (((symbol-function 'executable-find)
                     (lambda (_name) "/bin/true"))
                    ((symbol-function 'make-temp-file)
                     (lambda (prefix &optional directory)
                       (setq root
                             (funcall original-make-temp-file
                                      prefix
                                      directory))))
                    ((symbol-function 'file-executable-p)
                     (lambda (_path) t))
                    ((symbol-function
                      'omnigent-integration--free-port)
                     (lambda (_python) 43127))
                    ((symbol-function 'make-process)
                     (lambda (&rest _arguments)
                       (error "mock process startup failed"))))
            (should-error (omnigent-integration-start) :type 'error))
          (should root)
          (should-not (file-exists-p root))
          (should-not
           (cl-some
            (lambda (buffer)
              (string-match-p
               "omnigent-integration-mock-log" (buffer-name buffer)))
            (buffer-list))))
      (when (file-directory-p repo)
        (delete-directory repo t)))))

(provide 'omnigent-integration-fixture-test)

;;; omnigent-integration-fixture-test.el ends here
