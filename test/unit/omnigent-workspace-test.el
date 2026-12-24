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

;; Live servers acknowledge family reads with a response header.
(ert-deftest omnigent-workspace-reads-family-file-by-host-path ()
  "Read an absolute path through the family scope of the REST route."
  (let (request
        result)
    (cl-letf (((symbol-function 'omnigent-transport--request)
               (lambda (id method url callback &rest _)
                 (setq request (list id method url))
                 (let ((omnigent-transport--response-headers
                        '(("x-omnigent-file-scope" . "family"))))
                   (funcall
                    callback
                    200
                    '((object
                       .
                       "session.environment.filesystem.file_content")
                      (encoding . "base64") (content . "AP8=")))))))
      (omnigent-workspace-read-family-file
       "parent"
       "/repo-worktrees/child/shot 1.png"
       (lambda (status bytes) (setq result (list status bytes)))))
    (should (equal result (list 200 (unibyte-string 0 255))))
    (should
     (equal
      request
      '("parent"
        "GET"
        "/v1/sessions/parent/resources/environments/default/filesystem/repo-worktrees/child/shot%201.png?scope=family&base=host")))))

(ert-deftest omnigent-workspace-family-read-requires-scope-header ()
  "Reject a successful response that the server did not mark as family."
  (let (result)
    (cl-letf (((symbol-function 'omnigent-transport--request)
               (lambda (_id _method _url callback &rest _)
                 (funcall
                  callback
                  200
                  '((object
                     . "session.environment.filesystem.file_content")
                    (encoding . "base64") (content . "AP8="))))))
      (omnigent-workspace-read-family-file
       "parent"
       "/child/shot.png"
       (lambda (status error) (setq result (list status error)))))
    (should (null (car result)))
    (should (stringp (cadr result)))))

