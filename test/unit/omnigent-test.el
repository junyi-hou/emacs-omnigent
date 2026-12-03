;;; omnigent-test.el --- Tests for Omnigent entry points -*- lexical-binding: t; -*-

(require 'ert)
(require 'omnigent)

(ert-deftest omnigent-connect-sets-server-url ()
  "Reset transport and load frontend data without selecting a session."
  (let ((omnigent-server-url "http://old.example")
        (omnigent-sessions--cache-enabled nil)
        (omnigent-sessions--restored-cache-key nil)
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

(ert-deftest omnigent-connect-restores-last-session-list ()
  "Restore the last REST list only for the same URL and visibility."
  (let ((user-emacs-directory
         (make-temp-file "omnigent-cache-test-" t))
        (omnigent-server-url "http://old.example")
        (omnigent-auth-method 'token)
        (omnigent-extra-headers nil)
        (omnigent-fetch-archived-sessions nil)
        (omnigent-session-visibility "all")
        (omnigent-sessions nil)
        (omnigent-sessions-updates nil)
        (omnigent-sessions--buffers nil)
        (omnigent-sessions--cache-enabled nil)
        (omnigent-sessions--restored-cache-key nil)
        (omnigent-sessions--refresh-number 0)
        (omnigent-sessions-change-hook nil)
        (token "first-account")
        response)
    (let ((omnigent-auth-token-function (lambda () token)))
      (unwind-protect
          (cl-letf (((symbol-function 'omnigent--start)
                     #'omnigent-sessions-refresh)
                    ((symbol-function 'omnigent-transport--request)
                     (lambda (_id _method _path callback &rest _)
                       (setq response callback)))
                    ((symbol-function
                      'omnigent-sessions-refresh-projects)
                     #'ignore))
            (omnigent-connect "https://server.example/")
            (should-not omnigent-sessions)
            (funcall response
                     200
                     '((data . [((id . "first") (title . "Saved"))])))
            (let ((file
                   (expand-file-name "var/omnigent-sessions.eld"
                                     user-emacs-directory)))
              (should (= (logand (file-modes file) #o077) 0))
              (with-temp-buffer
                (insert-file-contents file)
                (should-not (search-forward token nil t))))
            (omnigent-disconnect)
            (omnigent-connect "https://server.example")
            (should
             (equal
              (alist-get 'title (car omnigent-sessions)) "Saved"))
            (omnigent-connect "https://other.example")
            (should-not omnigent-sessions)
            (setq
             token "second-account"
             omnigent-fetch-archived-sessions t)
            (omnigent-connect "https://server.example")
            (should
             (equal (alist-get 'id (car omnigent-sessions)) "first"))
            (let ((omnigent-session-visibility "mine"))
              (omnigent-connect "https://server.example")
              (should-not omnigent-sessions))
            (omnigent-connect "https://server.example")
            (should
             (equal (alist-get 'id (car omnigent-sessions)) "first"))
            (funcall response 200 '((data . [])))
            (omnigent-disconnect)
            (omnigent-connect "https://server.example")
            (should-not omnigent-sessions))
        (delete-directory user-emacs-directory t)))))

(ert-deftest omnigent-list-sessions-requests-most-recent ()
  "Request the most recently updated sessions, including archived ones."
  (let ((omnigent-transport-session-limit 42)
        (omnigent-fetch-archived-sessions t))
    (cl-letf
        (((symbol-function 'omnigent-transport--request)
          (lambda (_session-id method path callback &optional _data)
            (should (equal method "GET"))
            (should
             (equal
              path
              "/v1/sessions?limit=42&include_archived=true&sort_by=updated_at&order=desc&visibility=mine"))
            (should (eq callback #'ignore)))))
      (omnigent-transport-list-sessions #'ignore))))

(ert-deftest
    omnigent-list-sessions-honors-visibility-in-project-fetches
    ()
  "Apply visibility and archive settings to project-scoped requests."
  (let ((omnigent-fetch-archived-sessions nil)
        (omnigent-session-visibility "all"))
    (cl-letf
        (((symbol-function 'omnigent-transport--request)
          (lambda (_session-id method path callback &optional _data)
            (should (equal method "GET"))
            (should
             (equal
              path
              "/v1/sessions?limit=20&include_archived=false&sort_by=updated_at&order=desc&visibility=all&project=Side%20Work"))
            (should (eq callback #'ignore)))))
      (omnigent-transport-list-sessions #'ignore "Side Work"))))

(ert-deftest omnigent-session-toggle-archived-sessions-refreshes-list
    ()
  "Toggle the archived-session option and refresh the session list."
  (let ((omnigent-fetch-archived-sessions t)
        refreshed)
    (cl-letf (((symbol-function 'omnigent-session-refresh)
               (lambda () (setq refreshed t))))
      (omnigent-session-toggle-archived-sessions))
    (should-not omnigent-fetch-archived-sessions)
    (should refreshed)))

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
