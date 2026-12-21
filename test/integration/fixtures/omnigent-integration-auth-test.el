;;; omnigent-integration-auth-test.el --- Check password authentication -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)

(defun omnigent-integration--auth-request (method path &optional data)
  "Send METHOD to PATH with DATA and wait for the status and body."
  (let (response)
    (omnigent-transport-request
     method path
     (lambda (status body) (setq response (cons status body))) data)
    (ert-info
     ("The authenticated request returns a response")
     (omnigent-integration--wait (lambda () response)))))

(defun omnigent-integration--check-auth-stream ()
  "Check that an unauthenticated SSE connection logs in and receives a frame."
  (let* ((agents
          (omnigent-integration--auth-request "GET" "/v1/agents"))
         (agent
          (seq-find
           (lambda (entry)
             (equal (alist-get 'name entry) "codex-native-ui"))
           (alist-get 'data (cdr agents)))))
    (ert-info
     ("The authenticated agent list includes the requested agent")
     (should (= 200 (car agents)))
     (should agent))
    (let* ((response
            (omnigent-integration--auth-request
             "POST" "/v1/sessions"
             `((agent_id . ,(alist-get 'id agent)))))
           (id (alist-get 'id (cdr response))))
      (ert-info
       ("Creating an authenticated session returns its ID")
       (should (= 201 (car response)))
       (should (stringp id)))
      (remhash
       (omnigent-transport--origin) omnigent-transport--login-tokens)
      ;; Let curl receive the 401 before the REST snapshot can log in.
      (cl-letf (((symbol-function
                  'omnigent-transport--stream-load-snapshot)
                 #'ignore))
        (let ((stream
               (omnigent-transport-start-session-stream
                id #'ignore #'ignore)))
          (unwind-protect
              (ert-info
               ("The authenticated session stream becomes ready")
               (omnigent-integration--wait
                (lambda () (omnigent-stream-ready stream))))
            (omnigent-transport-stop-session-stream stream)))))))

(ert-deftest omnigent-integration-auth ()
  "Log in after REST and SSE 401 responses, then use the cached token."
  (let
      ((omnigent-integration--server-environment
        '("OMNIGENT_AUTH_PROVIDER=accounts"
          "OMNIGENT_LOCAL_SINGLE_USER=0"
          "OMNIGENT_ACCOUNTS_INIT_ADMIN_USERNAME=integration-admin"
          "OMNIGENT_ACCOUNTS_INIT_ADMIN_PASSWORD=integration-test-password")))
    (omnigent-integration-with-run
     run
     (let* ((omnigent-server-url
             (omnigent-integration-run-server-url run))
            (omnigent-auth-token-function nil)
            (omnigent-extra-headers nil)
            (omnigent-transport--login-tokens
             (make-hash-table :test #'equal))
            (password-calls 0)
            (omnigent-username "integration-admin")
            (omnigent-password-function
             (lambda ()
               (cl-incf password-calls)
               "integration-test-password"))
            (apply-session-list
             (symbol-function 'omnigent-sessions--refreshed))
            list-status
            (omnigent-open-session-list-on-connect t))
       (dolist (headers
                '(nil ("-H" "Authorization: Bearer invalid-token")))
         (with-temp-buffer
           (ert-info
            ("The unauthenticated request reaches the server")
            (should
             (zerop
              (apply #'call-process
                     "curl"
                     nil
                     t
                     nil
                     "--silent"
                     "--show-error"
                     "--max-time"
                     "5"
                     "--output"
                     "/dev/null"
                     "--write-out"
                     "%{http_code}"
                     (concat omnigent-server-url "/v1/sessions")
                     headers))))
           (ert-info
            ("The server rejects the unauthenticated request")
            (should (equal (buffer-string) "401")))))
       (cl-letf (((symbol-function 'omnigent-sessions--refreshed)
                  (lambda (number status body)
                    (setq list-status status)
                    (funcall apply-session-list number status body))))
         (save-window-excursion
           (unwind-protect
               (progn
                 (omnigent-connect omnigent-server-url)
                 (ert-info
                  ("One password prompt authenticates the session list and live updates")
                  (should
                   (= 200
                      (omnigent-integration--wait
                       (lambda () list-status))))
                  (omnigent-integration--wait
                   (lambda ()
                     (omnigent-session-updates-connected
                      omnigent-sessions-updates)))
                  (should (= password-calls 1))))
             (omnigent-disconnect)))
         (omnigent-integration--check-auth-stream)
         (ert-info
          ("Opening the authenticated stream prompts for the password again")
          (should (= password-calls 2))))))))

;;; omnigent-integration-auth-test.el ends here