(ert-deftest
    omnigent-workspace-family-read-rejects-non-canonical-paths
    ()
  "Reject relative and non-canonical paths before any request."
  (cl-letf (((symbol-function 'omnigent-transport--request)
             (lambda (&rest _) (error "Unexpected request"))))
    (dolist (path
             '("child/shot.png"
               "//child/shot.png"
               "/child/../shot.png"
               "/child//shot.png"
               "/child/./shot.png"
               "/child/"))
      (should-error
       (omnigent-workspace-read-family-file path path #'ignore)
       :type 'user-error))))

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

(ert-deftest omnigent-workspace-search-encodes-literal-query ()
  "Pass a literal query to the session content search endpoint."
  (cl-letf
      (((symbol-function 'omnigent-transport--request)
        (lambda (id method path callback)
          (should (equal id "session"))
          (should (equal method "GET"))
          (should
           (equal
            path
            (concat
             "/v1/sessions/session/resources/environments/default/"
             "content-search?q=a%20%26%20b&case_sensitive=false&regex=false")))
          (funcall callback 200 '((matches . []))))))
    (omnigent-workspace-search
     "session" "a & b"
     (lambda (status body)
       (should (equal status 200))
       (should (equal body '((matches . []))))))))

(provide 'omnigent-workspace-test)
;;; omnigent-workspace-test.el ends here

(defun omnigent-workspace-test--end-frame (payload)
  "Return a Connect end frame holding the JSON PAYLOAD."
  (let ((frame (omnigent-workspace--frame payload)))
    (aset frame 0 2)
    frame))

(ert-deftest omnigent-workspace-comparison-patch-pages ()
  "Join patch pages in order and name files too large to send."
  (let ((base (make-string 40 ?a))
        (head (make-string 40 ?b))
        (pages
         (list
          (concat
           (omnigent-workspace--frame
            (format "{\"file\":{\"path\":\"a\",\"patch\":\"%s\"}}"
                    (base64-encode-string "diff a\n")))
           (omnigent-workspace--frame
            "{\"page\":{\"nextStartAfter\":\"a\"}}")
           (omnigent-workspace-test--end-frame "{}"))
          (concat
           (omnigent-workspace--frame
            "{\"file\":{\"path\":\"big\",\"tooLarge\":true}}")
           (omnigent-workspace--frame
            (format "{\"file\":{\"path\":\"c\",\"patch\":\"%s\"}}"
                    (base64-encode-string "diff c\n")))
           (omnigent-workspace--frame "{\"page\":{}}")
           (omnigent-workspace-test--end-frame "{}"))))
        requests
        result)
    (cl-letf (((symbol-function 'omnigent-transport--request)
               (lambda (_id method url callback body &rest _)
                 (push (list
                        method url
                        (json-parse-string (substring body 5)
                                           :object-type 'alist))
                       requests)
                 (funcall callback 200 (pop pages)))))
      (omnigent-workspace-comparison-patch
       "s"
       base
       head
       (lambda (status patch) (setq result (list status patch)))
       "nested"))
    (should
     (equal
      result '(200 "diff a\ndiff c\n# Omitted large files: big\n")))
    (should
     (equal
      (mapcar #'caddr (nreverse requests))
      `(((repository . "nested") (base . ,base) (head . ,head))
        ((repository . "nested")
         (base . ,base)
         (head . ,head)
         (startAfter . "a")))))))

(ert-deftest omnigent-workspace-comparison-patch-stream-error ()
  "Report an error carried in the stream's end frame."
  (let (result)
    (cl-letf (((symbol-function 'omnigent-transport--request)
               (lambda (_id _method _url callback &rest _)
                 (funcall
                  callback
                  200
                  (omnigent-workspace-test--end-frame
                   "{\"error\":{\"message\":\"missing\"}}")))))
      (omnigent-workspace-comparison-patch
       "s"
       "a"
       "b"
       (lambda (status error) (setq result (list status error)))))
    (should (equal result '(nil "missing")))))

(ert-deftest omnigent-workspace-commit-base ()
  "Resolve a commit's parent, or the empty tree for a root commit."
  (let ((object (make-string 40 ?c))
        sent
        result)
    (cl-letf (((symbol-function 'omnigent-transport--request)
               (lambda (_id _method url callback body &rest _)
                 (should
                  (string-suffix-p "/ResolveWorkingCopyBase" url))
                 (setq sent body)
                 (funcall callback
                          200
                          '((base (mergeBase . "parent")))))))
      (omnigent-workspace-commit-base
       "s"
       `((object . ,object))
       (lambda (status base) (setq result (list status base))))
      (should (equal result '(200 "parent")))
      (should
       (equal
        sent
        `((comparison
           (kind . "COMPARISON_KIND_REVISIONS")
           (baseRevision
            . ,(concat object "^"))
           (headRevision . ,object)))))
      (omnigent-workspace-commit-base
       "s"
       `((object . ,object) (root . t))
       (lambda (status base) (setq result (list status base))))
      (should
       (equal
        result '(200 "4b825dc642cb6eb9a060e54bf8d69288fbee4904"))))))

(ert-deftest omnigent-workspace-branch-commits-unavailable ()
  "Report a typed comparison problem instead of an empty list."
  (let (result)
    (cl-letf (((symbol-function 'omnigent-transport--request)
               (lambda (_id _method _url callback &rest _)
                 (funcall
                  callback
                  200
                  '((base
                     (unavailable
                      (problem
                       . "COMPARISON_PROBLEM_NOT_A_REPOSITORY"))))))))
      (omnigent-workspace-branch-commits
       "s" (lambda (status body) (setq result (list status body)))))
    (should
     (equal
      result
      '(nil
        "Comparison unavailable: COMPARISON_PROBLEM_NOT_A_REPOSITORY")))))

(ert-deftest omnigent-workspace-directory-retains-relay-error ()
  "Keep the relay reason when REST returns a bare gateway error."
  (cl-letf (((symbol-function 'omnigent-transport--request)
             (lambda (_id method _path callback &rest _)
               (if (equal method "POST")
                   (funcall callback
                            503
                            '((code . "unavailable")
                              (message . "Host offline")))
                 (funcall callback 502 nil)))))
    (omnigent-workspace-list-directory
     "s" "src"
     (lambda (status body)
       (should
        (equal
         (omnigent-transport-error-message "List" status body)
         "List: 502 (Connect: 503 (unavailable: Host offline))"))))))

(ert-deftest omnigent-workspace-typed-errors ()
  "Show server reasons from REST and Connect responses."
  (should
   (equal (omnigent-transport-error-detail '((code . 13))) "13"))
  (dolist (body
           '(((detail . "Git timed out"))
             ((message . "Git timed out"))
             "Git timed out"))
    (should
     (equal
      (omnigent-transport-error-message "Diff" 502 body)
      "Diff: 502 (Git timed out)")))
  (should
   (equal
    (omnigent-transport-error-message
     "Diff" 502
     '((error
        .
        ((code . "git_status_failed") (message . "Git timed out")))))
    "Diff: 502 (git_status_failed: Git timed out)")))
(ert-deftest omnigent-workspace-review-repository-paths ()
  "Keep only changes for the chosen repository, including similarly named roots."
  (cl-letf (((symbol-function 'completing-read)
             (lambda (_prompt choices &rest _)
               (should (equal choices '("app" "app2")))
               "app")))
    (should
     (equal
      (omnigent-workspace--review-paths
       '((data
          .
          [((path . "app/a") (repository_root . "app"))
           ((path . "app2/b") (repository_root . "app2"))])))
      '("app/a")))))

(ert-deftest omnigent-workspace-review-worktree-file ()
  "Read the selected worktree's base blob and its current workspace file."
  (let (patch)
    (cl-letf (((symbol-function 'omnigent-transport--request)
               (lambda (_id _method url callback body &rest _)
                 (if (string-suffix-p "ListWorkingCopyChanges" url)
                     (progn
                       (should
                        (equal (alist-get 'repository body) "nested"))
                       (funcall callback
                                200
                                '((base . ((base . "HEAD-ID")))
                                  (files
                                   .
                                   [((path . "file")
                                     (baseObject . "blob"))]))))
                   (should (string-suffix-p "ReadBaseFile" url))
                   (should
                    (equal
                     (json-parse-string
                      (substring body 5)
                      :object-type 'alist)
                     '((repository . "nested")
                       (path . "file")
                       (commit . "HEAD-ID")
                       (object . "blob"))))
                   (funcall callback
                            200
                            (concat
                             (omnigent-workspace--frame
                              "{\"metadata\":{\"size\":3}}")
                             (omnigent-workspace--frame
                              "{\"data\":\"b2xk\"}")
                             (omnigent-workspace-test--end-frame
                              "{}"))))))
              ((symbol-function 'omnigent-workspace-read-file)
               (lambda (_id path callback)
                 (should (equal path "nested/file"))
                 (funcall callback 200 "new"))))
      (omnigent-workspace--fetch-diff
       "s"
       (lambda (_status result) (setq patch result)) "nested"))
    (should (string-match-p "a/nested/file" patch))
    (should (string-match-p "^-old" patch))
    (should (string-match-p "^\\+new" patch))))
