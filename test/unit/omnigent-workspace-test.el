;;; omnigent-workspace-test.el --- Workspace data tests -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'omnigent-workspace)

(ert-deftest omnigent-workspace-host-address-mapping ()
  "Map host IDs to local or SSH workspace access."
  (let ((omnigent-server-url "http://localhost:6767")
        (omnigent-host-address-function (lambda (_id) "localhost")))
    (should
     (eq
      (omnigent-workspace-host-mapping '((host_id . "host"))) 'local))
    (let ((omnigent-server-url "http://server.example:6767"))
      (should
       (equal
        (omnigent-workspace-host-mapping
         '((host_id . "host")))
        "/ssh:server.example:")))
    (let ((omnigent-host-address-function
           (lambda (context)
             (concat (alist-get 'host_id context) ".example"))))
      (should
       (equal
        (omnigent-workspace-host-mapping
         '((host_id . "runner")))
        "/ssh:runner.example:")))
    (should-error (omnigent-workspace-host-mapping nil))))

(ert-deftest omnigent-workspace-default-host-address ()
  "Use the server host for local and remote default mappings."
  (let ((omnigent-host-address-function
         (default-value 'omnigent-host-address-function)))
    (let ((omnigent-server-url "http://localhost:6767"))
      (should
       (eq
        (omnigent-workspace-host-mapping
         '((host_id . "host")))
        'local)))
    (let ((omnigent-server-url "http://server.example:6767"))
      (should
       (equal
        (omnigent-workspace-host-mapping
         '((host_id . "host")))
        "/ssh:server.example:")))))

(ert-deftest omnigent-workspace-local-filename-access ()
  "Require a trusted mapping and a relative path for direct access."
  (should
   (equal
    (omnigent-workspace-local-filename
     "/workspace" "src/file" 'local)
    "/workspace/src/file"))
  (should-error
   (omnigent-workspace-local-filename "/workspace" "src/file"))
  (should-error
   (omnigent-workspace-local-filename
    "/workspace" "../secret" 'local)))

(ert-deftest omnigent-workspace-root-retries-host-only-listing ()
  "Retry transient host listings, bound retries, and stop after disconnect."
  (dolist (scenario '(ready unavailable disconnected))
    (let ((omnigent-transport--generation 0)
          (attempts 0)
          scheduled
          result)
      (cl-letf (((symbol-function 'omnigent-transport--request)
                 (lambda (_session-id
                          _method path callback &optional _data)
                   (if (string-suffix-p "/filesystem" path)
                       (progn
                         (cl-incf attempts)
                         (funcall callback
                                  200
                                  (if (and (eq scenario 'ready)
                                           (> attempts 1))
                                      '((base . "/workspace"))
                                    '((object . "list")
                                      (data . [])))))
                     (funcall callback 200 '((data . []))))))
                ((symbol-function 'run-at-time)
                 (lambda (_time _repeat function &rest _args)
                   (setq scheduled function))))
        (omnigent-workspace--root
         "id" (lambda (status body) (setq result (cons status body))))
        (should scheduled)
        (should-not result)
        (when (eq scenario 'disconnected)
          (cl-incf omnigent-transport--generation))
        (while scheduled
          (let ((next scheduled))
            (setq scheduled nil)
            (funcall next)))
        (pcase scenario
          ('ready
           (should (= attempts 2))
           (should (= (car result) 200))
           (should
            (equal (alist-get 'base (cdr result)) "/workspace")))
          ('unavailable
           (should (= attempts 11))
           (should
            (equal result '(200 (object . "list") (data . [])))))
          ('disconnected
           (should (= attempts 1))
           (should-not result)))))))

(provide 'omnigent-workspace-test)
;;; omnigent-workspace-test.el ends here

(ert-deftest omnigent-workspace-reads-connect-file-bytes ()
  "Preserve file bytes across Connect data frames and require a closing frame."
  (let* ((frames
          (concat
           (omnigent-workspace--frame
            "{\"metadata\":{\"size\":\"3\"}}")
           (omnigent-workspace--frame "{\"data\":\"AP8=\"}")
           (omnigent-workspace--frame "{\"data\":\"Cg==\"}")))
         (end (concat (unibyte-string 2 0 0 0 2) "{}")))
    (should
     (equal
      (omnigent-workspace--read-stream
       (concat frames end))
      (unibyte-string 0 255 10)))
    (should-error (omnigent-workspace--read-stream frames))))

(ert-deftest omnigent-workspace-reads-files-through-rest-fallback ()
  "Read exact bytes through REST when the relay refuses a sandbox read."
  (let (requests
        result)
    (cl-letf
        (((symbol-function 'omnigent-transport--request)
          (lambda (id method url callback &rest _)
            (push (list id method url) requests)
            (if (equal method "POST")
                (let
                    ((frame
                      (omnigent-workspace--frame
                       "{\"error\":{\"code\":\"failed_precondition\"}}")))
                  (aset frame 0 2)
                  (funcall callback 200 frame))
              (funcall
               callback
               200
               '((object
                  . "session.environment.filesystem.file_content")
                 (encoding . "base64") (content . "AP8=")))))))
      (omnigent-workspace-read-file
       "session"
       "src/a b"
       (lambda (status bytes) (setq result (list status bytes)))))
    (should (equal result (list 200 (unibyte-string 0 255))))
    (should
     (equal
      (nreverse requests)
      '(("session"
         "POST"
         "/v1/sessions/session/workspace/omnigent.api.workspace.v1alpha1.WorkspaceService/ReadFile")
        ("session"
         "GET"
         "/v1/sessions/session/resources/environments/default/filesystem/src/a%20b"))))))

(ert-deftest omnigent-workspace-directory-fallback-restarts-pagination
    ()
  "Discard partial relay pages and start REST at the first page."
  (let (requests
        result)
    (cl-letf (((symbol-function 'omnigent-transport--request)
               (lambda (_id method url callback &optional data)
                 (push (list method url data) requests)
                 (cond
                  ((equal (alist-get 'pageToken data) "")
                   (funcall callback
                            200
                            '((entries . [((name . "relay-only"))])
                              (nextPageToken . "relay-token"))))
                  ((equal method "POST")
                   (funcall callback 503 nil))
                  ((string-match-p "&after=rest-token" url)
                   (funcall callback
                            200
                            '((data . [((name . "b"))]))))
                  (t
                   (funcall callback
                            200
                            '((data . [((name . "a"))])
                              (has_more . t)
                              (last_id . "rest-token"))))))))
      (omnigent-workspace-list-directory
       "session"
       ""
       (lambda (status entries) (setq result (list status entries)))))
    (should (equal result '(200 (((name . "a")) ((name . "b"))))))
    (should
     (equal (mapcar #'car requests) '("GET" "GET" "POST" "POST")))))
