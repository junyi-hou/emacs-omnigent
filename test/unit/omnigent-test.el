;;; omnigent-test.el --- Tests for Omnigent entry points -*- lexical-binding: t; -*-

(require 'ert)
(require 'omnigent)

(ert-deftest omnigent-connect-sets-server-url ()
  "Reset transport and load frontend data without selecting a session."
  (let ((omnigent-server-url "http://old.example")
        reset
        started)
    (cl-letf (((symbol-function 'omnigent--start)
               (lambda ()
                 (should reset)
                 (setq started t)))
              ((symbol-function 'omnigent-transport-reset)
               (lambda () (setq reset t)))
              ((symbol-function 'omnigent-transport--request)
               (lambda (_session-id &rest _)
                 (ert-fail "Unexpected request")))
              ((symbol-function 'make-process)
               (lambda (&rest _)
                 (ert-fail "Connecting must not launch a process"))))
      (omnigent-connect "http://example.test/"))
    (should reset)
    (should started)
    (should (equal omnigent-server-url "http://example.test"))))

(ert-deftest omnigent-connect-registers-host-on-remote-server ()
  "Start the CLI host for the selected remote server when enabled."
  (let ((omnigent-auto-register-host t)
        (omnigent-executable "/bin/omnigent")
        (omnigent-server-url "http://old.example")
        commands
        buffer)
    (unwind-protect
        (cl-letf (((symbol-function 'omnigent--start) #'ignore)
                  ((symbol-function 'executable-find)
                   (lambda (name) name))
                  ((symbol-function 'make-process)
                   (lambda (&rest options)
                     (setq buffer (plist-get options :buffer))
                     (push (plist-get options :command) commands))))
          (omnigent-connect "https://server.example/")
          (omnigent-connect "http://localhost:6767")
          (should
           (equal
            commands
            '(("/bin/omnigent"
               "host"
               "--server"
               "https://server.example"
               "--background"
               "--no-open"
               "--non-interactive")))))
      (when (buffer-live-p buffer)
        (kill-buffer buffer)))))

(ert-deftest omnigent-disconnect-stops-remote-hosts ()
  "Clear client state and stop every remote daemon, preserving the local one."
  (let ((omnigent-executable "/bin/omnigent")
        (omnigent-server-url "http://localhost:6767")
        reset
        commands)
    (cl-letf
        (((symbol-function 'omnigent-transport-reset)
          (lambda () (setq reset t)))
         ((symbol-function 'executable-find) (lambda (name) name))
         ((symbol-function 'call-process)
          (lambda (_program _infile _destination _display &rest args)
            (should reset)
            (push args commands)
            (when (equal args '("host" "status" "--all" "--json"))
              (insert
               "{\"daemons\":[{\"mode\":\"local\",\"target\":\"local\"},"
               "{\"mode\":\"server\",\"target\":\"https://one.example\"},"
               "{\"mode\":\"server\",\"target\":\"https://two.example\"}]}"))
            0)))
      (omnigent-disconnect))
    (should
     (equal
      (nreverse commands)
      '(("host" "status" "--all" "--json")
        ("host"
         "stop"
         "--daemon-only"
         "--server"
         "https://one.example")
        ("host"
         "stop"
         "--daemon-only"
         "--server"
         "https://two.example"))))))

(ert-deftest omnigent-reconnect-fetches-fresh-session-list ()
  "Start empty on reconnect and apply only the new visibility-filtered response."
  (let ((omnigent-server-url "https://server.example")
        (omnigent-transport--archived-view nil)
        (omnigent-sessions nil)
        (omnigent-sessions-updates nil)
        (omnigent-sessions--buffers nil)
        (omnigent-sessions--refresh-state nil)
        (omnigent-sessions--refresh-number 0)
        requests)
    (cl-letf (((symbol-function 'omnigent--start)
               #'omnigent-session-refresh)
              ((symbol-function 'omnigent-transport--request)
               (lambda (_id _method path callback &rest _)
                 (push (cons path callback) requests)))
              ((symbol-function 'omnigent-sessions-refresh-projects)
               #'ignore))
      (omnigent-connect omnigent-server-url)
      (should (string-suffix-p "visibility=mine" (caar requests)))
      (funcall (cdar requests) 200 '((data . [((id . "mine"))])))
      (should (equal (alist-get 'id (car omnigent-sessions)) "mine"))
      (omnigent-session-refresh)
      (setq omnigent-transport--archived-view t)
      (omnigent-connect omnigent-server-url)
      (should (string-suffix-p "visibility=archived" (caar requests)))
      (should-not omnigent-sessions)
      (funcall (cdr (nth 1 requests))
               200
               '((data . [((id . "stale"))])))
      (should-not omnigent-sessions)
      (funcall (cdar requests) 200 '((data . [((id . "archived"))])))
      (should
       (equal (alist-get 'id (car omnigent-sessions)) "archived")))))

(ert-deftest omnigent-list-sessions-requests-most-recent ()
  "Request the most recently updated sessions owned by the current account."
  (let ((omnigent-transport-session-limit 42)
        (omnigent-transport--archived-view nil))
    (cl-letf
        (((symbol-function 'omnigent-transport--request)
          (lambda (_session-id method path callback &optional _data)
            (should (equal method "GET"))
            (should
             (equal
              path
              "/v1/sessions?limit=42&sort_by=updated_at&order=desc&expand_families=true&visibility=mine"))
            (should (eq callback #'ignore)))))
      (omnigent-transport-list-sessions #'ignore))))

(ert-deftest
    omnigent-list-sessions-honors-visibility-in-project-fetches
    ()
  "Apply archived visibility to project-scoped requests."
  (let ((omnigent-transport--archived-view t))
    (cl-letf
        (((symbol-function 'omnigent-transport--request)
          (lambda (_session-id method path callback &optional _data)
            (should (equal method "GET"))
            (should
             (equal
              path
              "/v1/sessions?limit=20&sort_by=updated_at&order=desc&expand_families=true&visibility=archived&project=Side%20Work"))
            (should (eq callback #'ignore)))))
      (omnigent-transport-list-sessions #'ignore "Side Work"))))

(ert-deftest omnigent-session-toggle-archived-sessions-refreshes-list
    ()
  "Refresh the archived view and then return to the owned sessions view."
  (let ((omnigent-transport--archived-view nil)
        (omnigent-sessions
         '(((id . "active")) ((id . "archived") (archived . t))))
        (omnigent-sessions--project-lists
         (make-hash-table :test 'equal))
        views)
    (puthash
     'unassigned
     (list 5 '(((id . "active"))))
     omnigent-sessions--project-lists)
    (cl-letf (((symbol-function 'omnigent-session-refresh)
               (lambda ()
                 (push (cons
                        omnigent-transport--archived-view
                        (mapcar
                         (lambda (row)
                           (alist-get 'id row))
                         (omnigent-sessions-visible)))
                       views))))
      (omnigent-session-toggle-archived-sessions)
      (omnigent-session-toggle-archived-sessions))
    (should
     (= 5
        (car (gethash 'unassigned omnigent-sessions--project-lists))))
    (should
     (equal (nreverse views) '((t "archived") (nil "active"))))))

(ert-deftest omnigent-conversation-archive-closes-only-when-archived
    ()
  "Toggle the current session and close its buffer only after archiving."
  (cl-letf (((symbol-function 'omnigent-sessions-toggle-archive)
             (lambda (_id callback)
               (funcall callback 200 '((archived . t)))))
            ((symbol-function 'omnigent--conversation-connect)
             #'ignore)
            ((symbol-function 'omnigent-transport-success-p)
             (lambda (status &optional _body) (eq status 200))))
    (with-temp-buffer
      (let ((omnigent-conversation--session-id "session"))
        (omnigent-conversation-mode))
      (let ((conversation (current-buffer)))
        (omnigent-conversation-archive)
        (should-not (buffer-live-p conversation)))))
  (cl-letf (((symbol-function 'omnigent-sessions-toggle-archive)
             (lambda (_id callback)
               (funcall callback 200 '((archived . :json-false)))))
            ((symbol-function 'omnigent--conversation-connect)
             #'ignore)
            ((symbol-function 'omnigent-transport-success-p)
             (lambda (status &optional _body) (eq status 200))))
    (with-temp-buffer
      (let ((omnigent-conversation--session-id "session"))
        (omnigent-conversation-mode))
      (omnigent-conversation-archive)
      (should (buffer-live-p (current-buffer))))))

(ert-deftest omnigent-start-parses-server-url-from-cli-output ()
  "Extract the URL printed by the Omnigent server command."
  (with-temp-buffer
    (insert
     "Started background server at http://127.0.0.1:6767\n  log: server.log\n")
    (should
     (equal
      (omnigent--server-url-from-output (current-buffer))
      "http://127.0.0.1:6767"))))

(ert-deftest omnigent-start-establishes-local-server-and-host ()
  "Start local mode explicitly without using saved remote-server defaults."
  (let ((omnigent-executable "/bin/omnigent")
        (omnigent-auto-register-host t)
        (omnigent-start-process nil)
        (omnigent-server-url "http://old.example")
        commands
        process-options
        (buffer (get-buffer-create "*Omnigent Server Startup*")))
    (unwind-protect
        (cl-letf (((symbol-function 'executable-find)
                   (lambda (name) name))
                  ((symbol-function 'make-process)
                   (lambda (&rest options)
                     (push (plist-get options :command) commands)
                     (setq process-options options)
                     'startup))
                  ((symbol-function 'process-live-p) (lambda (_) nil))
                  ((symbol-function 'process-status)
                   (lambda (_) 'exit))
                  ((symbol-function 'process-exit-status)
                   (lambda (_) 0))
                  ((symbol-function 'process-buffer)
                   (lambda (_) buffer))
                  ((symbol-function 'process-command)
                   (lambda (_) (car commands)))
                  ((symbol-function 'omnigent--start) #'ignore)
                  ((symbol-function 'omnigent-transport-reset)
                   #'ignore))
          (omnigent-start-server)
          (should
           (equal
            (car commands)
            '("/bin/omnigent"
              "host"
              "--server"
              ""
              "--background"
              "--no-open"
              "--non-interactive")))
          (with-current-buffer buffer
            (insert "server http://127.0.0.1:6767\n"))
          (funcall (plist-get process-options :sentinel)
                   'startup
                   "finished")
          (should (= (length commands) 1))
          (should (equal omnigent-server-url "http://127.0.0.1:6767"))
          (should-not omnigent-start-process)
          (should-not (buffer-live-p buffer)))
      (when (buffer-live-p buffer)
        (kill-buffer buffer)))))

(provide 'omnigent-test)
;;; omnigent-test.el ends here
