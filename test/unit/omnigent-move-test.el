;;; omnigent-move-test.el --- Session host changes -*- lexical-binding: t; -*-

(require 'ert)
(require 'omnigent)

(ert-deftest omnigent-move-machine ()
  "Stop and release the old runner before launching the same session elsewhere."
  (let (requests
        result)
    (cl-letf (((symbol-function 'omnigent-transport--request)
               (lambda (id method path callback &optional data)
                 (should (equal id "conv_a"))
                 (push (list method path (json-encode data)) requests)
                 (funcall callback 200 nil))))
      (omnigent-sessions-move-host
       '((id . "conv_a") (runner_id . "old"))
       "new"
       "/repo"
       nil
       (lambda (status _) (setq result status)))
      (should (= result 200))
      (should
       (equal
        (nreverse requests)
        '(("POST"
           "/v1/sessions/conv_a/events"
           "{\"type\":\"stop_session\",\"data\":{}}")
          ("PATCH" "/v1/sessions/conv_a" "{\"runner_id\":\"\"}")
          ("POST"
           "/v1/hosts/new/runners"
           "{\"session_id\":\"conv_a\",\"workspace\":\"/repo\"}")))))))

(ert-deftest omnigent-move-stop-failure ()
  "Keep the binding if the origin cannot confirm shutdown."
  (let (result)
    (cl-letf (((symbol-function 'omnigent-transport--request)
               (lambda (_id _method path callback &optional _data)
                 (should (string-suffix-p "/events" path))
                 (funcall callback 503 "Still running"))))
      (omnigent-sessions-move-host
       '((id . "conv_a") (runner_id . "old"))
       "new"
       "/repo"
       nil
       (lambda (status _) (setq result status)))
      (should (= result 503)))))

(ert-deftest omnigent-move-unbound ()
  "Launch directly when there is no runner to stop or release."
  (cl-letf (((symbol-function 'omnigent-transport--request)
             (lambda (_id _method path callback &optional _data)
               (should (equal path "/v1/hosts/new/runners"))
               (funcall callback 200 nil))))
    (omnigent-sessions-move-host
     '((id . "conv_a")) "new" "/repo" nil #'ignore)))

(ert-deftest omnigent-move-project-repository ()
  "Prefill only the source project's usable repository and allow clearing it."
  (let ((omnigent-sessions-projects
         '(((id . "other")
            (config (repository (url . "https://example.org/other"))))
           ((id . "source")
            (config (repository (url . "https://example.org/repo"))))
           ((id . "unsafe")
            (config
             (repository (url . "https://secret@example.org/repo"))))
           ((id . "empty"))))
        omnigent--move-draft
        project)
    (with-temp-buffer
      (setq
       major-mode 'omnigent-conversation-mode
       omnigent-conversation-session-id "conv_a")
      (cl-letf (((symbol-function 'omnigent--move-session)
                 (lambda (id callback)
                   (funcall callback
                            `((id . ,id) (project_id . ,project)))))
                ((symbol-function 'omnigent-transport-request)
                 (lambda (_method _path callback)
                   (funcall callback 200 nil)))
                ((symbol-function 'omnigent--move-menu) #'ignore)
                ((symbol-function 'read-string)
                 (lambda (_prompt initial)
                   (should (equal initial "https://example.org/repo"))
                   "")))
        (setq project "source")
        (omnigent-session-move-to-host)
        (omnigent--move-repository)
        (should-not (alist-get 'repository omnigent--move-draft))
        (dolist (id '(nil "missing" "empty" "unsafe"))
          (setq project id)
          (omnigent-session-move-to-host)
          (should-not
           (alist-get 'repository omnigent--move-draft)))))))

(ert-deftest omnigent-move-destination-type ()
  "Keep the chosen provider across destination changes and omit the default repo."
  (let ((omnigent--move-draft
         (list
          (cons 'providers '("one" "two"))
          (cons 'directory "/work"))))
    (cl-letf (((symbol-function 'omnigent--move-menu) #'ignore)
              ((symbol-function 'omnigent-transport--request)
               (lambda (_id _method _path _callback &optional data)
                 (should
                  (equal data '((sandbox_provider . "two")))))))
      (should-not (omnigent--move-sandbox-p))
      (omnigent--move-type)
      (should (equal (omnigent--move-sandbox-p) "one"))
      (setf (alist-get 'provider omnigent--move-draft) "two")
      (omnigent--move-type)
      (should-not (omnigent--move-sandbox-p))
      (should
       (equal (alist-get 'directory omnigent--move-draft) "/work"))
      (omnigent--move-type)
      (omnigent-sessions-move-host
       '((id . "conv_a"))
       nil
       (alist-get 'repository omnigent--move-draft)
       (omnigent--move-sandbox-p)
       #'ignore))))

(ert-deftest omnigent-move-sandbox ()
  "Use only eligible providers and send a repository instead of a native path."
  (let ((info
         '((managed_sandboxes_enabled . t)
           (move_to_managed_sandbox . t)
           (sandbox_providers . ["one" "two"])
           (sandbox_provider_capabilities
            (one (accepts_session_move . :json-false))
            (two (accepts_session_move . t))))))
    (should (equal (omnigent--move-providers info) '("two")))
    (cl-letf (((symbol-function 'omnigent-transport--request)
               (lambda (_id method path callback &optional data)
                 (should (equal method "POST"))
                 (should
                  (equal path "/v1/sessions/conv_a/managed-host"))
                 (should
                  (equal
                   (alist-get 'workspace data)
                   "https://example.org/repo#main"))
                 (should
                  (equal (alist-get 'sandbox_provider data) "two"))
                 (funcall callback 200 nil))))
      (omnigent-sessions-move-host
       '((id . "conv_a") (host_id . "old"))
       nil
       "https://example.org/repo#main"
       "two"
       #'ignore))))

(ert-deftest omnigent-move-from-session-row ()
  "Open the session at point before reading its host options."
  (let (opened
        read)
    (with-temp-buffer
      (cl-letf (((symbol-function
                  'omnigent-session--session-id-at-point)
                 (lambda () "conv_a"))
                ((symbol-function 'omnigent-sessions-row)
                 (lambda (id) `((id . ,id) (title . "Title"))))
                ((symbol-function 'omnigent--open)
                 (lambda (id title &optional _side-chat)
                   (setq opened (list id title))
                   (setq major-mode 'omnigent-conversation-mode)
                   (setq omnigent-conversation-session-id id)))
                ((symbol-function 'omnigent--move-session)
                 (lambda (id _callback) (setq read id))))
        (omnigent-session-move-to-host)
        (should (equal opened '("conv_a" "Title")))
        (should (equal read "conv_a"))))))

(ert-deftest omnigent-move-without-session ()
  "Reject the command outside conversations and session rows."
  (with-temp-buffer
    (cl-letf (((symbol-function
                'omnigent-session--session-id-at-point)
               #'ignore))
      (should-error
       (omnigent-session-move-to-host)
       :type 'user-error))))

;;; omnigent-move-test.el ends here
